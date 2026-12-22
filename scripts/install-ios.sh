#!/bin/bash
# Build the iPhone prototype (#29) and install it on a connected iPhone.
#
#   DEVELOPMENT_TEAM=XXXXXXXXXX scripts/install-ios.sh <device udid>
#
# The team id is in Xcode > Settings > Accounts; `xcrun devicectl list devices`
# prints the udid. A free Personal Team works, but its profile expires after 7
# days: run this again then. If Apple says the bundle id is not available, set
# MURMUR_IOS_BUNDLE_ID to one of your own.
set -euo pipefail
cd "$(dirname "$0")/.."

device="${1:?usage: DEVELOPMENT_TEAM=XXXXXXXXXX scripts/install-ios.sh <device udid>}"
: "${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to your Apple team id}"

settings=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
if [[ -n "${MURMUR_IOS_BUNDLE_ID:-}" ]]; then
    settings+=("MURMUR_IOS_BUNDLE_ID=$MURMUR_IOS_BUNDLE_ID")
fi

xcodegen generate
# Release: a debugger-ready build changes the keyboard's memory numbers.
xcodebuild -project Murmur.xcodeproj -scheme MurmurPhone -configuration Release \
    -destination "id=$device" -derivedDataPath build/iOS \
    -allowProvisioningUpdates build "${settings[@]}"
xcrun devicectl device install app --device "$device" \
    build/iOS/Build/Products/Release-iphoneos/MurmurPhone.app
