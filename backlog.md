# MacCallRecorder: backlog

Ideas and next steps. Remove an item once it is done.

- **Real Bluetooth test:** record a short call or a video with Bluetooth headphones: (1) connected
  before Start, (2) connected mid-recording. Check both channels in the `.m4a`, and that the
  headset does not drop to "phone call" quality when the built-in mic is selected. Then repeat
  with the headset mic chosen from the menu (that one may run at another rate and fall back to
  the raw mic without voice processing: check the log).
- **Signed download:** a Developer ID signature and notarization would let people download a
  ready app instead of building it, and would stop macOS from asking the permissions again after
  each update.
- **Start at login (optional).**
- **Speaker labels for free:** a transcription step can use the stereo split (left = me,
  right = others) instead of AI speaker diarization.
- **Check the voice/system alignment against a real sound:** the two tracks are aligned from
  Apple's time stamps (consistent over time, not yet checked against a real event). Test: a clap
  near the Mac with the output on the speakers, with and without `--raw-mic`, and compare where
  it falls in each track.
- **Mic Mode change mid-call:** check that the system track no longer loses ~0.6 s at the change
  now that the mic is outside the system-audio device (expected, not yet measured; the voice
  track does).
- **Echo with speakers:** voice processing should remove the others' voices coming back through
  the speakers into the mic. Check once in a real call on speakers.
- **Mic off without the orange dot (optional):** when a recording *starts* muted, skip opening
  the mic entirely. Trade-off: the mic could then not be switched back on until the next recording.
