#!/bin/zsh
# Shows which processes do audio I/O on which devices – run it during a call.
source "${0:A:h}/common.sh"
echo "Output: $("$AD" name "$("$AD" get-output)")   Input: $("$AD" name "$("$AD" get-input)")"
"$AD" procs
pgrep -x call-monitor >/dev/null && echo "call-monitor running" || echo "call-monitor NOT running"
