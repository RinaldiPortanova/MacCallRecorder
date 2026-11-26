import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// The microphone through Apple's voice processing: the same cleaning a call app gets (echo and
/// noise reduction, automatic level) and the Mic Mode chosen for this app in Control Center
/// (Standard, Voice Isolation, Wide Spectrum).
///
/// Why (measured 2026-11-26): while a call app uses voice processing, macOS hands every other app
/// the raw capsules of the built-in mic (3 channels instead of 1), about 20-28 dB quieter and
/// without noise reduction. Asking for voice processing ourselves gives a clean voice at the
/// right level whether or not a call app is running.
///
/// Mono samples (channel 0) go into `ring`, time-stamped through `clock`, so the recorder can
/// keep them aligned with the system audio, which runs on another clock.
final class VoiceInput {
    private let device: AudioDevice
    private let expectedRate: Double
    private let ring: MonoRingBuffer
    private let clock: StreamClock
    private let log: (String) -> Void
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var stopped = false
    private var recentRestarts: [Date] = []

    /// Bumped whenever an engine is torn down, so a late callback of the old one writes nothing.
    private let generation = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private(set) var restarts = 0
    var droppedFrames: Int { dropped.load(ordering: .relaxed) }

    /// Called on the main queue when voice processing stopped and could not be restarted.
    var onFailure: (() -> Void)?

    init(device: AudioDevice, sampleRate: Double, ring: MonoRingBuffer, clock: StreamClock,
         log: @escaping (String) -> Void) {
        self.device = device
        self.expectedRate = sampleRate
        self.ring = ring
        self.clock = clock
        self.log = log
    }

    func start() throws {
        try startEngine()
        // An output device change (headphones plugged in, AirPods connected) stops the engine:
        // build a new one. The few hundred ms in between become silence in the voice track.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: nil, queue: .main) { [weak self] note in
            guard let self, let changed = note.object as? AVAudioEngine, changed === self.engine else { return }
            self.scheduleCheck()
        }
    }

    func stop() {
        stopped = true
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        teardownEngine()
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        // The output side must exist before voice processing is switched on, otherwise starting
        // fails with kAudioUnitErr_FailedInitialization (-10875, seen on macOS 27.2).
        _ = engine.mainMixerNode
        _ = engine.outputNode
        let began = Date()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        // The mic is chosen on the voice-processing unit itself, after switching it on (before,
        // macOS refuses it with kAudioUnitErr_InvalidPropertyValue). Never fall back to another
        // mic: if this fails, the recorder uses the chosen mic without voice processing.
        guard let unit = input.audioUnit else {
            throw CoreAudioError(what: "voice processing unit", status: -1)
        }
        var id = device.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 1,
                                       &id, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "select \(device.name) for voice processing")
        // Voice processing turns other apps' sound down (measured: -8 dB at the minimum, and on
        // the Mac it cannot be switched off). Call apps' own audio was not affected in the test.
        input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate == expectedRate else {
            throw CoreAudioError(what: "voice processing at \(format.sampleRate) Hz for a \(expectedRate) Hz recording",
                                 status: -1)
        }
        let gen = generation.add(1, ordering: .relaxed).newValue
        let expected = expectedRate
        let ring = self.ring, clock = self.clock
        // Every channel carries the same processed voice (1, 3 or 5 identical channels on a
        // MacBook Air, depending on what else uses the mic): keep the first. No fixed tap format,
        // because the channel count can change while the engine runs.
        input.installTap(onBus: 0, bufferSize: 4800, format: nil) { [weak self] buffer, when in
            guard let self, self.generation.load(ordering: .relaxed) == gen,
                  buffer.format.sampleRate == expected,
                  let samples = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            let ticksPerFrame = HostTime.ticksPerSecond / expected
            let lost = ring.write(samples, frames: n)
            if lost > 0 { self.dropped.add(lost, ordering: .relaxed) }
            let duration = UInt64(Double(n) * ticksPerFrame)
            let startHost = when.isHostTimeValid ? when.hostTime : mach_absolute_time() &- duration
            clock.publish(frames: ring.totalWritten, endHost: startHost &+ duration)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        log(String(format: "voice processing: on (%@, %d ch at %.0f Hz, started in %.0f ms, other audio ducked at the minimum level)",
                   device.name, Int(format.channelCount), format.sampleRate, Date().timeIntervalSince(began) * 1000))
    }

    private func teardownEngine() {
        generation.add(1, ordering: .relaxed)
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    /// A configuration change (the mic switching between its normal and raw modes, another app
    /// starting voice processing, the output device changing) often leaves the engine running.
    /// Check a moment later: keep it if it runs, start it again if it stopped, rebuild it only
    /// if that fails. Rebuilding at every notification caused a restart loop (each new engine
    /// reconfigures the mic, which notifies again).
    private var checkPending = false

    private func scheduleCheck() {
        guard !checkPending, !stopped else { return }
        checkPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.checkPending = false
            guard !self.stopped, let engine = self.engine else { return }
            if engine.isRunning { return }
            do {
                try engine.start()
                self.restarts += 1
                self.log("voice processing: engine stopped after an audio configuration change, started again")
            } catch {
                self.log("voice processing: could not start again (\(error)), rebuilding")
                self.rebuild()
            }
        }
    }

    private func rebuild() {
        guard !stopped else { return }
        // Guard against a loop of configuration changes: more than 5 in 30 s means giving up.
        let now = Date()
        recentRestarts = recentRestarts.filter { now.timeIntervalSince($0) < 30 } + [now]
        teardownEngine()
        guard recentRestarts.count <= 5 else {
            log("voice processing: too many rebuilds")
            onFailure?()
            return
        }
        // Let the old engine's last callbacks finish before a new one starts writing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                try self.startEngine()
                self.restarts += 1
            } catch {
                self.log("voice processing: rebuild failed: \(error)")
                self.onFailure?()
            }
        }
    }
}

/// Fallback when voice processing dies mid-recording: the chosen mic read directly (raw, so
/// quieter during calls), on its own clock, time-stamped like the voice-processing stream.
final class RawMicInput {
    private let device: AudioDevice
    private let ring: MonoRingBuffer
    private let clock: StreamClock
    private var proc: AudioDeviceIOProcID?
    private let maxChunk = 8192
    private let scratch: UnsafeMutablePointer<Float>
    private(set) var droppedFrames = 0      // IO thread

    init(device: AudioDevice, ring: MonoRingBuffer, clock: StreamClock) {
        self.device = device
        self.ring = ring
        self.clock = clock
        scratch = .allocate(capacity: maxChunk)
    }

    deinit { scratch.deallocate() }

    func start(sampleRate: Double) throws {
        let rate = try AudioDevices.value(device.id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))
        guard rate == sampleRate else {
            throw CoreAudioError(what: "raw mic at \(rate) Hz for a \(sampleRate) Hz recording", status: -1)
        }
        let ticksPerFrame = HostTime.ticksPerSecond / rate
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device.id, nil) { [unowned self] _, input, inputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard list.count >= 1, let data = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = max(Int(list[0].mNumberChannels), 1)
            let total = Int(list[0].mDataByteSize) / (4 * channels)
            var offset = 0
            while offset < total {
                let chunk = min(total - offset, self.maxChunk)
                for i in 0..<chunk {
                    var m: Float = 0
                    for c in 0..<channels { m += data[(offset + i) * channels + c] }
                    self.scratch[i] = m / Float(channels)
                }
                self.droppedFrames &+= self.ring.write(self.scratch, frames: chunk)
                offset += chunk
            }
            guard total > 0 else { return }
            let t = inputTime.pointee
            let duration = UInt64(Double(total) * ticksPerFrame)
            let startHost = t.mFlags.contains(.hostTimeValid) ? t.mHostTime : mach_absolute_time() &- duration
            self.clock.publish(frames: self.ring.totalWritten, endHost: startHost &+ duration)
        }, "create raw mic IO proc")
        do {
            try check(AudioDeviceStart(device.id, proc), "start raw mic")
        } catch {
            if let proc { AudioDeviceDestroyIOProcID(device.id, proc) }
            proc = nil
            throw error
        }
    }

    func stop() {
        guard let proc else { return }
        AudioDeviceStop(device.id, proc)
        AudioDeviceDestroyIOProcID(device.id, proc)
        self.proc = nil
    }
}
