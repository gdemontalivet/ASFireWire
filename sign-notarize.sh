#!/usr/bin/env bash
# Build the Developer ID release and submit its signed app to Apple's notary service.
set -euo pipefail
cd "$(dirname "$0")"

: "${ASFW_APP_PROFILE:?Set ASFW_APP_PROFILE to the installed host Developer ID profile name or UUID}"
: "${ASFW_DRIVER_PROFILE:?Set ASFW_DRIVER_PROFILE to the installed driver Developer ID profile name or UUID}"
notary_profile=${ASFW_NOTARY_PROFILE:-ASFW-Notary}
team=5683LA3D9H
if ! security find-identity -v -p codesigning | grep -F 'Developer ID Application:' | grep -Fq "($team)"; then
    echo "Install the Developer ID Application certificate and private key for team $team." >&2
    exit 1
fi

mkdir -p build/distribution
output=$(mktemp -d "$PWD/build/distribution/release.XXXXXX")
echo "Release files: $output"
xcodebuild -project ASFW.xcodeproj -scheme ASFW -configuration Release \
    -destination 'generic/platform=macOS' -onlyUsePackageVersionsFromResolvedFile \
    -archivePath "$output/ASFW.xcarchive" \
    "ASFW_APP_PROFILE=$ASFW_APP_PROFILE" "ASFW_DRIVER_PROFILE=$ASFW_DRIVER_PROFILE" \
    ASFW_ENABLE_SCSI=NO archive

app="$output/ASFW.app"
ditto "$output/ASFW.xcarchive/Products/Applications/ASFW.app" "$app"
app_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
driver_id="$app_id.ASFWDriver"
driver="$app/Contents/Library/SystemExtensions/$driver_id.dext"

# DriverKit produces a flat bundle. Xcode embeds each target's selected profile
# and signs nested code before sealing the host.
for profile in "$app/Contents/embedded.provisionprofile" "$driver/embedded.provisionprofile"; do
    if [[ ! -s "$profile" ]]; then
        echo "Missing embedded Developer ID profile: $profile" >&2
        exit 1
    fi
done
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
codesign --verify --strict --all-architectures -R="$requirement and identifier \"$driver_id\"" "$driver"
codesign --verify --deep --strict --all-architectures "$app"
codesign --verify --strict -R="$requirement and identifier \"$app_id\"" "$app"

ditto -c -k --keepParent "$app" "$output/submission.zip"
result="$output/notarization.plist"
if ! xcrun notarytool submit "$output/submission.zip" --keychain-profile "$notary_profile" \
        --wait --output-format plist > "$result" ||
        [[ "$(plutil -extract status raw -o - "$result")" != Accepted ]]; then
    echo "Notarization did not complete successfully. See $result." >&2
    if submission_id=$(plutil -extract id raw -o - "$result"); then
        xcrun notarytool log "$submission_id" --keychain-profile "$notary_profile" "$output/notary-log.json"
    fi
    exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
ditto -c -k --keepParent "$app" "$output/ASFW-notarized.zip"
echo "Ready for installation from /Applications: $output/ASFW-notarized.zip"
