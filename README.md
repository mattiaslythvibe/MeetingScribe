<p align="center">
  <img src="Resources/logo.png" alt="MeetingScribe" width="380">
</p>

# MeetingScribe

A native macOS app that records meetings and transcribes them with ElevenLabs
Scribe v2, with speaker naming and manual correction of misattributed lines,
and summarizes them with Kimi K3 on Amazon Bedrock.

A prototype — it works, but it is not hardened for daily use. See *Known
limitations*. The user interface is in Swedish.

## Building and running

```bash
./build.sh && open build/MeetingScribe.app
```

Requires macOS 15+ and Xcode. The build takes a few seconds. There is no
prebuilt release: the app is ad-hoc signed, so it has to be built locally.

## First run

1. Open **MeetingScribe → Settings** (⌘,) and paste your ElevenLabs API key.
   It is stored in the login keychain, never on disk and never in this repo.
   Keys are created at <https://elevenlabs.io> under your account settings.
2. Press **Spela in möte** (record meeting). macOS will ask for microphone and
   screen-recording permission — both are needed, the latter to capture system
   audio.
3. Grant them, restart the app, and record.
4. Stop with **Stoppa och transkribera**, or throw the recording away with
   **Avbryt och radera** (cancel and delete). After a confirmation the capture
   stops, the meeting folder is deleted and nothing is sent for transcription.

## Permissions and rebuilds

macOS ties a permission grant to the app's **code identity**, not to its path
or name. `build.sh` therefore signs with an explicit *designated requirement*
based on the bundle id, so that every build of the app counts as the same
identity — grants survive rebuilds.

Without that requirement, TCC falls back on the binary's hash as the identity,
and each `./build.sh` produces what TCC sees as an entirely new app. The result
is confusing: the toggle in System Settings → Privacy & Security stays **on**,
yet the app is denied anyway, silently ("Failed to match existing code
requirement" in the tccd log). Toggling it off and on does not help, because it
applies to the old identity.

If permissions still end up in a broken state (e.g. grants made before a
signing change), reset them so you get a normal dialog instead of a silent
denial:

```bash
tccutil reset All se.gradientvibe.meetingscribe
```

`RESET_TCC=1 ./build.sh` does the same as part of the build. Note that system
audio has its own TCC service (`AudioCapture`, "System Audio Recording") in
addition to `Microphone` and `ScreenCapture` — `All` covers all three.

A certificate-based identity (Apple Development, or self-signed in Keychain
Access) works too; in that case replace `--sign -` with `--sign "<certificate
name>"` in `build.sh`.

## How it works

**Recording.** Both the microphone and system audio are captured through a
single `SCStream` from ScreenCaptureKit. This is deliberate: two independent
audio engines each have their own clock and can drift apart by several seconds
over an hour-long meeting, which ruins speaker separation. With a shared stream
the tracks cannot drift. They are written to separate files and mixed afterwards
into mono 48 kHz AAC, aligned against each other using the timestamp of the
first buffer.

System audio is needed because participants in a video call are only audible
through the speakers — without it, only you are captured.

**Transcription.** The audio is uploaded to ElevenLabs `scribe_v2` with
`diarize=true` and word-level timestamps. Words are grouped into lines that
break on speaker change, on a pause longer than 1.5 s, and at sentence
boundaries once a line has run past 20 s — otherwise a monologue becomes a
single unreadable block.

**Speaker naming.** The right-hand panel lists the speakers with their talk time
and line count. Type a name and it propagates through the whole transcript and
into the exports. Names are tied to the ElevenLabs speaker id, so re-transcribing
the same meeting keeps them.

Right-clicking a line moves it to a different speaker. This is not cosmetic:
diarization regularly gets short interjections wrong ("Okay.", "Right"),
assigning them to whoever is speaking around them. The plus button creates an
extra speaker to move lines to, for someone the model did not find.

## Summaries (Sammanfattning)

Each transcribed meeting can be summarized into Markdown with four sections —
overview, decisions, action items (owner, task, deadline) and open
questions/risks — in the transcript's language. Switch the meeting view to
**Sammanfattning**; **Kopiera sammanfattning** (⇧⌘C) puts the summary, with
title and date, on the clipboard as Markdown. It can also be exported as `.md`.

**Setup.** In Settings → *Sammanfattning*, paste a Bedrock API key (bearer
token, region `us-east-1`) and press *Testa anslutning*. The key goes in the
keychain next to the ElevenLabs key. With *Sammanfatta automatiskt* on (the
default), every finished transcription is summarized straight away.

**Context.** Settings → *Kontext för sammanfattningar* holds a background
document sent with every summary: companies, people and roles, glossary, and
likely speech-recognition misspellings ("Crew rig", "Bolagskällen", "Kulifi").
It is saved to `~/Library/Application Support/MeetingScribe/context.md` and
never enters the repo, which is public: the built-in text
(`Models/DefaultContext.swift`) is only a generic template with headings for
companies, people, customers and a glossary, and *Återställ standard* brings
that template back. The prompt tells the model to use it
only to resolve names, never as a source of facts.

**Models and errors** (`Network/BedrockClient.swift`). The app calls the
Bedrock **Converse** REST API directly with the bearer token — no AWS SDK.

- Primary `global.moonshotai.kimi-k3`, fallback `global.amazon.nova-2-lite-v1:0`;
  both, plus region and token limits, live in `SummaryConfig`.
- Kimi K3 rejects `temperature`, so it is only sent to Nova (0.2).
- Kimi K3 returns a `reasoningContent` block before the answer; only `text`
  blocks are used. Reasoning counts against `maxTokens` (6000). An empty answer
  with `stopReason=max_tokens` is retried once at 12000, then falls to Nova.
- Throttling / unavailable / 5xx: up to 4 attempts with exponential backoff,
  then Nova. Any other Kimi error also falls back to Nova.
- `AccessDeniedException` (bad key, or a model the key does not cover) is shown
  at once — no retry, no fallback.
- Transcripts over 100 000 words go straight to Nova (1M-token input).
- 300 s timeout. Model, latency, token usage and stop reason are logged to the
  unified log (subsystem `se.gradientvibe.meetingscribe`, category `summary`);
  the key and the transcript are not.

## Call mode (Samtalsläge)

For phone and FaceTime calls placed from the Mac. Tick **Samtalsläge** under the
record button; the button then reads *Spela in samtal*.

Why it exists: call audio is played by the system daemon `avconferenced`, which
ScreenCaptureKit does not capture. The usual workaround — route the call into a
loopback device and re-play it on the headset — does get captured, but macOS
ducks that re-played audio by roughly 35 dB whenever the call itself uses the
same headset (e.g. AirPods as call microphone). The far end then ends up barely
audible in the recording.

In call mode the far end is instead recorded straight from the **input side of
BlackHole 2ch** (`Audio/DeviceCapture.swift`), where the call arrives undamped.
System audio via ScreenCaptureKit is switched off for that recording; the
microphone is still captured through the `SCStream` as usual.

Requirements — step-by-step setup, including installing BlackHole, is in
[`tools/call/README.md`](tools/call/README.md):

- [BlackHole 2ch](https://existential.audio/blackhole/) installed
  (`brew install blackhole-2ch`), and the Mac's sound output set to BlackHole
  **before** the call starts — so the call goes there.
- Something that plays BlackHole on your headset so you can hear the call —
  the app does this itself (below); a multi-output device does not work, the
  call daemon refuses it.
- The **system input** set to the microphone you want recorded (e.g. AirPods).
- The microphone permission covers reading BlackHole; no new grant is needed.

**Automatic routing.** Ticking Samtalsläge routes the Mac for a call
(`CallReadiness` + `Audio/CallMonitor.swift`): the current output is remembered
as the headset, the input is set to its microphone, mics below 50 % input
volume are raised to 80 %, the output is set to BlackHole, and an in-app
monitor plays BlackHole on the headset with automatic gain (the call arrives
very quietly; the maximum boost is in Settings, default +36 dB) and a soft
limiter. A watchdog runs every second while call mode is on: if the
output flips back to the headset (AirPods reconnecting) it is routed again —
except during a call, where macOS keeps the call on its device and the
checklist shows it red — and a monitor stopped by a device change is
restarted. Unticking call mode, or quitting, stops the monitor and gives the
output back to the headset. If `tools/call/start.command` is already
monitoring, the app does not start a second monitor.

The monitor reads BlackHole and plays the headset through two bare HAL units,
each pinned to its own device — not `AVAudioEngine`. An engine's input node
opens the *default* devices as an aggregate, which means the AirPods mic once
call mode has made it the system input, and its output node falls back to the
default output. Each start on the AirPods then made macOS take them over as
the output. The watchdog routed back to BlackHole, the engines reconfigured and
restarted, and the output flipped about once a second: the checklist kept
switching between green and *Ingen medhörning*. Routing and monitor restarts
are logged to the unified log (category `callmode`):

```bash
/usr/bin/log stream --predicate 'subsystem == "se.gradientvibe.meetingscribe" AND category == "callmode"'
```

**Level matching.** In call mode both tracks are brought to the same speech
loudness before mixing (`AudioMixer`): each track's speech level — the
median of the densest 15 dB band among the 100 ms RMS windows that lie 15 dB
above the track's noise floor — is moved to −20 dBFS, within
+48/−12 dB (a call reaches BlackHole around −50 dBFS, so the far end often
needs +40 dB). The gain is one fixed value per track, measured over the
whole call after it ends; it does not adjust as the call goes. Only windows
above the noise floor count, so a voice that speaks for just a few seconds is
still measured on its speech. Taking the densest band rather than the loudest
end matters: a call track often opens with a few seconds of ringback tone
some 30 dB above the far end's speech, and when the level was anchored on the
loudest windows that tone set the gain, the far end got +12 dB instead of
+45, and the expander below then removed it from the mix. A track with
nothing 15 dB above its own noise floor holds no speech (an idle headset mic)
and is not boosted. A downward expander per track (threshold 15 dB below the target
speech level, ratio 4:1) keeps the boosted line hiss out of the pauses, and a
peak limiter on the mix prevents clipping. Without it
the far end sat 30–45 dB below the headset mic. Ordinary meetings are mixed as
before.

**Diagnostics.** Each call-mode recording writes `diagnostics-start.txt` and
`diagnostics.txt` (routing, device-capture and mic counters, speech levels,
gains) to its meeting folder, and the raw `system.caf`/`mic.caf` tracks of the
latest call are kept (older calls' raw tracks are deleted, ~25 MB a minute).
After a mixer fix the latest call can be mixed again from them; the old mix is
kept as `audio-before-remix.m4a`, then press **Transkribera igen** in the app:

```bash
build/MeetingScribe.app/Contents/MacOS/MeetingScribe --remix ~/Library/Application\ Support/MeetingScribe/Meetings/<uuid>
```

**Readiness checklist.** With call mode ticked, a checklist under the record
button shows, live, whether the Mac is routed for a call (`Audio/CallReadiness.swift`):

| Check | Problem it catches |
|---|---|
| BlackHole installed | nothing to record from |
| Output = BlackHole | the call would bypass the recording — macOS switches output back to AirPods when they reconnect |
| Input = a real microphone | input is BlackHole or an aggregate containing it, so the call is recorded as *your* voice |
| Mic input volume ≥ 50 % | apps that auto-adjust the mic (Zoom, Teams) can leave it near 25 %, and the other side of the call then hears you faintly — fix button raises it to 80 % |
| Play-through running | the app's own monitor (or another process) plays BlackHole on the headset — otherwise you will not hear the far end |
| Call microphone | during a call: which mic the call uses (the Phone app picks its own under *Video › Mikrofon*, private until the call runs) and whether its input volume is too low. Red if the call reads BlackHole as its mic: the far end then hears nothing, while your recording sounds fine (it reads the system input). The Phone app can switch to BlackHole by itself once BlackHole becomes the output |
| Call in progress via BlackHole | the call daemon (`avconferenced`) is actually sending to BlackHole; a call locks to the output that was current when it started |

Output and input problems have a fix button. While recording, only rows that
need attention are shown, together with separate level meters for *Du* (you)
and *Motpart* (far end). The far end reaches BlackHole very quietly (speech
around −55 dBFS is normal; the mixer levels it afterwards), so the *Motpart*
meter spans −75…−15 dB instead of the mic meter's −50…0 dB. The same checklist
from the command line:

```bash
build/MeetingScribe.app/Contents/MacOS/MeetingScribe --callcheck   # exit 1 if not ready
```

The device UID is stored in user defaults as `callDeviceUID`
(default `BlackHole2ch_UID`):

```bash
defaults write se.gradientvibe.meetingscribe callDeviceUID "<other device UID>"
```

Alignment: the call track is kept on the host clock — the same clock as the
`SCStream` timestamps — by padding silence whenever the device delivers less
audio than the time that has passed, e.g. after the engine restarts on a device
change. The two tracks therefore stay aligned even across such restarts.

Test without a call (plays a tone through the default output, so set that to
BlackHole first):

```bash
open -n build/MeetingScribe.app --args --capturetest /tmp/report.txt --call
```

## Files

Meetings are stored in `~/Library/Application Support/MeetingScribe/Meetings/<uuid>/`
as `audio.m4a` and `meeting.json`. The JSON is readable and easy to process
further. Text and SRT export are in the toolbar.

## Self-test

Runs the entire chain except audio capture itself — the mixer, the API client,
segment grouping, storage and the exports:

```bash
ELEVENLABS_API_KEY=sk_... ./build/MeetingScribe.app/Contents/MacOS/MeetingScribe --selftest audiofile.m4a
```

Without an audio file the API step is skipped and the rest still runs.

Section [6] checks the summary client against a fake Bedrock endpoint: the
reasoning block before the text, throttling → retries → Nova, AccessDenied
without fallback, the max_tokens retry, long transcripts, and decoding of
meetings saved before summaries existed. With a Bedrock key — from
`AWS_BEARER_TOKEN_BEDROCK` or the keychain — it also makes one live call to Kimi K3 and one live summary.

## Known limitations

- **The interface has not been visually reviewed.** The logic is verified by the
  self-test, but nobody has looked at the layout in use.
- **No pause** while recording, only start, stop and cancel.
- **No recovery after a crash.** If the app closes mid-recording the raw tracks
  remain as `mic.caf`/`system.caf` in the meeting folder, but they are not mixed
  automatically.
- **The upload shows no progress bar**, only a spinner. An hour-long meeting
  takes a bit over two minutes.
- **The audio leaves your machine.** Everything is sent to ElevenLabs, and
  the transcript plus the context to Amazon Bedrock when summarizing. For
  sensitive material, use a local pipeline (e.g. KB-Whisper) instead.
- **No chunking for extreme lengths.** Transcripts beyond Nova 2 Lite's 1M
  tokens (dozens of hours) are not split and summarized in parts.
- **Call mode needs BlackHole and the routing around it** set up outside the app
  (see *Call mode*). If the device engine restarts in the first second or two,
  the first moments of the far end can be lost; later restarts are padded.
- **Ad-hoc signed**, so not notarized and not distributable to others without
  re-signing.

## Structure

```
Sources/MeetingScribe/
  MeetingScribeApp.swift          launch, dispatch to self-test or UI
  SelfTest.swift                  headless checks
  SummarySelfTest.swift           summary checks against a fake Bedrock endpoint
  Models/Meeting.swift            meeting, segments, speaker names, summary
  Models/DefaultContext.swift     generic template for the summary context
  Audio/CaptureSession.swift      ScreenCaptureKit, mic + system audio
  Audio/DeviceCapture.swift       call mode: record a loopback input device
  Audio/CallReadiness.swift       call mode: routing, watchdog, checklist, Core Audio helpers
  Audio/CallMonitor.swift         call mode: plays BlackHole on the headset
  Audio/AudioMixer.swift          offline mixdown to mono AAC
  Network/ElevenLabsClient.swift  upload and segment grouping
  Network/BedrockClient.swift     summaries: Converse API, Kimi K3 + Nova fallback
  Network/KeychainStore.swift     API keys in the keychain
  Store/MeetingStore.swift        library, recording, transcription, summary, export
  Views/                          the interface
tools/call/                       BlackHole routing + headset monitoring for call mode
```

## License

MIT — see [LICENSE](LICENSE).
