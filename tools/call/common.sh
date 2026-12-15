# Shared settings for the call scripts. Override any of these in config.local.sh
# (git-ignored), e.g. HEADSET_UID=... or GAIN=18.
D="${0:A:h}"
CALL_DEVICE_UID="BlackHole2ch_UID"   # loopback device the call is routed into
GAIN=12                              # monitoring boost in dB (soft-limited)
INPUT_VOLUME=0.8                     # mic input volume (0-1) start.command raises mics below 0.5 to;
                                     # the other side of the call hears this level
HEADSET_UID=""                       # empty = the output that was active at start
STATE_DIR="$HOME/Library/Application Support/MeetingScribe/call-tools"
LOG="$STATE_DIR/call-monitor.log"
[ -f "$D/config.local.sh" ] && source "$D/config.local.sh"
mkdir -p "$STATE_DIR"
"$D/build.sh" || exit 1
AD="$D/bin/audiodev"
