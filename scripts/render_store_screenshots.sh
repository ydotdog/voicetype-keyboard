#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
phone="${STORE_PHONE_SIMULATOR:-iPhone 17 Pro Max}"
tablet="${STORE_TABLET_SIMULATOR:-iPad Pro 13-inch (M5)}"
derived=build/dd-store
output="$PWD/docs/app-store-screenshots"

xcodebuild build-for-testing -project VoiceType.xcodeproj -scheme VoiceType \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" -quiet

keyboards="$PWD/build/store-keyboards"
rm -rf "$keyboards"
TEST_RUNNER_STORE_ASSETS="$keyboards" \
  xcodebuild test-without-building -project VoiceType.xcodeproj -scheme VoiceType \
  -destination "platform=iOS Simulator,name=$phone" -derivedDataPath "$derived" -quiet \
  '-only-testing:VoiceTypeKeyboardTests/KeyboardLifecycleTests/keyboardLayoutKeepsTextControlsUsableAtCompactAndWideWidths()'
if [[ ! -f "$keyboards/keyboard-recording-dark-390.png" ]]; then
  echo "The keyboard layout test wrote no images on $phone." >&2
  exit 1
fi

mkdir -p "$output"
for device in "$phone" "$tablet"; do
  TEST_RUNNER_STORE_ASSETS="$keyboards" TEST_RUNNER_STORE_OUTPUT="$output" \
  TEST_RUNNER_STORE_PRODUCTS="$PWD/StoreKit/Products.storekit" \
    xcodebuild test-without-building -project VoiceType.xcodeproj -scheme VoiceType \
    -destination "platform=iOS Simulator,name=$device" -derivedDataPath "$derived" -quiet \
    -only-testing:VoiceTypeTests/StoreScreenshotTests
done
ls -1 "$output"
