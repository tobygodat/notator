#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 BUILD_NUMBER [--external]" >&2
    exit 2
}

if [[ $# -lt 1 || $# -gt 2 || ! $1 =~ ^[1-9][0-9]{0,3}(\.[0-9]{1,2}){0,2}$ ]]; then
    usage
fi
internal_only="${TESTFLIGHT_INTERNAL_ONLY:-0}"
if [[ $# -eq 2 ]]; then
    if [[ "$2" == "--external" ]]; then
        internal_only=0
    else
        usage
    fi
fi
if [[ $(uname -s) != Darwin ]] || ! command -v xcodegen >/dev/null; then
    echo "TestFlight packaging requires macOS with Xcode and XcodeGen." >&2
    exit 1
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
team_id="${DEVELOPMENT_TEAM:-Q6NAWA42Y2}"
profile="${PROVISIONING_PROFILE_SPECIFIER:-Notator App Store}"
output_root="$root/ios/build/testflight"
mkdir -p "$output_root"
output="$(mktemp -d "$output_root/$1.XXXXXX")"
project="$output/project"
mkdir "$project"

"$root/scripts/build-rust-ios.sh" --release
cp -R "$root/ios/Sources" "$root/ios/Assets.xcassets" "$project/"
cp "$root/ios/Info.plist" "$root/ios/PrivacyInfo.xcprivacy" "$root/ios/NotatorApp.entitlements" "$root/ios/project.yml" "$project/"
mkdir "$project/Vendor"
cp "$root/ios/Vendor/libnotator_core.a" "$project/Vendor/"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $1" "$project/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :UIDeviceFamily" "$project/Info.plist"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$project/Info.plist")"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project/Info.plist")"

(
    cd "$project"
    xcodegen generate --quiet
)
archive="$output/Notator.xcarchive"
xcodebuild -project "$project/Notator.xcodeproj" -scheme NotatorApp -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$archive" -derivedDataPath "$output/DerivedData" \
    "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" "DEVELOPMENT_TEAM=$team_id" CODE_SIGN_STYLE=Manual \
    'CODE_SIGN_IDENTITY=Apple Distribution' "PROVISIONING_PROFILE_SPECIFIER=$profile" archive

options="$output/ExportOptions.plist"
plutil -create xml1 "$options"
plutil -insert method -string app-store-connect "$options"
plutil -insert teamID -string "$team_id" "$options"
plutil -insert signingStyle -string manual "$options"
plutil -insert signingCertificate -string 'Apple Distribution' "$options"
plutil -insert manageAppVersionAndBuildNumber -bool NO "$options"
if [[ "$internal_only" == "1" ]]; then
    plutil -insert testFlightInternalTestingOnly -bool YES "$options"
else
    plutil -insert testFlightInternalTestingOnly -bool NO "$options"
fi
/usr/libexec/PlistBuddy -c 'Add :provisioningProfiles dict' "$options"
/usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$bundle_id string $profile" "$options"

xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" \
    -exportPath "$output/export"
printf 'TestFlight IPA: %s\n' "$output/export/Notator.ipa"
printf 'After upload and processing, distribute to every group with node scripts/testflight.mjs ship %s %s "What to test"\n' "$version" "$1"
