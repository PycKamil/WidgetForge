#!/bin/zsh
# Builds a universal (Apple silicon + Intel) WidgetForge.app, signs it with Developer ID,
# notarizes and staples it, and zips it as build/WidgetForge-<version>.zip.
#
# Used by .github/workflows/release.yml, and runs locally too. Needs:
#   - a "Developer ID Application" certificate in the keychain
#   - Config/Local.xcconfig with DEVELOPMENT_TEAM and BUNDLE_ID_PREFIX
#   - an App Store Connect API key (Admin role), for provisioning profiles and notarization
#     (profiles are fetched or created by scripts/asc_profiles.py):
#       ASC_KEY_PATH  path to AuthKey_XXXX.p8
#       ASC_KEY_ID    its key ID
#       ASC_ISSUER_ID the issuer ID shown above the keys list
#
# Optional: RELEASE_TAG=v1.2.3 fails the build unless it matches MARKETING_VERSION.
set -euo pipefail

cd "$(dirname "$0")/.."
: "${ASC_KEY_PATH:?set ASC_KEY_PATH}" "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"

version=$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml)
[[ -n "$version" ]] || { echo "MARKETING_VERSION not found in project.yml" >&2; exit 1; }
build_number=${CURRENT_PROJECT_VERSION:-$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\(.*\)"/\1/p' project.yml)}
[[ "$build_number" == <-> && "$build_number" -gt 0 ]] || { echo "CURRENT_PROJECT_VERSION must be a positive integer" >&2; exit 1; }
if [[ -n "${RELEASE_TAG:-}" && "$RELEASE_TAG" != "v$version" ]]; then
  echo "Tag $RELEASE_TAG doesn't match MARKETING_VERSION $version in project.yml" >&2
  exit 1
fi
team=$(sed -n 's/^ *DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' Config/Local.xcconfig 2>/dev/null | tail -1)
[[ -n "$team" ]] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig" >&2; exit 1; }
prefix=$(sed -n 's/^ *BUNDLE_ID_PREFIX *= *\([A-Za-z0-9.-]*\).*/\1/p' Config/Local.xcconfig 2>/dev/null | tail -1)
[[ -n "$prefix" ]] || { echo "Set BUNDLE_ID_PREFIX in Config/Local.xcconfig" >&2; exit 1; }

build=build
archive=$build/WidgetForge.xcarchive
export_dir=$build/export
app=$export_dir/WidgetForge.app
zip=$build/WidgetForge-$version.zip

rm -rf "$build"
mkdir -p "$build"
echo "==> WidgetForge $version (team $team)"

xcodegen generate --quiet

# Developer ID profiles for the app and the widget (their keychain-sharing entitlement needs
# one), fetched or created through the App Store Connect API for this exact certificate.
echo "==> Provisioning profiles"
serial=$(security find-certificate -a -c "Developer ID Application" -p | openssl x509 -noout -serial | cut -d= -f2)
[[ -n "$serial" ]] || { echo "No Developer ID Application certificate in the keychain" >&2; exit 1; }
profiles=$(python3 scripts/asc_profiles.py "$ASC_KEY_PATH" "$ASC_KEY_ID" "$ASC_ISSUER_ID" "$serial" "$prefix.app" "$prefix.app.widget")
app_profile=$(print -r -- "$profiles" | awk -F'\t' -v id="$prefix.app" '$1 == id { print $2 }')
widget_profile=$(print -r -- "$profiles" | awk -F'\t' -v id="$prefix.app.widget" '$1 == id { print $2 }')
echo "    $app_profile"
echo "    $widget_profile"

# A generic macOS destination builds every standard architecture: arm64 and x86_64.
# Signed manually with Developer ID from the start, so CI never needs a development certificate.
echo "==> Archiving"
xcodebuild archive \
  -project WidgetForge.xcodeproj -scheme WidgetForge -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" \
  CURRENT_PROJECT_VERSION="$build_number" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  WF_APP_PROFILE="$app_profile" WF_WIDGET_PROFILE="$widget_profile" \
  -quiet

cat > "$build/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>$team</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>$prefix.app</key><string>$app_profile</string>
    <key>$prefix.app.widget</key><string>$widget_profile</string>
  </dict>
</dict>
</plist>
EOF

echo "==> Exporting"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" \
  -exportOptionsPlist "$build/ExportOptions.plist" -quiet

echo "==> Checking architectures and signature"
for binary in "$app/Contents/MacOS/WidgetForge" \
              "$app/Contents/PlugIns/WidgetForgeWidget.appex/Contents/MacOS/WidgetForgeWidget" \
              "$app/Contents/Helpers/widgetforge-mcp"; do
  archs=$(lipo -archs "$binary")
  echo "    ${binary:t}: $archs"
  [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || { echo "${binary:t} isn't universal" >&2; exit 1; }
done
codesign --verify --deep --strict "$app"
signature=$(codesign -dvv "$app" 2>&1)  # Not piped to grep -q: its early exit fails pipefail.
[[ "$signature" == *"Authority=Developer ID Application"* ]] || { echo "Not signed with Developer ID" >&2; exit 1; }

echo "==> Notarizing (usually a few minutes)"
ditto -c -k --keepParent "$app" "$build/notarize.zip"
xcrun notarytool submit "$build/notarize.zip" \
  --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" \
  --wait --timeout 30m --output-format json > "$build/notary.json" || true
notary_status=$(plutil -extract status raw -o - "$build/notary.json" 2>/dev/null || echo unknown)
if [[ "$notary_status" != "Accepted" ]]; then
  echo "Notarization: $notary_status" >&2
  cat "$build/notary.json" >&2
  id=$(plutil -extract id raw -o - "$build/notary.json" 2>/dev/null || true)
  [[ -n "$id" ]] && xcrun notarytool log "$id" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" >&2
  exit 1
fi

xcrun stapler staple "$app"
spctl --assess --type execute -vv "$app"

# The zip people download holds the stapled app, so Gatekeeper accepts it offline too.
ditto -c -k --keepParent "$app" "$zip"
rm "$build/notarize.zip"
echo "==> $zip"
