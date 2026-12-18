# Call tools

Helpers for recording phone and FaceTime calls placed from the Mac with
MeetingScribe's **Samtalsläge** (call mode). See the main README, *Call mode*,
for why calls need this routing.

```
Phone/FaceTime ─► avconferenced ─► BlackHole 2ch ─┬─► MeetingScribe (call mode records the far end)
                                                  └─► call-monitor ─► your headset (you hear the call)
headset microphone (system input) ────────────────────► MeetingScribe (your voice)
```

## 1. Install BlackHole 2ch

BlackHole is a free virtual audio device ("loopback"): what is played to its
output comes back out of its input. MeetingScribe records the call from it.

```bash
brew install blackhole-2ch
```

…or download the installer from <https://existential.audio/blackhole/>
(the **2ch** version is enough). Log out and back in, or restart, if it does not
show up right away.

Check that it is there:

```bash
tools/call/build.sh && tools/call/bin/audiodev list | grep BlackHole
# in/out  BlackHole2ch_UID  BlackHole 2ch
```

It also appears in *System Settings › Sound* and in *Audio MIDI Setup*. No
further setup in Audio MIDI Setup is needed — in particular **no** aggregate or
multi-output device: the call daemon refuses multi-output devices, and an
aggregate that contains BlackHole as your *input* makes MeetingScribe record
the call as your voice (the checklist warns about that).

## 2. Before every call

**With MeetingScribe** you need none of the scripts: connect your headset, make
it the sound output, and tick **Samtalsläge**. The app routes the Mac, starts
monitoring, keeps it routed (re-routes if the headset reconnects) and restores
the output when you untick call mode or quit. Wait for the green checklist, then
press **Spela in samtal** and place or answer the call.

**Without MeetingScribe** (e.g. recording with another app), use the scripts:

1. Connect your headset (e.g. AirPods) and make it the Mac's sound output.
2. Double-click **`start.command`**. It
   - remembers that headset,
   - sets the Mac's **input** to the headset's microphone,
   - raises every real microphone below 50 % input volume to 80 % — the call may
     use any of them (the Phone app has its own *Video › Mikrofon* choice), and
     the other side hears that level,
   - sets the Mac's **output** to BlackHole 2ch,
   - starts `call-monitor`, which plays BlackHole on the headset (+12 dB).
3. In MeetingScribe tick **Samtalsläge** and wait until the checklist is green.
4. Press **Spela in samtal**, then place or answer the call.

After the call: **Stoppa och transkribera** in MeetingScribe, then double-click
**`stop.command`** — it stops monitoring and gives the output back to the headset.

Order matters: a call keeps the output that was current when it started. If the
headset reconnects, macOS switches the output back to it — run `start.command`
again (the checklist shows a red *Utgång* row when that happens).

## Settings

Put overrides in `tools/call/config.local.sh` (git-ignored):

```bash
GAIN=18                          # monitoring boost in dB, default 12
HEADSET_UID="…:output"           # fixed headset instead of "the output at start"
INPUT_VOLUME=0.8                 # input volume start.command raises mics below 50 % to
CALL_DEVICE_UID="BlackHole2ch_UID"
```

Device UIDs come from `bin/audiodev list`.

## Notes

- **Volume keys** control BlackHole while it is the output, not the headset —
  hence the monitoring gain. Adjust `GAIN` instead.
- **The other side does not hear you at all**, but the recording has your voice:
  the call uses BlackHole as its microphone. The Phone app may pick it on its own
  once BlackHole is the output. Choose your headset under the Phone app's
  *Video › Mikrofon*; MeetingScribe's checklist shows this as a red row during the call.
- **The other side hears you faintly**: check the mic's input volume
  (`bin/audiodev input-volume <UID>`, or *System Settings › Sound › Input*).
  Zoom and Teams auto-adjust it and can leave it near 25 %.
- **Monitoring sounds quiet** when the call uses the headset's own microphone:
  macOS ducks other audio on that headset during the call. Using another
  microphone for the call (e.g. the iPhone's, in the Phone app's
  *Video › Mikrofon* menu) avoids the ducking. The recording is not affected —
  call mode reads BlackHole directly and level-matches both sides.
- **`diagnose.command`** lists which processes use which devices; run it during
  a call. `com.apple.avconferenced` is the call — its output should be BlackHole.
- Logs and state live in `~/Library/Application Support/MeetingScribe/call-tools/`.

## Files

| File | Purpose |
|---|---|
| `start.command` / `stop.command` | route a call in / restore afterwards |
| `diagnose.command` | who plays/records on which device |
| `src/call-monitor.swift` | plays the loopback device on the headset, with gain and soft limiter |
| `src/audiodev.swift` | get/set default devices, find a headset's mic, list devices and audio processes |
| `build.sh` | compiles both into `bin/` (run automatically by the scripts) |
