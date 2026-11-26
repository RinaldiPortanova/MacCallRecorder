# MacCallRecorder: technical notes

How the app works and why, the measurements behind each choice, and the rules for changing it.
For what the app is and how to install it, see `README.md`.

## Scope
A small macOS menu-bar app that records, at the same time and into one stereo file:
- the **system output audio**: everything the Mac plays, such as the other people on a
  Teams/Zoom/Meet/FaceTime call, a video, or a browser tab (right channel);
- the **microphone**: the user's own voice (left channel).

It must keep working with **Bluetooth headphones**, with no third-party driver, no cloud, no
subscription and no API key.

## How it works (technical choices, in plain words)
- **System audio: Core Audio "process tap"** (Apple API, macOS 14.2+). macOS hands the app a
  digital copy of all audio being played, taken *before* it reaches the speakers or headphones.
  That is why the output device (built-in speakers, HDMI monitor, AirPods, any Bluetooth headset)
  makes no difference. No third-party driver (BlackHole, Loopback) is needed.
- **Microphone: chosen explicitly**, by default the Mac's built-in mic. Reason: when any app opens
  a *Bluetooth* headset's microphone, macOS switches the headset to "phone call" mode (Bluetooth
  HFP profile). Listening quality drops and the voice is recorded at telephone quality. With the
  built-in mic and the headset used only for listening, both stay at full quality. A headset mic
  can still be chosen from the menu.
- **The voice goes through Apple's voice processing** (menu Microphone → Apple Voice Processing,
  on by default). This is the same cleaning a call app gets: echo and noise reduction, automatic
  level, and the Mic Mode chosen for MacCallRecorder in Control Center (Standard, Voice Isolation,
  or Wide Spectrum, which keeps every voice in a room). Why, measured on macOS 27.2 with a MacBook
  Air: while a call app (Meet in a browser in the test) uses voice processing, macOS hands every
  other app the **raw capsules** of the built-in mic (3 channels instead of 1, before combining,
  cleaning and gain). A real 28-minute call came out with the voice ~18 dB too low, and a test
  call ~28 dB too low. Side by side on the same speech, Apple's cleaning gave the voice at -29 dB
  and 35 dB above the background, against -67 dB and 16 dB for the raw capsules.
  - **Side effect, measured:** while voice processing runs, macOS turns *other* apps' sound down
    by ~8 dB (music, a video), even at the minimum ducking level. On the Mac this cannot be
    switched off (Apple header: the off switch is iOS-only and deprecated). The call app's own
    audio was **not** lowered in a real-call test (a second participant joined from a phone).
  - **Mic Modes are per app, but not fully independent:** changing the call app's mode from
    Voice Isolation to Standard mid-call made our cleaning lighter too (one test). Any Mic Mode
    change restarts the mic for ~0.6 s: that moment is silence in the voice track.
  - **Choosing the mic for voice processing:** it must be set on the voice-processing unit
    *after* switching it on (`kAudioOutputUnitProperty_CurrentDevice`, element 1). Before, macOS
    refuses it (-10851). The engine also needs its output side created before voice processing
    is enabled, or it fails to start (-10875). If the chosen mic cannot be used, the raw mic is
    recorded, never another mic.
  - **Configuration changes** (the mic switching between its 1- and 3-channel modes, another app
    starting voice processing, an output switch) post `AVAudioEngineConfigurationChange`, but the
    engine usually keeps running. The app checks 0.3 s later and only restarts it if it stopped.
    Rebuilding at every notification caused a restart loop (each new engine reconfigures the mic).
  - **Fallback:** if voice processing cannot start, or dies mid-recording, the raw mic is read
    directly from then on (quieter during calls, no cleaning) and the menu shows "⚠️ voice not
    processed". If even that fails, the menu shows "⚠️ voice lost" and an alert follows at Stop.
  - Startup: voice processing takes ~1.1 s to start; the system audio is started at the same
    time, so a recording is fully running ~1-1.5 s after Start.
- **Microphone on/off** (menu "Turn Microphone Off / On"), usable before and during a recording.
  While off, the mic stays open (its stream keeps the voice track's timing) but the left channel
  is written as silence, with a 10 ms fade at each switch so there is no click. The setting is
  remembered across recordings and launches, and it is always visible: a slashed-mic icon in the
  menu bar, "(off)" next to the mic name, "Voice: off" in the level meter. Side effect: macOS
  still shows the orange "mic in use" dot. The log records each switch with its time in the
  recording and the total muted seconds. Not opening the mic at all when a recording starts
  muted would remove the orange dot, but the mic could then not be switched back on mid-recording.
- **Changing the mic device during a recording is not possible.** The mic is fixed at Start (in
  the voice-processing unit, or in the aggregate device). The device list is greyed out during a
  recording and the choice applies from the next one. (`NSMenu.autoenablesItems` must be off,
  otherwise AppKit re-enables the items and they *look* clickable.)
- **Two independent streams, aligned by time stamps.** The system audio comes from a private
  "aggregate device" that holds **only the tap**; the voice from its own stream (voice
  processing, or the raw mic read directly when it is off). Each stream goes into its own 60 s
  buffer together with the host time of its samples, and the writer keeps the two tracks aligned:
  a start offset or a gap (> 20 ms) is filled with silence in the track that is ahead, slow clock
  drift is absorbed by repeating or skipping up to 4 voice samples at a time (inaudible), and a
  stream that stops for over a second is replaced by silence until it returns. The log prints an
  "align:" line every minute and a summary at Stop. Measured over 5 minutes: after the first
  seconds the tracks stay within 2 ms, with ~1.4 ppm drift between the two clocks.
  - Why the mic is not inside the aggregate: with it, every output switch and every mic restart
    (a Mic Mode change) also cut ~0.6-0.75 s of system audio.
  - Measured limit, all layouts: switching the output (headphones → speakers) mid-recording while
    a mic is running loses ~0.6 s of system audio (without any mic running, nothing was lost).
  - The original layout (mic + tap in one aggregate on the mic's clock, drift compensation on the
    tap) is still used when the mic runs at another sample rate than the system audio (e.g. some
    Bluetooth headset mics), because the aggregate resamples. Raw mic only in that case.
- **Output keep-alive (measured on macOS 27.2):** an aggregate device that contains a tap
  delivers **nothing at all** until some app plays sound: the tap only runs while the output
  device runs. The recorder therefore plays **silence** on the current output device for the
  whole recording. It is output-only, so a Bluetooth headset stays in high-quality mode. A
  listener moves the keep-alive when the output device changes (e.g. AirPods connected mid-call).
- **Permission prompts block the start:** while macOS shows the "record system audio" prompt,
  `AudioDeviceStart` waits. Every rebuild (new ad-hoc signature) triggers the prompts again, and
  a click on a prompt whose process has already quit is not stored.
- **File layout: stereo, left = microphone (me), right = system audio (the others).** A mono
  mixdown (what speech-to-text tools such as Whisper use) contains both voices. The split also
  lets a later step tell "me" from "them" without AI speaker diarization.
- **Writing to disk never blocks the audio and never fails silently.** An early version used
  `ExtAudioFileWriteAsync`. In a real 13-minute recording, a write failed after ~87 s, and that
  API then returned an error for every later write: only the first 87 s survived and nothing told
  the user. Now the audio threads put the audio into 60-second lock-free buffers
  (`RingBuffer.swift`). A separate writer thread empties them every 100 ms with normal writes,
  and a failed write is logged with its code while writing continues. During a recording the app
  also holds a "user-initiated activity", so macOS does not throttle it (App Nap). At stop,
  dropped audio or write errors show an alert and a ⚠️ in the menu. Tested with `--stall-writer`:
  writer frozen 20 s → backlog 20 s, nothing lost.
- **Recordings folder** (menu Folder). Default: `~/Music/MacCallRecorder`. "Change Folder…" picks
  another one, and "Back to the Default Folder" undoes it. The choice is saved in the app's
  preferences (`defaults` key `outputFolder` of `local.maccallrecorder`), so it survives a
  restart. It is read at save time, so a recording in progress also goes to a folder chosen while
  it runs. A chosen folder that no longer exists (renamed, deleted, disk unplugged) is never
  recreated: the recording goes to the default folder with an alert, and the menu shows ⚠️.
- **Crash-safe recording:** audio is first written as CAF (16-bit) into
  `~/Library/Application Support/MacCallRecorder/in-progress/`. CAF stays readable even if the
  app or Mac crashes. On stop, the file is converted to AAC `.m4a` (~58 MB/hour) with the
  system's `afconvert` and only then **moved** into the recordings folder. A half-written file
  therefore never appears there, where a watching tool (e.g. an automatic transcription) could
  pick it up. Leftover CAF files from a crash are recovered at the next launch, always into the
  real output folder (even from a `--test` run), and only when untouched for 2+ minutes, so the
  live file of another running instance is left alone. Quitting while a recording is being saved
  waits for the save.
- **Languages:** menu and alerts in English, or Italian when the app's preferred language is
  Italian (`L(italian, english)` in `AppDelegate.swift`; the permission texts in
  `Resources/*.lproj/InfoPlist.strings`). To force a language for this app only: System Settings
  → General → Language & Region → Applications, or
  `defaults write local.maccallrecorder AppleLanguages -array it`. Log lines stay in English.
- **No third-party dependencies.** Swift + Apple frameworks only, built with SwiftPM from the
  Command Line Tools (Xcode not required).

## Build and run
```bash
./build.sh            # builds build/MacCallRecorder.app (ad-hoc signed)
./build.sh --install  # same, then moves it into /Applications (old version → Trash)
open /Applications/MacCallRecorder.app
```
- `--install` refuses while the app is running, so a recording is never cut.
- Tests: do not run `--test` while the menu app may be recording.
- First run: macOS asks for **Microphone** and **System audio recording** permission. Click Allow.
- The build is ad-hoc signed (no Apple developer certificate). After a rebuild, macOS may ask
  for the permissions again.
- Self-test, with no menu interaction:
  `open -W -n build/MacCallRecorder.app --args --test 12 --out /some/dir` records 12 s (counted
  from the first audio) and writes `test-report.txt` (devices, buffer layout, start latency) plus
  the `.m4a` into that folder. Full stats line: `~/Library/Logs/MacCallRecorder.log`.
  Extra test flags: `--say "text"` (speaks through the system output 1 s in),
  `--switch-output NAME` (switches output to that device mid-test and restores it),
  `--mic NAME|default`, `--stall-writer SECONDS` (freezes the disk writer once, 3 s in),
  `--mic-off` (starts with the mic switched off), `--toggle-mic SECONDS` (switches the mic
  off, or back on with `--mic-off`, that many seconds after the audio starts),
  `--folder PATH` (acts as the folder chosen from the menu; `--out` then acts as the default
  folder, so a missing `--folder` falls back to `--out`),
  `--raw-mic` (records without voice processing), `--fail-voice SECONDS` (makes voice
  processing "die" mid-test, to check the fallback to the raw mic),
  `--variant tapOnly|micOnly` (diagnosis only). A test run uses voice processing unless
  `--raw-mic` is given, and ignores and never changes the saved settings (mic on/off, folder,
  voice processing).
- Checking a test file: split channels with `ffmpeg … channelsplit`, then look at per-second
  peaks or run a speech-to-text tool on each channel (left = mic, right = system).
- `build/MacCallRecorder.app/Contents/MacOS/MacCallRecorder --list-devices` prints the audio
  devices it sees.

## Rules
- Recordings are binaries: never committed (see `.gitignore`). Test recordings go to a scratch
  folder, never into a real recordings folder.
- Keep the app dependency-free. Propose any new framework or tool before adding it.
- The repository is public: no personal names, paths, accounts or recordings in code, docs or
  commit messages. Personal working notes go in `session-log.md`, which is git-ignored (local
  only); public history goes in `CHANGELOG.md`.
- Recording other people: legal consent is the user's responsibility. The app does not
  announce itself.
