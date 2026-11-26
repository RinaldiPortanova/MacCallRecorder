import AppKit

// Command-line helper: list the audio devices and exit (no permissions needed).
if CommandLine.arguments.contains("--list-devices") {
    print("default output: \(AudioDevices.defaultOutput()?.summary ?? "none")")
    print("default input:  \(AudioDevices.defaultInput()?.summary ?? "none")")
    print("would record mic: \(AudioDevices.pickMicrophone(preferredUID: UserDefaults.standard.string(forKey: "microphoneUID"))?.summary ?? "none")")
    for d in AudioDevices.all() { print("- \(d.summary)") }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu-bar only, no Dock icon
app.run()
