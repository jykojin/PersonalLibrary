#!/bin/sh
# Run in PersonalLibrary/ after generating the Xcode project.
set -eu
destinations=$(xcodebuild -project PersonalLibrary.xcodeproj -scheme PersonalLibrary \
    -onlyUsePackageVersionsFromResolvedFile -showdestinations)
simulator_id=$(printf '%s\n' "$destinations" | sed -nE \
    '/Ineligible destinations/,$d; /platform:iOS Simulator,.*name:iPhone/s/.* id:([-a-fA-F0-9]+),.*/\1/p' | head -n 1)
if [ -z "$simulator_id" ]; then
    echo 'No compatible iPhone simulator is available. Install an iOS runtime in Xcode.' >&2
    exit 1
fi
printf '%s\n' "$simulator_id"
