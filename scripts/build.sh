#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
configuration=Release
clean_app=0
build_arguments=()
while (( $# )); do
    case "$1" in
        --unsigned) build_arguments+=(CODE_SIGNING_ALLOWED=NO); shift ;;
        --debug) configuration=Debug; shift ;;
        --clean) clean_app=1; shift ;;
        *) print -r -- "build.sh: unsupported argument: $1" >&2; exit 2 ;;
    esac
done
derived_data="${VEYRA_DERIVED_DATA_PATH:-$PWD/build}"
cleanup_action=unregister
(( clean_app )) && cleanup_action=remove
# Xcode registers build products as launchable apps. Retire (and optionally remove) on exit.
trap '/usr/bin/python3 -I -B "$PWD/scripts/cleanup_app_copies.py" "$cleanup_action" "$derived_data/Build/Products/$configuration/Veyra.app" || exit 1' EXIT
xcodebuild -project Veyra.xcodeproj -scheme Veyra -configuration "$configuration" -derivedDataPath "$derived_data" "${build_arguments[@]}" build
print -r -- "App: $derived_data/Build/Products/$configuration/Veyra.app"
