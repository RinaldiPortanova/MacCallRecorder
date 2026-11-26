import AppKit
import AVFoundation

/// Appends timestamped lines to ~/Library/Logs/MacCallRecorder.log (and keeps them in memory
/// for the --test report).
final class AppLog {
    private let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacCallRecorder.log")
    private(set) var lines: [String] = []
    private let lock = NSLock()

    func callAsFunction(_ message: String) {
        let f = ISO8601DateFormatter(); f.formatOptions.insert(.withFractionalSeconds)
        let stamp = f.string(from: Date())
        let line = "\(stamp) \(message)"
        lock.lock(); lines.append(line); lock.unlock()
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

/// Menu and alert texts: Italian when the app's preferred language is Italian (the Mac's first
/// language, or the one chosen for this app in System Settings → General → Language & Region →
/// Applications), English otherwise.
let isItalian = Locale.preferredLanguages.first?.lowercased().hasPrefix("it") ?? false
func L(_ italian: String, _ english: String) -> String { isItalian ? italian : english }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let log = AppLog()
    private var statusItem: NSStatusItem!
    private var recorder: Recorder?
    private var uiTimer: Timer?
    private var finalizing = 0

    // --test mode
    private var testSeconds: Double?
    private var testOutDir: URL?
    private var micHint: String?
    private var sayText: String?
    private var switchOutputName: String?
    private var stallSeconds: Double = 0
    private var variant: Recorder.Variant = .both
    private var latencyLogged = false
    private var testMicOff = false
    private var testToggleMicAt: Double?
    private var testFolder: String?
    private var testRawMic = false
    private var testFailVoiceAt: Double?

    private let defaults = UserDefaults.standard
    private let micKey = "microphoneUID"
    private let micMutedKey = "microphoneMuted"
    private let outputKey = "outputFolder"
    private let voiceProcessingKey = "voiceProcessing"

    /// The voice through Apple's voice processing (on unless switched off in the menu). A --test
    /// run uses it unless --raw-mic is given, and never reads or changes the saved choice.
    private var voiceProcessingOn: Bool {
        testSeconds != nil ? !testRawMic : (defaults.object(forKey: voiceProcessingKey) as? Bool ?? true)
    }

    /// Mic on/off. Remembered between recordings and launches (shown in the menu bar icon, so
    /// a forgotten "off" is visible). A --test run ignores the saved value and never changes it.
    private var micMuted = false

    private var workDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacCallRecorder/in-progress")
    }

    private let home = FileManager.default.homeDirectoryForCurrentUser

    /// The default destination, until another folder is chosen from the menu.
    private var defaultOutputDir: URL { home.appendingPathComponent("Music/MacCallRecorder") }

    /// The folder chosen from the menu, saved in the app's preferences so it survives a restart.
    /// A --test run uses --folder instead and never reads or changes the saved one.
    private var chosenFolderPath: String? {
        testSeconds != nil ? testFolder : defaults.string(forKey: outputKey)
    }

    /// Where a finished recording goes: the chosen folder if it still exists, otherwise the
    /// default one (for a --test run, its --out folder). `missing` is the chosen folder when it
    /// was not found (renamed, deleted, disk unplugged): the recording is never lost for that.
    private func resolveOutputDir() -> (url: URL, missing: String?) {
        let fallback = testOutDir ?? defaultOutputDir
        guard let path = chosenFolderPath else { return (fallback, nil) }
        return isFolder(path) ? (URL(fileURLWithPath: path), nil) : (fallback, path)
    }

    /// Crash leftovers always go to the real destination, even when a --test run finds them.
    private var realOutputDir: URL {
        if let p = defaults.string(forKey: outputKey), isFolder(p) { return URL(fileURLWithPath: p) }
        return defaultOutputDir
    }

    private func isFolder(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// "~/Music/…" instead of the full path, for the menu and the alerts.
    private func displayPath(_ url: URL) -> String {
        let p = url.path, h = home.path
        return p.hasPrefix(h + "/") ? "~" + p.dropFirst(h.count) : p
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        parseArguments()
        micMuted = testSeconds != nil ? testMicOff : defaults.bool(forKey: micMutedKey)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.autoenablesItems = false   // honour each item's isEnabled (see menuNeedsUpdate)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusButton()
        log("launched (macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")
        recoverLeftovers()

        if let seconds = testSeconds {
            runTest(seconds: seconds)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if recorder != nil { stopRecording(synchronous: true) }
        // Never quit in the middle of converting/moving a recording.
        if finalizing > 0 {
            log("quit requested while saving: waiting for the save to finish")
            quitWhenSaved = true
            return .terminateLater
        }
        return .terminateNow
    }

    private var quitWhenSaved = false
    private var activity: NSObjectProtocol?

    private func parseArguments() {
        let args = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        testSeconds = value(after: "--test").flatMap(Double.init)
        testOutDir = value(after: "--out").map { URL(fileURLWithPath: $0) }
        micHint = value(after: "--mic")
        sayText = value(after: "--say")
        switchOutputName = value(after: "--switch-output")
        stallSeconds = value(after: "--stall-writer").flatMap(Double.init) ?? 0
        variant = value(after: "--variant").flatMap(Recorder.Variant.init(rawValue:)) ?? .both
        testMicOff = args.contains("--mic-off")
        testToggleMicAt = value(after: "--toggle-mic").flatMap(Double.init)
        testFolder = value(after: "--folder")
        testRawMic = args.contains("--raw-mic")
        testFailVoiceAt = value(after: "--fail-voice").flatMap(Double.init)
    }

    // MARK: - Recordings folder

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("Usa questa cartella", "Use This Folder")
        panel.message = L("Dove salvare le registrazioni.", "Where to save the recordings.")
        panel.directoryURL = resolveOutputDir().url
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setOutputFolder(url)
    }

    /// Saves the chosen folder (nil = back to the default). Takes effect at the next save, so
    /// a recording in progress also goes to the new folder when it stops.
    private func setOutputFolder(_ url: URL?) {
        guard let url, url.standardizedFileURL.path != defaultOutputDir.standardizedFileURL.path else {
            defaults.removeObject(forKey: outputKey)
            log("output folder: default (\(defaultOutputDir.path))")
            return
        }
        defaults.set(url.path, forKey: outputKey)
        log("output folder set to \(url.path)")
    }

    /// Switches the microphone on or off: before a recording (applies from its first second)
    /// or during one (takes effect immediately, the rest of the file keeps going).
    private func setMicMuted(_ muted: Bool) {
        micMuted = muted
        if testSeconds == nil { defaults.set(muted, forKey: micMutedKey) }
        if let rec = recorder {
            rec.micMuted = muted
            log(String(format: "microphone %@ at %.1f s into the recorded audio",
                       muted ? "muted" : "unmuted", rec.stats.seconds))
        } else {
            log("microphone \(muted ? "off" : "on") for the next recordings")
        }
        statusLine?.title = statusText()
        updateStatusButton()
    }

    // MARK: - Recording

    private func toggleRecording() {
        if recorder == nil { startRecording() } else { stopRecording(synchronous: false) }
    }

    private func startRecording(onStarted: (() -> Void)? = nil) {
        guard recorder == nil else { return }
        ensureMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.log("microphone permission denied")
                self.alert(L("Permesso microfono negato", "Microphone access denied"),
                           L("Apri Impostazioni di Sistema → Privacy e sicurezza → Microfono e attiva MacCallRecorder.",
                             "Open System Settings → Privacy & Security → Microphone and turn on MacCallRecorder."))
                return
            }
            guard let mic = AudioDevices.pickMicrophone(preferredUID: self.defaults.string(forKey: self.micKey),
                                                        nameHint: self.micHint) else {
                self.alert(L("Nessun microfono", "No microphone"),
                           L("Non trovo nessun microfono collegato.", "No microphone is connected."))
                return
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
            let caf = self.workDir.appendingPathComponent("\(formatter.string(from: Date())) \(L("registrazione", "recording")).caf")
            let rec = Recorder(mic: mic, cafURL: caf, variant: self.variant, voiceProcessing: self.voiceProcessingOn,
                               log: { [weak self] in self?.log($0) })
            rec.testStallSeconds = self.testSeconds != nil ? self.stallSeconds : 0
            rec.micMuted = self.micMuted
            self.latencyLogged = false
            if let out = AudioDevices.defaultOutput() { self.log("current output: \(out.summary)") }
            self.log("microphone: \(mic.summary)\(self.micMuted ? " (muted at start)" : "")"
                     + ", voice processing \(self.voiceProcessingOn ? "on" : "off")")
            do {
                try rec.start()
            } catch {
                self.log("start failed: \(error)")
                self.alert(L("Impossibile avviare la registrazione", "Could not start the recording"), "\(error)")
                return
            }
            self.recorder = rec
            // Keep macOS from throttling the app (App Nap) or idle-sleeping during a recording.
            self.activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                                 reason: "Audio recording in progress")
            self.startUITimer()
            self.updateStatusButton()
            onStarted?()
        }
    }

    @discardableResult
    private func stopRecording(synchronous: Bool, completion: ((URL?) -> Void)? = nil) -> Recorder.Stats? {
        guard let rec = recorder else { completion?(nil); return nil }
        rec.stop()
        recorder = nil
        uiTimer?.invalidate(); uiTimer = nil
        let s = rec.stats
        log(String(format: "stopped: %.1f s, %lld frames, peaks mic %.4f / system %.4f, rms mic %.4f / system %.4f, callbacks %d, write errors %d (first %d), dropped %.1f s, max backlog %.1f s, frame mismatches %d, mic muted %.1f s",
                   s.seconds, s.frames, s.micPeak, s.sysPeak, s.micRMS, s.sysRMS, s.callbacks, s.writeErrors,
                   s.firstWriteError, Double(s.droppedFrames) / max(rec.sampleRate, 1), s.maxBacklogSeconds, s.frameMismatches,
                   s.mutedSeconds) + "; voice: \(s.voice); align: \(s.alignment)")
        let caf = rec.cafURL
        let (folder, missingFolder) = resolveOutputDir()
        if let m = missingFolder { log("chosen folder not found: \(m), saving into \(folder.path)") }
        let work = { [log] () -> URL? in
            do { return try Finalizer.finalize(caf: caf, into: folder, log: { log($0) }) } catch {
                log("finalize failed (the CAF stays in \(caf.deletingLastPathComponent().path)): \(error)")
                return nil
            }
        }
        let done = { [weak self] (url: URL?) in
            guard let self else { return }
            if let a = self.activity { ProcessInfo.processInfo.endActivity(a); self.activity = nil }
            self.updateStatusButton()
            if let m = missingFolder {
                self.alert(L("Cartella registrazioni non trovata", "Recordings folder not found"),
                           L("La cartella scelta non esiste più:\n\(m)\n\nLa registrazione va in:\n\(self.displayPath(folder))\n\nPuoi sceglierne un'altra dal menu → Cartella.",
                             "The chosen folder no longer exists:\n\(m)\n\nThe recording goes to:\n\(self.displayPath(folder))\n\nYou can choose another one from the menu → Folder."))
            }
            if s.hasProblems || url == nil {
                self.reportProblem(stats: s, sampleRate: rec.sampleRate, saved: url, folder: folder)
            }
            completion?(url)
            if self.quitWhenSaved && self.finalizing == 0 { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        if synchronous {
            done(work())
        } else {
            finalizing += 1
            updateStatusButton()
            DispatchQueue.global(qos: .userInitiated).async {
                let url = work()
                DispatchQueue.main.async {
                    self.finalizing -= 1
                    done(url)
                }
            }
        }
        return s
    }

    /// Never fail silently: tell the user when part of a recording was lost or not saved.
    private func reportProblem(stats s: Recorder.Stats, sampleRate: Double, saved: URL?, folder: URL) {
        var lines: [String] = []
        if saved == nil {
            lines.append(L("Il file non è stato salvato in \(folder.path). L'audio registrato resta in ~/Library/Application Support/MacCallRecorder/in-progress/ e verrà recuperato al prossimo avvio.",
                           "The file was not saved in \(folder.path). The recorded audio stays in ~/Library/Application Support/MacCallRecorder/in-progress/ and will be recovered at the next launch."))
        }
        if s.droppedFrames > 0 {
            lines.append(String(format: L("Persi %.1f secondi di audio: il salvataggio su disco è rimasto indietro.",
                                          "%.1f seconds of audio lost: saving to disk fell behind."), Double(s.droppedFrames) / max(sampleRate, 1)))
        }
        if s.writeErrors > 0 {
            lines.append(L("\(s.writeErrors) errori di scrittura su disco (codice \(s.firstWriteError)).",
                           "\(s.writeErrors) disk write errors (code \(s.firstWriteError))."))
        }
        if let at = s.voiceLostAt {
            lines.append(String(format: L("La pulizia della voce si è fermata a %d:%02d e il microfono non ha potuto sostituirla: da lì la tua voce non è stata registrata (l'audio del sistema sì).",
                                          "Voice processing stopped at %d:%02d and the microphone could not take over: your voice was not recorded from there (the system audio was)."),
                                Int(at) / 60, Int(at) % 60))
        }
        alert(L("Problema con la registrazione", "Problem with the recording"),
              lines.joined(separator: "\n\n") + L("\n\nDettagli: ", "\n\nDetails: ") + "~/Library/Logs/MacCallRecorder.log")
    }

    /// CAF files left in the work folder by a crash are converted and delivered at launch,
    /// always to the real output folder (even during a --test run). A CAF modified in the last
    /// two minutes may belong to another running instance that is still recording: left alone.
    private func recoverLeftovers() {
        let files = (try? FileManager.default.contentsOfDirectory(at: workDir,
                                                                 includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cafs = files.filter { url in
            guard url.pathExtension == "caf" else { return false }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return Date().timeIntervalSince(modified ?? .distantPast) > 120
        }
        guard !cafs.isEmpty else { return }
        log("recovering \(cafs.count) leftover recording(s)")
        let folder = realOutputDir
        DispatchQueue.global(qos: .utility).async { [log] in
            for caf in cafs {
                do { _ = try Finalizer.finalize(caf: caf, into: folder, log: { log($0) }) }
                catch { log("recovery failed for \(caf.lastPathComponent): \(error)") }
            }
        }
    }

    private func ensureMicrophonePermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    // MARK: - Self-test (--test SECONDS [--out DIR] [--mic NAME])

    private func runTest(seconds: Double) {
        log("TEST mode: \(seconds) s, output \(resolveOutputDir().url.path)")
        if let f = testFolder {
            log("TEST folder \(f)")
        }
        log("default output: \(AudioDevices.defaultOutput()?.summary ?? "none")")
        log("default input: \(AudioDevices.defaultInput()?.summary ?? "none")")
        for d in AudioDevices.all() { log("device: \(d.summary)") }
        startRecording { [weak self] in
            self?.whenFlowing { self?.testRecordingIsFlowing(seconds: seconds) }
        }
        // Safety net: never hang forever (e.g. a permission dialog left open).
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 120) { [weak self] in
            self?.log("TEST timeout")
            self?.writeReportAndQuit()
        }
    }

    /// Polls until the recorder delivers its first audio, then calls `action`.
    private func whenFlowing(_ action: @escaping () -> Void) {
        guard let rec = recorder else { return }
        if rec.isFlowing {
            logLatencyOnce(rec)
            action()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.whenFlowing(action) }
        }
    }

    private func logLatencyOnce(_ rec: Recorder) {
        guard !latencyLogged, let ms = rec.startupLatencyMs else { return }
        latencyLogged = true
        log(String(format: "first audio arrived %.0f ms after start", ms))
    }

    private func testRecordingIsFlowing(seconds: Double) {
        do {
            // Optional: --switch-output NAME changes the output device mid-recording (like
            // connecting headphones during a call), then restores it at the end.
            var restoreOutput: AudioDeviceID?
            var sayDelay = 1.0
            if let target = switchOutputName?.lowercased(),
               let dev = AudioDevices.all().first(where: { $0.outputChannels > 0 && $0.name.lowercased().contains(target) }) {
                sayDelay = 2.5
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    restoreOutput = AudioDevices.defaultOutput()?.id
                    let st = AudioDevices.setDefaultOutput(dev.id)
                    self?.log("TEST switched output to \(dev.name) (status \(st))")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds - 0.2) { [weak self] in
                    if let id = restoreOutput {
                        AudioDevices.setDefaultOutput(id)
                        self?.log("TEST restored output to \(AudioDevices.device(id)?.name ?? "?")")
                    }
                }
            }
            // Optional: --toggle-mic SECONDS switches the mic off (or on, with --mic-off) mid-test.
            if let at = testToggleMicAt {
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                    guard let self else { return }
                    self.setMicMuted(!self.micMuted)
                }
            }
            // Optional: --fail-voice SECONDS makes voice processing "die" mid-test (fallback check).
            if let at = testFailVoiceAt {
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                    self?.log("TEST failing voice processing")
                    self?.recorder?.testFailVoice()
                }
            }
            // Optional test sound through the system output: --say "some text".
            if let text = sayText {
                DispatchQueue.main.asyncAfter(deadline: .now() + sayDelay) { [weak self] in
                    self?.log("TEST playing speech through the system output")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                    p.arguments = [text]
                    try? p.run()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self else { return }
                if let out = AudioDevices.defaultOutput() { self.log("output at end: \(out.summary)") }
                self.stopRecording(synchronous: true) { url in
                    self.log("TEST result file: \(url?.path ?? "none")")
                    self.writeReportAndQuit()
                }
            }
        }
    }

    private func writeReportAndQuit() {
        if let dir = testOutDir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? log.lines.joined(separator: "\n").appending("\n")
                .write(to: dir.appendingPathComponent("test-report.txt"), atomically: true, encoding: .utf8)
        }
        NSApp.terminate(nil)
    }

    // MARK: - Menu bar UI

    private func startUITimer() {
        uiTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)   // keeps updating while the menu is open
        uiTimer = t
    }

    private var lastLevels = "", levelItem: NSMenuItem?, statusLine: NSMenuItem?

    private func tick() {
        guard let rec = recorder else { return }
        logLatencyOnce(rec)
        let voice = micMuted ? L("Voce: disattivata", "Voice: off") : L("Voce", "Voice") + " \(bar(rec.recentMicPeak))"
        lastLevels = "\(voice)   " + L("Sistema", "System") + " \(bar(rec.recentSysPeak))"
        rec.recentMicPeak = 0
        rec.recentSysPeak = 0
        levelItem?.title = lastLevels
        statusLine?.title = statusText()
        updateStatusButton()
    }

    private func statusText() -> String {
        let micOff = micMuted ? L(" — microfono disattivato", " — microphone off") : ""
        if let rec = recorder {
            var warning = (rec.droppedFrames > 0 || rec.writeErrors > 0) ? L("  ⚠️ audio perso", "  ⚠️ audio lost") : ""
            if rec.voiceLostAt != nil { warning += L("  ⚠️ voce persa", "  ⚠️ voice lost") }
            else if rec.voiceProcessing && rec.voiceFailed { warning += L("  ⚠️ voce senza pulizia", "  ⚠️ voice not processed") }
            return rec.isFlowing ? L("Registrazione in corso", "Recording") + " — \(elapsed(rec))\(micOff)\(warning)"
                                 : L("Avvio della registrazione…", "Starting the recording…")
        }
        return finalizing > 0 ? L("Salvataggio in corso…", "Saving…") : L("Pronto", "Ready") + micOff
    }

    private func bar(_ peak: Float) -> String {
        // Map peak to 0...8 blocks on a dB scale (-60 dB ... 0 dB).
        let db = peak > 0 ? 20 * log10(peak) : -100
        let n = max(0, min(8, Int(((db + 60) / 60 * 8).rounded())))
        return String(repeating: "▮", count: n) + String(repeating: "▯", count: 8 - n)
    }

    private func elapsed(_ rec: Recorder) -> String {
        let s = Int(Date().timeIntervalSince(rec.startDate))
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        if let rec = recorder, rec.isFlowing {
            // Red = recording; a slashed mic = recording the system audio only.
            button.image = NSImage(systemSymbolName: micMuted ? "mic.slash.circle.fill" : "record.circle.fill",
                                   accessibilityDescription: L("Registrazione", "Recording"))
            button.contentTintColor = .systemRed
            button.title = " " + elapsed(rec)
        } else if recorder != nil {
            // Started, but the first audio has not arrived yet: don't show red until it has.
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: L("Avvio", "Starting"))
            button.contentTintColor = .systemOrange
            button.title = L(" avvio…", " starting…")
        } else {
            let idle = micMuted ? "mic.slash.circle" : "mic.circle"
            button.image = NSImage(systemSymbolName: finalizing > 0 ? "hourglass" : idle,
                                   accessibilityDescription: "MacCallRecorder")
            button.contentTintColor = nil
            button.title = ""
        }
        button.imagePosition = .imageLeading
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let recording = recorder != nil

        let status = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusLine = status
        if recording {
            let levels = NSMenuItem(title: lastLevels.isEmpty ? L("Livelli…", "Levels…") : lastLevels, action: nil, keyEquivalent: "")
            levels.isEnabled = false
            menu.addItem(levels)
            levelItem = levels
        } else {
            levelItem = nil
        }

        menu.addItem(item(recording ? L("Ferma registrazione", "Stop Recording") : L("Avvia registrazione", "Start Recording")) { [weak self] in
            self?.toggleRecording()
        })
        // Mic on/off: works before and during a recording.
        menu.addItem(item(micMuted ? L("Riattiva microfono", "Turn Microphone On") : L("Disattiva microfono", "Turn Microphone Off")) { [weak self] in
            guard let self else { return }
            self.setMicMuted(!self.micMuted)
        })
        menu.addItem(.separator())

        // Microphone choice. The device is fixed for the whole recording (the mic is part of the
        // recording's audio device), so the list is greyed out until the recording stops.
        let micMenu = NSMenu()
        micMenu.autoenablesItems = false
        if recording {
            let hint = NSMenuItem(title: L("Si cambia a registrazione ferma", "Can be changed when not recording"), action: nil, keyEquivalent: "")
            hint.isEnabled = false
            micMenu.addItem(hint)
            micMenu.addItem(.separator())
        }
        let current = recorder?.mic
            ?? AudioDevices.pickMicrophone(preferredUID: defaults.string(forKey: micKey))
        for mic in AudioDevices.inputs() {
            let label = mic.isBluetooth ? "\(mic.name) " + L("(Bluetooth: qualità telefonica)", "(Bluetooth: phone-call quality)") : mic.name
            let mi = item(label) { [weak self] in
                guard let self else { return }
                self.defaults.set(mic.uid, forKey: self.micKey)
                self.log("microphone set to \(mic.summary)")
            }
            mi.state = mic.uid == current?.uid ? .on : .off
            mi.isEnabled = !recording
            micMenu.addItem(mi)
        }
        // Apple's voice processing for the voice track (on by default). Its mode (Standard,
        // Voice Isolation, Wide Spectrum) is chosen in Control Center while the app records.
        micMenu.addItem(.separator())
        let vp = item(L("Pulizia voce di Apple", "Apple Voice Processing")) { [weak self] in
            guard let self else { return }
            let on = !self.voiceProcessingOn
            self.defaults.set(on, forKey: self.voiceProcessingKey)
            self.log("voice processing \(on ? "on" : "off") for the next recordings")
        }
        vp.state = (recorder?.voiceProcessing ?? voiceProcessingOn) ? .on : .off
        vp.isEnabled = !recording
        micMenu.addItem(vp)
        let modeHint = NSMenuItem(title: L("Modalità: Centro di Controllo → Modalità microfono", "Mode: Control Center → Mic Mode"), action: nil, keyEquivalent: "")
        modeHint.isEnabled = false
        micMenu.addItem(modeHint)
        let micRoot = NSMenuItem(title: L("Microfono: ", "Microphone: ") + (current?.name ?? L("nessuno", "none"))
                                     + (micMuted ? L(" (disattivato)", " (off)") : ""),
                                 action: nil, keyEquivalent: "")
        micRoot.submenu = micMenu
        menu.addItem(micRoot)

        // Recordings folder: where it is, open it, change it (remembered across restarts).
        let (folder, missing) = resolveOutputDir()
        menu.addItem(item(L("Apri cartella registrazioni", "Open Recordings Folder")) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        })
        let folderMenu = NSMenu()
        folderMenu.autoenablesItems = false
        let pathLine = NSMenuItem(title: displayPath(folder), action: nil, keyEquivalent: "")
        pathLine.isEnabled = false
        folderMenu.addItem(pathLine)
        if let m = missing {
            let warn = NSMenuItem(title: L("⚠️ Cartella scelta non trovata: ", "⚠️ Chosen folder not found: ") + displayPath(URL(fileURLWithPath: m)),
                                  action: nil, keyEquivalent: "")
            warn.isEnabled = false
            folderMenu.addItem(warn)
        }
        folderMenu.addItem(.separator())
        folderMenu.addItem(item(L("Cambia cartella…", "Change Folder…")) { [weak self] in self?.chooseOutputFolder() })
        if chosenFolderPath != nil {
            folderMenu.addItem(item(L("Torna alla cartella predefinita", "Back to the Default Folder") + " (\(displayPath(defaultOutputDir)))") { [weak self] in
                self?.setOutputFolder(nil)
            })
        }
        let folderRoot = NSMenuItem(title: L("Cartella: ", "Folder: ") + folder.lastPathComponent + (missing != nil ? " ⚠️" : ""),
                                    action: nil, keyEquivalent: "")
        folderRoot.submenu = folderMenu
        menu.addItem(folderRoot)
        menu.addItem(.separator())
        menu.addItem(item(L("Esci", "Quit")) { NSApp.terminate(nil) })
    }

    // Closure-based menu items.
    private var actions: [NSMenuItem: () -> Void] = [:]

    private func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: "")
        mi.target = self
        actions[mi] = action
        return mi
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        actions[sender]?()
    }

    private func alert(_ title: String, _ text: String) {
        log("alert: \(title) — \(text)")
        guard testSeconds == nil else { return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
