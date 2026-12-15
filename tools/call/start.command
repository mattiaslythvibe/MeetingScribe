#!/bin/zsh
# Routes calls into BlackHole for MeetingScribe's call mode, and plays BlackHole on
# your headset so you hear the other side. Run it BEFORE you place or answer a call:
# a call keeps the output that was current when it started.
source "${0:A:h}/common.sh"

current=$("$AD" get-output)
if [ -n "$HEADSET_UID" ]; then
  headset="$HEADSET_UID"
elif [ "$current" != "$CALL_DEVICE_UID" ]; then
  headset="$current"
else
  headset=$(cat "$STATE_DIR/headset" 2>/dev/null)
fi
if [ -z "$headset" ] || ! "$AD" name "$headset" >/dev/null; then
  echo "❌ Pick your headphones as the Mac's sound output first, then run this again."
  exit 1
fi
echo "$headset" > "$STATE_DIR/headset"

pkill -x call-monitor 2>/dev/null
# Apps that auto-adjust the mic (Zoom, Teams) can leave it very low, and the other
# side of the call hears you faintly. The call may use any mic (the Phone app has
# its own Video › Mikrofon choice), so raise every real microphone.
"$AD" raise-mics 0.5 "$INPUT_VOLUME"
if mic=$("$AD" input-for "$headset"); then
  "$AD" set-input "$mic"
else
  echo "⚠️ $("$AD" name "$headset") has no microphone – input left as it is."
fi
"$AD" set-output "$CALL_DEVICE_UID" || exit 1
nohup "$D/bin/call-monitor" "$headset" --gain "$GAIN" --input "$CALL_DEVICE_UID" > "$LOG" 2>&1 &
sleep 1
if pgrep -x call-monitor >/dev/null; then
  echo "✅ Ready: calls go to $("$AD" name "$CALL_DEVICE_UID"), you hear them on $("$AD" name "$headset")."
  echo "   In MeetingScribe: tick Samtalsläge, wait for the green checklist, then record."
else
  echo "❌ Monitoring did not start – see $LOG"
fi
