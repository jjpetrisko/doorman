#!/bin/sh
# Builds Doorman.app and signs it with SIGN_IDENTITY, if set; a release signs it again with sign.sh.
# A release also sets VERSION, BUILD, FEED_URL and UPDATE_PUBLIC_KEY, which turn updates on.
set -eu
cd "$(dirname "$0")"
swift build -c release --product Doorman
app=.build/Doorman.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/Doorman" "$app/Contents/MacOS/Doorman"
strip -S "$app/Contents/MacOS/Doorman"
cp Resources/Info.plist "$app/Contents/Info.plist"
plist() { /usr/libexec/PlistBuddy -c "$1" "$app/Contents/Info.plist"; }
if [ -n "${VERSION:-}" ]; then
    plist "Set :CFBundleShortVersionString $VERSION"
    plist "Set :CFBundleVersion $BUILD"
fi
if [ -n "${FEED_URL:-}" ]; then
    plist "Add :SUFeedURL string $FEED_URL"
    plist "Add :SUPublicEDKey string $UPDATE_PUBLIC_KEY"
fi
mkdir -p "$app/Contents/Frameworks"
cp -R "$(swift build -c release --show-bin-path)/Sparkle.framework" "$app/Contents/Frameworks/"
install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Doorman"
# The Worker the app deploys to the owner's Cloudflare account, built from this same checkout.
mkdir -p "$app/Contents/Resources"
worker_out=$(mktemp -d)
trap 'rm -rf "$worker_out"' EXIT
(
    cd ../worker
    npx wrangler deploy --dry-run --minify --outdir "$worker_out" --metafile "$worker_out/meta.json" >/dev/null
    node ../mac/scripts/worker-notices.mjs "$worker_out/meta.json" > "$worker_out/notices.txt"
)
cp "$worker_out/index.js" "$app/Contents/Resources/worker.js"
cp ../worker/wrangler.jsonc "$app/Contents/Resources/worker.json"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp ../LICENSE "$app/Contents/Resources/LICENSE.txt"
cp .build/artifacts/sparkle/Sparkle/LICENSE "$app/Contents/Resources/Sparkle-LICENSE.txt"
cp "$worker_out/notices.txt" "$app/Contents/Resources/Worker-NOTICES.txt"
if [ -n "${SOURCE_URL:-}" ]; then
    printf 'Doorman · GPL-3.0-only\nSource code for this version: %s\n' "$SOURCE_URL" > "$app/Contents/Resources/SOURCE.txt"
fi
# An ad hoc bundle is suitable for UI checks and subsequent release signing only.
./sign.sh "$app" "${SIGN_IDENTITY:--}"
echo "$app"
