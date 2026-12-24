#!/bin/bash
# Run only on a fresh GitHub-hosted Mac, after the unsigned archive is complete.
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_PRIVATE_KEY:?}"
: "${IOS_DISTRIBUTION_P12_BASE64:?}" "${IOS_DISTRIBUTION_PASSWORD:?}"
: "${IOS_APP_PROFILE_BASE64:?}" "${IOS_ACTIVITY_PROFILE_BASE64:?}"
stage="$(mktemp -d "$RUNNER_TEMP/cheerio.XXXXXXXX")"
keychain="$stage/signing.keychain-db"
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
options="$stage/TestFlightExport.plist"
installed=()
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    for file in "${installed[@]-}"; do
        if [[ -n "$file" ]]; then rm -f "$file"; fi
    done
    rm -rf "$stage"
}
trap cleanup EXIT

cp CheerioPhone/TestFlightExport.plist "$options"
test "$(plutil -extract testFlightInternalTestingOnly raw "$options")" = true
team="$(plutil -extract teamID raw "$options")"
mkdir -p "$profiles"
install_profile() {
    local bundle="$1" uuid file
    printf '%s' "$2" | base64 --decode > "$stage/profile.mobileprovision"
    security cms -D -i "$stage/profile.mobileprovision" > "$stage/profile.plist"
    test "$(plutil -extract Entitlements.application-identifier raw "$stage/profile.plist")" = "$team.$bundle"
    test "$(plutil -extract Entitlements.get-task-allow raw "$stage/profile.plist")" = false
    test "$(plutil -extract Entitlements.beta-reports-active raw "$stage/profile.plist")" = true
    uuid="$(plutil -extract UUID raw "$stage/profile.plist")"
    [[ "$uuid" =~ ^[A-Fa-f0-9-]{36}$ ]]
    file="$profiles/$uuid.mobileprovision"
    test ! -e "$file"
    installed+=("$file")
    mv "$stage/profile.mobileprovision" "$file"
    /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$bundle string $uuid" "$options"
    echo "Checked TestFlight profile for $bundle"
}
install_profile co.obvios.cheerio.ios "$IOS_APP_PROFILE_BASE64"
install_profile co.obvios.cheerio.ios.activity "$IOS_ACTIVITY_PROFILE_BASE64"
unset IOS_APP_PROFILE_BASE64 IOS_ACTIVITY_PROFILE_BASE64

password="$(openssl rand -base64 32)"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
printf '%s' "$IOS_DISTRIBUTION_P12_BASE64" | base64 --decode > "$stage/distribution.p12"
security import "$stage/distribution.p12" -k "$keychain" -P "$IOS_DISTRIBUTION_PASSWORD" -T /usr/bin/codesign
unset IOS_DISTRIBUTION_P12_BASE64 IOS_DISTRIBUTION_PASSWORD
rm -f "$stage/distribution.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" > /dev/null
security list-keychains -d user -s "$keychain" login.keychain
security find-identity -v -p codesigning "$keychain" | grep -q "Apple Distribution: .*($team)"

key="$stage/AuthKey_$ASC_KEY_ID.p8"
printf '%s\n' "$ASC_PRIVATE_KEY" > "$key"
unset ASC_PRIVATE_KEY
xcodebuild -exportArchive -archivePath "$RUNNER_TEMP/Cheerio.xcarchive" \
    -exportOptionsPlist "$options" -exportPath "$RUNNER_TEMP/TestFlight" \
    -authenticationKeyPath "$key" -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
