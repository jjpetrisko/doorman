#!/bin/sh
# Signs Doorman.app ($1) with the certificate named $2, or ad hoc with "-".
set -eu
app=$1
identity=$2
# Notarization needs the hardened runtime and a secure timestamp. Ad hoc builds go without the
# runtime, whose library check treats each ad hoc signature as a different developer and so
# refuses to load Sparkle.
if [ "$identity" = - ]; then
    sign() { codesign --force --timestamp=none --sign - "$@"; }
else
    sign() { codesign --force --options runtime --timestamp --sign "$identity" "$@"; }
fi
# Sparkle's helpers are signed inside out, as its documentation requires outside the App Store.
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$sparkle/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
sign "$sparkle/Autoupdate"
sign "$sparkle/Updater.app"
sign "$app/Contents/Frameworks/Sparkle.framework"
entitlements="$(dirname "$0")/Resources/Doorman.entitlements"
if [ "$identity" != - ]; then
    : "${DOORMAN_PROFILE:?Choose a macOS provisioning profile for Doorman}"
    temp=$(mktemp -d)
    trap 'rm -rf "$temp"' EXIT
    cp "$DOORMAN_PROFILE" "$app/Contents/embedded.provisionprofile"
    security cms -D -i "$app/Contents/embedded.provisionprofile" -o "$temp/profile.plist"
    team=$(plutil -extract TeamIdentifier.0 raw "$temp/profile.plist")
    bundle=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
    appid=$( /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$temp/profile.plist" )
    if [ "$appid" != "$team.$bundle" ]; then
        echo "The provisioning profile must be for $bundle on team $team." >&2
        exit 1
    fi
    cp "$entitlements" "$temp/app.plist"
    entitlements="$temp/app.plist"
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $appid" "$entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$entitlements"
fi
sign --entitlements "$entitlements" "$app"
codesign --verify --strict "$app"
