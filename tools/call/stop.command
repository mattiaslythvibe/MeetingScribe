#!/bin/zsh
# Stops monitoring and gives the Mac's output back to the headset.
source "${0:A:h}/common.sh"
pkill -x call-monitor 2>/dev/null
headset=$(cat "$STATE_DIR/headset" 2>/dev/null)
if [ -n "$headset" ] && "$AD" set-output "$headset"; then
  echo "✅ Monitoring stopped, output back to $("$AD" name "$headset")."
else
  echo "✅ Monitoring stopped. Pick your sound output in Control Center."
fi
