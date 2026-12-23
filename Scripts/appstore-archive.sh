#!/usr/bin/env bash
# Archive and export for App Store Connect. Nothing is uploaded unless UPLOAD=1.
#   UPLOAD=1   upload to App Store Connect as a TestFlight Internal Only build: only the
#              team's own testers can install it, and it needs no beta review (it can never
#              be submitted to the App Store; build again without the flag for that).
#   SUBMITTABLE=1 with UPLOAD=1   upload a regular build instead: the same internal testers get
#              it through TestFlight, and it can later be submitted for App Store review.
#   DERIVED_DATA=<dir>   build there; give each platform its own to archive both at the same time.
set -euo pipefail
cd "$(dirname "$0")/.."
# Xcode's IPA export runs /usr/bin/rsync, which starts its peer as plain `rsync` from PATH.
# Homebrew's rsync rejects Apple's options there and the export ends with "Copy failed".
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
fail() { echo "✗ $*" >&2; exit 1; }
[[ $# == 1 ]] || fail "Usage: $0 macos|ios"
platform="$1"
case "$platform" in
  macos) project=VaultPass/VaultPass.xcodeproj; scheme=VaultPass; destination='generic/platform=macOS' ;;
  ios) project=VaultPass/VaultPass.xcodeproj; scheme=VaultPass-iOS; destination='generic/platform=iOS' ;;
  *) fail "Expected macos or ios" ;;
esac
. Scripts/team-id.sh
xcode_auth=()
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  xcode_auth=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "${ASC_KEY_ID:?}" -authenticationKeyIssuerID "${ASC_ISSUER_ID:?}")
fi
output="$(pwd)/dist/appstore/$platform"
mkdir -p "$output"
archive="$output/VaultPass.xcarchive"
destination_kind=export; internal_only=false
if [[ "${UPLOAD:-0}" == 1 ]]; then destination_kind=upload; internal_only=true; fi
if [[ "${SUBMITTABLE:-0}" == 1 ]]; then internal_only=false; fi
options=$(mktemp -t vaultpass-export)
trap 'rm -f "$options"' EXIT
# Signing identifiers stay in the ignored local export options only.
cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>$destination_kind</string>
<key>testFlightInternalTestingOnly</key><$internal_only/>
<key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
args=(-project "$project" -scheme "$scheme" -configuration Release -destination "$destination" -archivePath "$archive" -allowProvisioningUpdates ${xcode_auth[@]+"${xcode_auth[@]}"})
if [[ "$platform" == macos ]]; then args+=(-xcconfig VaultPass/AppStore.xcconfig); fi
if [[ -n "${DERIVED_DATA:-}" ]]; then args+=(-derivedDataPath "$DERIVED_DATA"); fi
xcodebuild "${args[@]}" "DEVELOPMENT_TEAM=$TEAM_ID" CODE_SIGN_STYLE=Automatic archive
# Checked before anything leaves the Mac.
if [[ "$platform" == macos ]]; then
  app="$archive/Products/Applications/VaultPass.app"
  [[ -d "$app" ]] || fail "Archived app missing"
  symbols=$(mktemp -t vaultpass-symbols)
  trap 'rm -f "$options" "$symbols"' EXIT
  xcrun nm "$app/Contents/MacOS/VaultPass" > "$symbols" || fail "Cannot inspect app symbols"
  # Strings too: a stripped binary keeps Swift type metadata names but no symbol table.
  strings -a "$app/Contents/MacOS/VaultPass" >> "$symbols"
  if grep -q GitHubSoftwareUpdateService "$symbols"; then fail "Direct-download updater present in App Store archive"; fi
  count=0
  while IFS= read -r -d '' bundle; do
    [[ -f "$bundle/Contents/Resources/PrivacyInfo.xcprivacy" || -f "$bundle/PrivacyInfo.xcprivacy" ]] || fail "Privacy manifest missing: $bundle"
    count=$((count + 1))
  done < <(find "$app" -type d \( -name '*.app' -o -name '*.appex' -o -name '*.bundle' -o -name '*.framework' \) -print0)
  [[ "$count" -ge 3 ]] || fail "Expected app, Safari and AutoFill bundles"
fi
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output" -exportOptionsPlist "$options" -allowProvisioningUpdates ${xcode_auth[@]+"${xcode_auth[@]}"} "DEVELOPMENT_TEAM=$TEAM_ID"
if [[ "$destination_kind" == upload ]]; then
  if [[ "$internal_only" == true ]]; then kind='a TestFlight Internal Only'; else kind='a submittable'; fi
  printf 'Uploaded to App Store Connect as %s build.\nIt appears in TestFlight after processing; answer export compliance there if asked.\n' "$kind"
else
  printf 'Exported to %s\nNext: run again with UPLOAD=1, or upload with Transporter. Nothing has been uploaded.\n' "$output"
fi
