#!/bin/zsh
# Tests starten; die Zusatzpfade braucht es nur ohne installiertes Xcode.
cd "${0:A:h}"
D=/Library/Developer/CommandLineTools/Library/Developer
L=()
[[ "$(xcode-select -p)" == */CommandLineTools ]] && L=(-Xswiftc -F$D/Frameworks -Xlinker -F$D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib)
exec swift test "${L[@]}" "$@"
