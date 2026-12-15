#!/bin/zsh
# Compiles the call tools into ./bin (only when a source is newer).
cd "${0:A:h}"
mkdir -p bin
for f in call-monitor audiodev; do
  if [ ! -x "bin/$f" ] || [ "src/$f.swift" -nt "bin/$f" ]; then
    swiftc -O "src/$f.swift" -o "bin/$f" || exit 1
  fi
done
