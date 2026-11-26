import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Records system output audio (Core Audio process tap) and one microphone into a single
/// stereo CAF file: left = microphone, right = system audio (mixed down to mono).
///
/// The system audio comes from a private aggregate device that holds only the tap, the voice
/// from its own stream: Apple's voice processing (`VoiceInput`, the default) or the raw mic read
/// directly (`RawMicInput`: voice processing switched off, or failed). Two independent streams
/// on their own clocks, each in its own buffer with the host time of its samples; the writer
/// keeps them aligned (start offset, gaps, slow drift). Keeping the mic out of the aggregate
/// matters: measured 2026-11-26, a mic inside it made an output switch (headphones → speakers)
/// cut ~0.6 s of system audio, and every mic restart (a Mic Mode change) too.
///
/// Only when the mic runs at another rate than the system audio (e.g. some Bluetooth headset
/// mics) is the original layout used: mic and tap in one aggregate on the mic's clock, with
/// drift compensation (resampling) on the tap, and the raw mic.
final class Recorder {
    struct Stats {
        var frames: Int64
        var seconds: Double
        var micPeak: Float
        var sysPeak: Float
        var micRMS: Float
        var sysRMS: Float
        var callbacks: Int
        var writeErrors: Int
        var firstWriteError: OSStatus
        var droppedFrames: Int
        var maxBacklogSeconds: Double
        var frameMismatches: Int
        var mutedSeconds: Double
        var voice: String
        var alignment: String
        var voiceLostAt: Double?

        /// True when some audio did not reach the file.
        var hasProblems: Bool { writeErrors > 0 || droppedFrames > 0 || voiceLostAt != nil }
    }

    /// What goes into the aggregate device. Only `.both` is used by the app; the other two
    /// exist for diagnosis in --test mode (voice processing is used only with `.both`).
    enum Variant: String { case both, tapOnly, micOnly }

    let mic: AudioDevice
    let cafURL: URL
    let variant: Variant
    /// Asked for: the voice through Apple's voice processing.
    let voiceProcessing: Bool
    let startDate = Date()
    private let log: (String) -> Void

    /// Host time when IO was started and when the first audio callback arrived (0 = not yet).
    private(set) var startHostTime: UInt64 = 0
    private(set) var firstCallbackHostTime: UInt64 = 0
    var isFlowing: Bool { firstCallbackHostTime != 0 }
    /// Milliseconds between "start" and the first audio actually arriving.
    var startupLatencyMs: Double? {
        guard isFlowing else { return nil }
        return Double(firstCallbackHostTime &- startHostTime) / HostTime.ticksPerSecond * 1000
    }

    private(set) var sampleRate: Double = 0
    private var ticksPerFrame: Double = 0
    private(set) var inputLayout: [Int] = []      // channels per input stream of the aggregate
    private(set) var tapFormat: AudioStreamBasicDescription?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var file: ExtAudioFileRef?

    // The two tracks, each with the host time of its samples (60 s of room each).
    private var micRing: MonoRingBuffer?
    private var sysRing: MonoRingBuffer?
    private let micClock = StreamClock()
    private let sysClock = StreamClock()

    // Voice processing, or the raw mic (inside the aggregate, or read directly after a failure).
    private var voice: VoiceInput?
    private var rawInput: RawMicInput?
    /// The aggregate contains the mic (layout without voice processing).
    private var aggregateHasMic = true
    /// True while the aggregate's IO callback feeds the voice track with the raw mic.
    private let rawMic = Atomic<Bool>(true)
    /// Voice processing was asked for but is not (or no longer) running.
    private(set) var voiceFailed = false
    private var voiceFallbackAt: Double?
    /// The voice track got nothing after a failure (fallback impossible): from this second on.
    private(set) var voiceLostAt: Double?

    // Audio IO thread.
    private let maxChunk = 4096
    private let micScratch: UnsafeMutablePointer<Float>
    private let sysScratch: UnsafeMutablePointer<Float>
    private var callbacks = 0, frameMismatches = 0
    private var ioDropped = 0

    // Writer thread: file writing, alignment, mute fade, statistics.
    private let writerQueue = DispatchQueue(label: "MacCallRecorder.writer", qos: .userInitiated)
    private var writerTimer: DispatchSourceTimer?
    private let chunkFrames = 8192
    private let micTemp: UnsafeMutablePointer<Float>
    private let sysTemp: UnsafeMutablePointer<Float>
    private let outTemp: UnsafeMutablePointer<Float>
    private var frames: Int64 = 0
    private var micPeak: Float = 0, sysPeak: Float = 0
    private var micSumSq: Double = 0, sysSumSq: Double = 0
    private(set) var writeErrors = 0
    private var firstWriteError: OSStatus = noErr
    private var maxBacklog = 0
    private var lastMicSample: Float = 0
    /// Alignment work, in samples: silence put into a track to keep it in step with the other
    /// (start offset, gaps, a stopped stream), and single-sample nudges for clock drift.
    private var micFilled = 0, sysFilled = 0, nudges = 0
    private var maxOffsetMs: Double = 0
    private var lastAlignLog = Date()
    /// Peaks since the UI last read them (for the level meter).
    var recentMicPeak: Float = 0
    var recentSysPeak: Float = 0

    /// Audio that did not reach the file (a buffer overflowed).
    var droppedFrames: Int {
        ioDropped + (voice?.droppedFrames ?? 0) + (rawInput?.droppedFrames ?? 0) + voiceDroppedBefore
    }
    private var voiceDroppedBefore = 0

    /// Microphone mute, switchable at any time (also mid-recording) from the main thread.
    /// The mic stays open and in sync; while muted, the left channel is written as silence.
    /// A 10 ms fade avoids a click at each switch.
    private let muteFlag = Atomic<Bool>(false)
    var micMuted: Bool {
        get { muteFlag.load(ordering: .relaxed) }
        set { muteFlag.store(newValue, ordering: .relaxed) }
    }
    private var micGain: Float = 1          // writer thread
    private var gainStep: Float = 1         // per frame, set once the sample rate is known
    private var mutedFrames: Int64 = 0      // writer thread

    init(mic: AudioDevice, cafURL: URL, variant: Variant = .both, voiceProcessing: Bool = true,
         log: @escaping (String) -> Void) {
        self.mic = mic
        self.cafURL = cafURL
        self.variant = variant
        self.voiceProcessing = voiceProcessing
        self.log = log
        micScratch = .allocate(capacity: maxChunk)
        sysScratch = .allocate(capacity: maxChunk)
        micTemp = .allocate(capacity: chunkFrames)
        sysTemp = .allocate(capacity: chunkFrames)
        outTemp = .allocate(capacity: chunkFrames * 2)
    }

    deinit {
        micScratch.deallocate(); sysScratch.deallocate()
        micTemp.deallocate(); sysTemp.deallocate(); outTemp.deallocate()
    }

    func start() throws {
        do {
            if variant != .micOnly {
                try createTap()
                startKeepAlive()
                watchDefaultOutput()
            }
            let micRate = (try? AudioDevices.value(mic.id, kAudioDevicePropertyNominalSampleRate,
                                                   initial: Float64(0))) ?? 0
            let capacity = Int(max(micRate, 48_000) * 60)
            micRing = MonoRingBuffer(capacityFrames: capacity)
            sysRing = MonoRingBuffer(capacityFrames: capacity)
            // Voice processing only when the mic runs at the system audio's rate (no resampling
            // needed, e.g. not a Bluetooth headset mic in call mode).
            // The voice comes from its own stream (voice processing, or the raw mic read
            // directly) whenever the mic runs at the system audio's rate. Otherwise (e.g. some
            // Bluetooth headset mics in call mode) the original layout resamples it: mic and tap
            // in one aggregate, raw mic, no voice processing.
            let tapRate = tapFormat?.mSampleRate ?? 0
            let separateStreams = variant == .both && micRate > 0 && micRate == tapRate
            let separateVoice = separateStreams && voiceProcessing
            if voiceProcessing && variant == .both && !separateStreams {
                voiceFailed = true
                log("voice processing not used: mic at \(micRate) Hz, system audio at \(tapRate) Hz")
            }
            aggregateHasMic = variant == .micOnly || (variant == .both && !separateStreams)
            rawMic.store(aggregateHasMic, ordering: .relaxed)
            // Voice processing takes about a second to start, the system audio up to ~1.7 s
            // (measured): start both at once.
            var pending: (voice: VoiceInput, group: DispatchGroup, error: ErrorBox)?
            if separateVoice, let micRing {
                let v = VoiceInput(device: mic, sampleRate: micRate, ring: micRing, clock: micClock, log: log)
                v.onFailure = { [weak self] in self?.fallBackToRawMic("it stopped and could not restart") }
                let group = DispatchGroup(), box = ErrorBox()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try v.start() } catch { box.error = error }
                    group.leave()
                }
                pending = (v, group, box)
            }
            do {
                try createAggregate()
                try createFile()
                try startIO()
            } catch {
                if let p = pending { p.group.wait(); p.voice.stop() }
                throw error
            }
            if separateStreams && !separateVoice {
                startRawMic(why: "voice processing off")
            }
            if let p = pending {
                p.group.wait()
                if let error = p.error.error {
                    p.voice.stop()
                    voiceFailed = true
                    startRawMic(why: "voice processing unavailable: \(error)")
                } else if sampleRate != micRate {
                    p.voice.stop()   // not expected: the tap-only aggregate runs at the tap's rate
                    voiceFailed = true
                    startRawMic(why: "system audio at \(sampleRate) Hz, voice at \(micRate) Hz")
                } else {
                    voice = p.voice
                }
            }
            log("voice track: \(voiceDescription)")
        } catch {
            teardown()
            throw error
        }
    }

    /// What feeds the voice track (for the log and the menu).
    var voiceDescription: String {
        if let v = voice { return "Apple voice processing" + (v.restarts > 0 ? " (restarted \(v.restarts)×)" : "") }
        if !voiceProcessing { return "raw microphone (voice processing off\(aggregateHasMic ? ", mic + tap aggregate" : ""))" }
        if variant != .both { return "raw microphone (variant \(variant.rawValue))" }
        if let at = voiceLostAt { return String(format: "voice processing failed at %.1f s, voice lost from there", at) }
        if let at = voiceFallbackAt { return String(format: "raw microphone from %.1f s (voice processing failed or unavailable)", at) }
        return "raw microphone (voice processing not available)"
    }

    /// The voice track from the raw mic read directly (no voice processing), on its own clock.
    private func startRawMic(why: String) {
        guard let micRing else { return }
        let at = Double(frames) / max(sampleRate, 1)
        let raw = RawMicInput(device: mic, ring: micRing, clock: micClock)
        do {
            try raw.start(sampleRate: sampleRate)
            rawInput = raw
            if voiceProcessing { voiceFallbackAt = at }
            log("\(why): recording the raw microphone\(at > 0 ? " from here" : "")")
        } catch {
            voiceLostAt = at
            log("\(why), and the raw microphone failed too (\(error)): voice lost from here")
        }
    }

    /// --test only: behave as if voice processing had just died.
    func testFailVoice() { fallBackToRawMic("TEST") }

    /// Voice processing died mid-recording: from now on the raw mic (quieter during calls, no
    /// noise reduction) feeds the voice track, read directly on its own clock. Called on the
    /// main queue.
    private func fallBackToRawMic(_ why: String) {
        guard let v = voice else { return }
        voiceDroppedBefore += v.droppedFrames
        v.stop()
        voice = nil
        voiceFailed = true
        // A last callback of the stopped engine may still be running: give it time to finish
        // before another producer writes into the voice buffer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.writerTimer != nil else { return }
            self.startRawMic(why: "voice processing off (\(why))")
        }
    }

    // MARK: - Output keep-alive
    //
    // Measured on macOS 27 (2026-11-24): an aggregate device that contains a process tap delivers
    // no audio at all (not even the mic) until some app plays sound, because the tap only runs
    // while the system output device runs. We therefore play silence on the current output
    // device for the whole recording. It is output-only, so a Bluetooth headset stays in its
    // high-quality listening mode. When the user switches output (e.g. connects AirPods), the
    // keep-alive follows.

    private var keepAliveDevice = AudioDeviceID(kAudioObjectUnknown)
    private var keepAliveProc: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?

    private func startKeepAlive() {
        stopKeepAlive()
        guard let out = AudioDevices.defaultOutput() else { log("keep-alive: no output device"); return }
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, out.id, nil) { _, _, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
        }
        guard status == noErr, let proc else { log("keep-alive: create failed \(status)"); return }
        let started = AudioDeviceStart(out.id, proc)
        guard started == noErr else {
            AudioDeviceDestroyIOProcID(out.id, proc)
            log("keep-alive: start failed \(started)")
            return
        }
        keepAliveDevice = out.id
        keepAliveProc = proc
        log("keep-alive: silent output on \(out.name) [\(out.transportName)]")
    }

    private func stopKeepAlive() {
        if let proc = keepAliveProc {
            AudioDeviceStop(keepAliveDevice, proc)
            AudioDeviceDestroyIOProcID(keepAliveDevice, proc)
        }
        keepAliveProc = nil
        keepAliveDevice = AudioDeviceID(kAudioObjectUnknown)
    }

    private var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private func watchDefaultOutput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.keepAliveProc != nil || self.procID != nil else { return }
            let name = AudioDevices.defaultOutput()?.summary ?? "none"
            self.log("output device changed to \(name)")
            self.startKeepAlive()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress,
                                               DispatchQueue.main, block) == noErr {
            outputListener = block
        }
    }

    private func unwatchDefaultOutput() {
        if let block = outputListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress,
                                                   DispatchQueue.main, block)
        }
        outputListener = nil
    }

    func stop() {
        teardown()
    }

    var stats: Stats {
        let n = max(Double(frames), 1)
        return Stats(frames: frames,
                     seconds: sampleRate > 0 ? Double(frames) / sampleRate : 0,
                     micPeak: micPeak, sysPeak: sysPeak,
                     micRMS: Float((micSumSq / n).squareRoot()),
                     sysRMS: Float((sysSumSq / n).squareRoot()),
                     callbacks: callbacks, writeErrors: writeErrors, firstWriteError: firstWriteError,
                     droppedFrames: droppedFrames,
                     maxBacklogSeconds: sampleRate > 0 ? Double(maxBacklog) / sampleRate : 0,
                     frameMismatches: frameMismatches,
                     mutedSeconds: sampleRate > 0 ? Double(mutedFrames) / sampleRate : 0,
                     voice: voiceDescription,
                     alignment: alignmentSummary,
                     voiceLostAt: voiceLostAt)
    }

    /// Writer-side numbers only (safe to build on the writer thread).
    private var alignmentSummary: String {
        let sr = max(sampleRate, 1)
        return String(format: "voice track filled %.2f s, system track filled %.2f s, drift nudges %d samples, max offset %.0f ms",
                      Double(micFilled) / sr, Double(sysFilled) / sr, nudges, maxOffsetMs)
    }

    // MARK: - Setup

    private func createTap() throws {
        // A global tap: every process's output, mixed to stereo, taken before the output
        // device (so speakers, HDMI or Bluetooth headphones make no difference).
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "MacCallRecorder system audio"
        desc.isPrivate = true
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "create process tap")
        tapFormat = try? AudioDevices.value(tapID, kAudioTapPropertyFormat,
                                            initial: AudioStreamBasicDescription())
        tapUID = desc.uuid.uuidString
        log("tap created: id \(tapID), format \(describe(tapFormat))")
    }

    private var tapUID = ""

    private func createAggregate() throws {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacCallRecorder",
            kAudioAggregateDeviceUIDKey: "local.maccallrecorder.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
        ]
        if aggregateHasMic {
            description[kAudioAggregateDeviceMainSubDeviceKey] = mic.uid
            description[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: mic.uid]]
        }
        if variant != .micOnly {
            description[kAudioAggregateDeviceTapAutoStartKey] = true
            description[kAudioAggregateDeviceTapListKey] = [
                [kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true],
            ]
        }
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
                  "create aggregate device (\(aggregateHasMic ? "mic + " : "")\(variant == .micOnly ? "no tap" : "tap"))")
        sampleRate = try AudioDevices.value(aggregateID, kAudioDevicePropertyNominalSampleRate,
                                            initial: Float64(0))
        inputLayout = AudioDevices.streamChannels(aggregateID, scope: kAudioObjectPropertyScopeInput)
        log("aggregate created: id \(aggregateID), \(sampleRate) Hz, input streams (channels) \(inputLayout)")
        for (i, f) in streamFormats().enumerated() {
            log("  input stream \(i): \(describe(f))")
        }
        guard sampleRate > 0 else { throw CoreAudioError(what: "aggregate sample rate", status: -1) }
        ticksPerFrame = HostTime.ticksPerSecond / sampleRate
    }

    private func streamFormats() -> [AudioStreamBasicDescription] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, &streams) == noErr else { return [] }
        return streams.compactMap {
            try? AudioDevices.value($0, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription())
        }
    }

    private func createFile() throws {
        try FileManager.default.createDirectory(at: cafURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        // On disk: 16-bit stereo CAF (stays readable even if the app crashes mid-recording).
        var fileFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        try check(ExtAudioFileCreateWithURL(cafURL as CFURL, kAudioFileCAFType, &fileFormat, nil,
                                            AudioFileFlags.eraseFile.rawValue, &file), "create CAF file")
        // What we hand over: 32-bit float, interleaved stereo.
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try check(ExtAudioFileSetProperty(file!, kExtAudioFileProperty_ClientDataFormat,
                                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &clientFormat),
                  "set client format")
        // Start already at the chosen mute state (no fade on the first frames).
        micGain = micMuted ? 0 : 1
        gainStep = Float(1 / (0.010 * sampleRate))
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        writerTimer = timer
        log("writing \(cafURL.path) (60 s safety buffer)")
    }

    // MARK: - Writer thread

    /// --test only: freeze the writer once for this many seconds, 3 s into the recording, to
    /// prove that a slow disk or a busy Mac no longer loses audio.
    var testStallSeconds: Double = 0

    /// Offsets above this are fixed at once by putting silence into the track that is ahead
    /// (start of the recording, a gap such as a mic restart, a stream that stopped for a while).
    private let bigOffset = 0.020
    /// Below this the tracks count as aligned; in between, slow clock drift is absorbed by
    /// repeating or skipping a few voice samples at a time (inaudible).
    private let smallOffset = 0.002

    private enum Source { case ring, zeros, hold }

    /// Moves everything waiting in the two buffers into the CAF file, keeping the tracks
    /// aligned. A failed write is logged and counted, and writing continues with the next block.
    private func drain(final: Bool = false) {
        guard let micRing, let sysRing, file != nil else { return }
        if testStallSeconds > 0, Date().timeIntervalSince(startDate) > 3 {
            log(String(format: "TEST stalling the writer for %.0f s", testStallSeconds))
            Thread.sleep(forTimeInterval: testStallSeconds)
            testStallSeconds = 0
        }
        maxBacklog = max(maxBacklog, micRing.available, sysRing.available)
        var nudged = false
        while true {
            let ma = micRing.available, sa = sysRing.available
            if ma > 0 && sa > 0 {
                if let offset = voiceMinusSystemSeconds(micRing, sysRing), abs(offset) < 5 || offsetUnreliable() {
                    maxOffsetMs = max(maxOffsetMs, abs(offset) * 1000)
                    if offset > bigOffset {
                        // The next voice sample is later in time: system audio first, voice silent.
                        let k = min(sa, Int(offset * sampleRate), chunkFrames)
                        micFilled += k
                        emit(mic: .zeros, sys: .ring, frames: k)
                        continue
                    }
                    if offset < -bigOffset {
                        let k = min(ma, Int(-offset * sampleRate), chunkFrames)
                        sysFilled += k
                        emit(mic: .ring, sys: .zeros, frames: k)
                        continue
                    }
                    if !nudged && abs(offset) > smallOffset {
                        nudged = true
                        let k = min(4, Int(abs(offset) * sampleRate))
                        nudges += k
                        if offset > 0 { emit(mic: .hold, sys: .ring, frames: min(k, sa)) } else { micRing.skip(min(k, ma)) }
                        continue
                    }
                }
                emit(mic: .ring, sys: .ring, frames: min(ma, sa, chunkFrames))
            } else if ma > 0 || sa > 0 {
                // One track has nothing (its stream stopped or is restarting): once the other has
                // more than a second waiting, keep it moving with silence in place of the missing
                // one. When the stream comes back, its time stamps put it back in step.
                let waiting = max(ma, sa)
                let keep = final ? 0 : Int(sampleRate * 0.5)
                guard final || waiting > Int(sampleRate) else { break }
                let k = min(waiting - keep, chunkFrames)
                guard k > 0 else { break }
                if ma > 0 {
                    sysFilled += k
                    emit(mic: .ring, sys: .zeros, frames: k)
                } else {
                    micFilled += k
                    emit(mic: .zeros, sys: .ring, frames: k)
                }
            } else {
                break
            }
        }
        if !final && Date().timeIntervalSince(lastAlignLog) > 60 {
            lastAlignLog = Date()
            log("align: \(alignmentSummary)")
        }
    }

    /// An offset of several seconds means the time stamps cannot be trusted: the tracks are
    /// then written side by side as they come, and the log says so once.
    private var offsetWarned = false
    private func offsetUnreliable() -> Bool {
        if !offsetWarned {
            offsetWarned = true
            log("align: time stamps more than 5 s apart, alignment disabled for this recording")
        }
        alignmentDisabled = true
        return false
    }
    private var alignmentDisabled = false

    /// How much later (in seconds) the next voice sample was captured than the next system
    /// sample, from each stream's latest time stamp. nil until both streams have one.
    private func voiceMinusSystemSeconds(_ m: MonoRingBuffer, _ s: MonoRingBuffer) -> Double? {
        guard !alignmentDisabled, let mc = micClock.load(), let sc = sysClock.load() else { return nil }
        let tm = Double(mc.endHost) - Double(mc.frames - m.totalConsumed) * ticksPerFrame
        let ts = Double(sc.endHost) - Double(sc.frames - s.totalConsumed) * ticksPerFrame
        return (tm - ts) / HostTime.ticksPerSecond
    }

    /// Writes `n` stereo frames: each track from its buffer, as silence, or (voice only)
    /// repeating the last sample. Applies the mute fade and updates the statistics.
    private func emit(mic: Source, sys: Source, frames n: Int) {
        guard n > 0, let micRing, let sysRing, let file else { return }
        var got = n
        switch mic {
        case .ring: got = micRing.read(into: micTemp, frames: n)
        case .zeros: micTemp.update(repeating: 0, count: n)
        case .hold: micTemp.update(repeating: lastMicSample, count: n)
        }
        if case .ring = sys { got = min(got, sysRing.read(into: sysTemp, frames: got)) } else {
            sysTemp.update(repeating: 0, count: got)
        }
        guard got > 0 else { return }
        if got > 0, case .ring = mic { lastMicSample = micTemp[got - 1] }
        let targetGain: Float = micMuted ? 0 : 1
        if targetGain == 0 { mutedFrames &+= Int64(got) }
        var mp: Float = 0, sp: Float = 0
        for i in 0..<got {
            if micGain != targetGain {
                micGain = targetGain > micGain ? min(targetGain, micGain + gainStep) : max(targetGain, micGain - gainStep)
            }
            let m = micTemp[i] * micGain, s = sysTemp[i]
            outTemp[2 * i] = m
            outTemp[2 * i + 1] = s
            mp = max(mp, abs(m)); sp = max(sp, abs(s))
            micSumSq += Double(m * m)
            sysSumSq += Double(s * s)
        }
        micPeak = max(micPeak, mp); sysPeak = max(sysPeak, sp)
        recentMicPeak = max(recentMicPeak, mp); recentSysPeak = max(recentSysPeak, sp)
        frames &+= Int64(got)
        var list = AudioBufferList(mNumberBuffers: 1,
                                   mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(got * 8),
                                                         mData: UnsafeMutableRawPointer(outTemp)))
        let status = ExtAudioFileWrite(file, UInt32(got), &list)
        if status != noErr {
            writeErrors += 1
            if firstWriteError == noErr {
                firstWriteError = status
                log("WRITE ERROR: \(CoreAudioError(what: "ExtAudioFileWrite", status: status))")
            }
        }
    }

    /// Called after the audio IO has stopped: writes what is left and closes the file.
    private func finishWriting() {
        writerQueue.sync {
            writerTimer?.cancel()
            writerTimer = nil
            drain(final: true)
            if let file {
                ExtAudioFileDispose(file)
                self.file = nil
            }
        }
        if droppedFrames > 0 {
            log(String(format: "WARNING: %.1f s of audio dropped (writer fell behind)", Double(droppedFrames) / max(sampleRate, 1)))
        }
    }

    private func startIO() throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [unowned self] _, input, inputTime, _, _ in
            self.process(input, inputTime)
        }, "create IO proc")
        startHostTime = mach_absolute_time()
        try check(AudioDeviceStart(aggregateID, procID), "start audio IO")
        log("audio IO started (variant \(variant.rawValue), aggregate \(aggregateHasMic ? "mic + tap" : "tap only"), mic: \(mic.name)"
            + "\(micMuted ? ", muted" : ""))")
    }

    private func teardown() {
        voice?.stop()
        rawInput?.stop()
        unwatchDefaultOutput()
        stopKeepAlive()
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        finishWriting()
    }

    // MARK: - Real-time audio

    /// Input streams arrive in this order: the sub-device (mic) streams first, then the tap.
    /// The system audio always goes to its track; the raw mic only while voice processing is
    /// not feeding the voice track.
    private func process(_ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>) {
        if firstCallbackHostTime == 0 { firstCallbackHostTime = mach_absolute_time() }
        callbacks &+= 1
        guard let micRing, let sysRing else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count >= 1 else { return }

        var micData: UnsafeMutablePointer<Float>?
        var micChannels = 1, micFrames = 0
        if aggregateHasMic {
            let micBuffer = list[0]
            micChannels = max(Int(micBuffer.mNumberChannels), 1)
            micData = micBuffer.mData?.assumingMemoryBound(to: Float.self)
            micFrames = micData == nil ? 0 : Int(micBuffer.mDataByteSize) / (4 * micChannels)
        }

        var sysData: UnsafeMutablePointer<Float>?
        var sysChannels = 1, sysFrames = 0
        if variant != .micOnly && (!aggregateHasMic || list.count >= 2) {
            let tap = list[list.count - 1]
            sysChannels = max(Int(tap.mNumberChannels), 1)
            sysData = tap.mData?.assumingMemoryBound(to: Float.self)
            sysFrames = sysData == nil ? 0 : Int(tap.mDataByteSize) / (4 * sysChannels)
        }
        if aggregateHasMic && variant != .micOnly && micFrames != sysFrames { frameMismatches &+= 1 }

        let feedMic = aggregateHasMic && rawMic.load(ordering: .acquiring)
        let total = max(micFrames, sysFrames)
        var offset = 0
        while offset < total {
            let chunk = min(total - offset, maxChunk)
            for i in 0..<chunk {
                let f = offset + i
                if feedMic {
                    var m: Float = 0
                    if let d = micData, f < micFrames {
                        for c in 0..<micChannels { m += d[f * micChannels + c] }
                        m /= Float(micChannels)
                    }
                    micScratch[i] = m
                }
                var s: Float = 0
                if let d = sysData, f < sysFrames {
                    for c in 0..<sysChannels { s += d[f * sysChannels + c] }
                    s /= Float(sysChannels)
                }
                sysScratch[i] = s
            }
            if feedMic { ioDropped &+= micRing.write(micScratch, frames: chunk) }
            ioDropped &+= sysRing.write(sysScratch, frames: chunk)
            offset += chunk
        }
        guard total > 0 else { return }
        let t = inputTime.pointee
        let duration = UInt64(Double(total) * ticksPerFrame)
        let startHost = t.mFlags.contains(.hostTimeValid) ? t.mHostTime : mach_absolute_time() &- duration
        if feedMic { micClock.publish(frames: micRing.totalWritten, endHost: startHost &+ duration) }
        sysClock.publish(frames: sysRing.totalWritten, endHost: startHost &+ duration)
    }
}

func describe(_ f: AudioStreamBasicDescription?) -> String {
    guard let f else { return "unknown" }
    let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
    let interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    return "\(f.mSampleRate) Hz, \(f.mChannelsPerFrame) ch, \(f.mBitsPerChannel)-bit "
        + "\(isFloat ? "float" : "int"), \(interleaved ? "interleaved" : "non-interleaved")"
}

final class ErrorBox { var error: Error? }

/// Turns a finished (or crash-leftover) CAF into AAC .m4a and moves it into the output folder.
enum Finalizer {
    static func finalize(caf: URL, into folder: URL, log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let m4aTemp = caf.deletingPathExtension().appendingPathExtension("m4a")
        try? fm.removeItem(at: m4aTemp)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = ["-f", "m4af", "-d", "aac", "-b", "128000", caf.path, m4aTemp.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, fm.fileExists(atPath: m4aTemp.path) else {
            let msg = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(domain: "MacCallRecorder", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "afconvert failed: \(msg)"])
        }

        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = caf.deletingPathExtension().lastPathComponent
        var dest = folder.appendingPathComponent(base + ".m4a")
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent("\(base) (\(n)).m4a")
            n += 1
        }
        try fm.moveItem(at: m4aTemp, to: dest)
        try fm.removeItem(at: caf)   // the app's own temporary file, no longer needed
        log("saved \(dest.path)")
        return dest
    }
}
