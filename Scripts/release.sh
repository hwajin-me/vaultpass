#!/usr/bin/env bash
#
# Build VaultPass for release, sign it with Developer ID, have Apple notarize it,
# staple the ticket and zip it. Modelled on open-caffeine's Scripts/release.sh.
#
# Unlike open-caffeine, VaultPass uses restricted entitlements (keychain-access-groups,
# App Group, AutoFill credential provider, iCloud key-value store). macOS only
# honours them when a matching *Developer ID* provisioning profile is embedded in
# each bundle, so the script needs one profile per bundle:
#
#   us.myong.vaultpass                        → $APP_PROFILE
#   us.myong.vaultpass.credential-provider    → $EXT_PROFILE
#   us.myong.vaultpass.safari                 → $SAFARI_PROFILE
#
# Scripts/make-profiles.sh creates them and stores them in $PROFILE_DIR, where this
# script looks by default. Profiles, .p12 files and private keys never go into the repository.
#
# The login keychain needs:
#   - a "Developer ID Application" certificate of team $TEAM_ID
#   - notarytool credentials saved as $NOTARY_PROFILE, once:
#       xcrun notarytool store-credentials vaultpass --apple-id <Apple ID> --team-id <TEAM_ID>
#
# Usage: Scripts/release.sh   (Scripts/publish-release.sh also publishes the result)
#   SIGN_IDENTITY=<SHA-1 or name>  sign with another certificate of the team
#   SIGN_ONLY=1                    stop once the app is signed and checked
#   BUILD_NUMBER=<n>               override CFBundleVersion
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT_ROOT="$(pwd)"
REPO=hwajin-me/vaultpass

. Scripts/team-id.sh
PROFILE_DIR="${PROFILE_DIR:-$HOME/Library/Application Support/VaultPassRelease}"
APP_PROFILE="${APP_PROFILE:-$PROFILE_DIR/app.provisionprofile}"
EXT_PROFILE="${EXT_PROFILE:-$PROFILE_DIR/ext.provisionprofile}"
SAFARI_PROFILE="${SAFARI_PROFILE:-$PROFILE_DIR/safari.provisionprofile}"
NOTARY_PROFILE="${NOTARY_PROFILE:-vaultpass}"
SIGN_ONLY="${SIGN_ONLY:-0}"
NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
APP_ID="us.myong.vaultpass"
EXT_ID="$APP_ID.credential-provider"
BUILD="$PROJECT_ROOT/.build/release"
DIST="$PROJECT_ROOT/dist"

fail() { echo "✗ $*" >&2; exit 1; }

select_identity() {
    local kind="$1" hash cert subject
    while read -r hash; do
        cert=$(security find-certificate -a -p | openssl crl2pkcs7 -nocrl -certfile /dev/stdin | openssl pkcs7 -print_certs 2>/dev/null) || continue
        # Extract each certificate and match its SHA-1 to an available private-key identity.
        if printf '%s\n' "$cert" | python3 -c '
import sys, subprocess, re
team, wanted = sys.argv[1:]
for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", sys.stdin.read(), re.S):
    info = subprocess.check_output(["openssl", "x509", "-noout", "-subject", "-nameopt", "sep_multiline", "-fingerprint", "-sha1"], input=pem.encode()).decode()
    ou = re.search(r"^\s*OU\s*=\s*(.+)$", info, re.M)
    fp = re.search(r"Fingerprint=(.*)", info)
    if ou and ou.group(1).strip() == team and fp and fp.group(1).replace(":", "").strip().upper() == wanted.upper():
        sys.exit(0)
sys.exit(1)
' "$TEAM_ID" "$hash"; then printf '%s\n' "$hash"; return; fi
    done < <(security find-identity -v -p codesigning | awk -v kind="$kind" 'index($0, kind) {print $2}')
}

check_capabilities() { # source-entitlements bundle-id decoded-profile
    python3 - "$1" "$2" "$3" "$TEAM_ID" <<'PY_CAP'
import plistlib, sys, fnmatch
source, bundle, profile, team = sys.argv[1:]
text = open(source).read()
for key, value in {'AppIdentifierPrefix': team+'.', 'TeamIdentifierPrefix': team+'.', 'CFBundleIdentifier': bundle, 'PRODUCT_BUNDLE_IDENTIFIER': bundle}.items():
    text = text.replace('$('+key+')', value)
required = plistlib.loads(text.encode())
allowed = plistlib.load(open(profile, 'rb'))['Entitlements']
def permits(want, grant):
    if isinstance(want, list):
        return isinstance(grant, list) and all(any(permits(w, g) for g in grant) for w in want)
    if isinstance(want, str):
        return isinstance(grant, str) and fnmatch.fnmatchcase(want, grant)
    return type(want) is type(grant) and want == grant
for key, value in required.items():
    # Sandbox permissions are self-authorized; app groups require profile authorization.
    if key.startswith('com.apple.security.') and key != 'com.apple.security.application-groups':
        continue
    if key not in allowed or not permits(value, allowed[key]):
        sys.exit('Provisioning profile does not authorize '+bundle+': '+key)
PY_CAP
}

# Picked by SHA-1, so a Developer ID of another team is never used.
if [ -n "${SIGN_IDENTITY:-}" ]; then
    IDENTITY="$SIGN_IDENTITY"
else
    IDENTITY=$(select_identity 'Developer ID Application:')
fi
[ -n "$IDENTITY" ] || fail "No \"Developer ID Application\" certificate of team $TEAM_ID in the keychain."

[ -n "${APP_PROFILE:-}" ] && [ -f "$APP_PROFILE" ] || fail "Set APP_PROFILE to the Developer ID profile of $APP_ID."
if [ "$SIGN_ONLY" != 1 ]; then
    # Notary credentials belong to the Apple ID, not the app: a profile saved under the old
    # name still works. Used only when none is saved under the new name.
    if ! NOTARY_ERROR=$(xcrun notarytool history "${NOTARY_AUTH[@]}" 2>&1 >/dev/null); then
        case "$NOTARY_ERROR" in
            *keychainLocked*|*"User interaction is not allowed"*)
                fail "Cannot access notary profile $NOTARY_PROFILE. Unlock the default keychain in the session running this script. $NOTARY_ERROR"
                ;;
        esac
        fail "Notary profile $NOTARY_PROFILE could not be verified. $NOTARY_ERROR"
    fi
fi

# A profile must belong to this team, name this bundle ID exactly, be a Developer ID
# profile (no device list) and not be expired; otherwise macOS rejects the app at launch.
check_profile() { # profile bundle-id source-entitlements
    local plist; plist=$(mktemp)
    security cms -D -i "$1" > "$plist" 2>/dev/null || fail "$1 is not a signed provisioning profile."
    local appid team expiry
    appid=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$plist")
    team=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$plist")
    expiry=$(/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' "$plist")
    /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$plist" >/dev/null 2>&1 &&
        fail "$1 is a development profile; notarization needs a Developer ID profile."
    check_capabilities "$3" "$2" "$plist" || fail "Profile capability mismatch"
    rm -f "$plist"
    [ "$team" = "$TEAM_ID" ] || fail "$1 belongs to team $team, not $TEAM_ID."
    [ "$appid" = "$TEAM_ID.$2" ] || fail "$1 is for $appid, not $TEAM_ID.$2."
    [ "$(date -j -f '%a %b %d %T %Z %Y' "$expiry" +%s 2>/dev/null || echo 0)" -gt "$(date +%s)" ] ||
        echo "! Could not confirm that $1 is still valid (expires $expiry)." >&2
}
check_profile "$APP_PROFILE" "$APP_ID" VaultPass/VaultPass/VaultPass.entitlements
[ -n "${EXT_PROFILE:-}" ] && [ -f "$EXT_PROFILE" ] || fail "Set EXT_PROFILE for $EXT_ID."
[ -n "${SAFARI_PROFILE:-}" ] && [ -f "$SAFARI_PROFILE" ] || fail "Set SAFARI_PROFILE for us.myong.vaultpass.safari."
check_profile "$EXT_PROFILE" "$EXT_ID" VaultPass/CredentialProvider/CredentialProvider.entitlements
check_profile "$SAFARI_PROFILE" us.myong.vaultpass.safari VaultPass/SafariExtension/SafariExtension.entitlements

SOURCE_TREE=$(git rev-parse 'HEAD^{tree}')
echo "▸ Building Release…"
# Built unsigned; every bundle is signed below with the Developer ID and its profile,
# which needs no Apple account in Xcode.
xcodebuild -project VaultPass/VaultPass.xcodeproj -scheme VaultPass -configuration Release \
    -destination 'generic/platform=macOS' ONLY_ACTIVE_ARCH=NO \
    -derivedDataPath "$BUILD" \
    CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    ${BUILD_NUMBER:+CURRENT_PROJECT_VERSION="$BUILD_NUMBER"} build >/dev/null
APP="$BUILD/Build/Products/Release/VaultPass.app"
EXT="$APP/Contents/PlugIns/VaultPassCredentialProvider.appex"
[ -d "$APP" ] || fail "Build produced no VaultPass.app."
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")

# Expand the build-setting variables in the source entitlements, then add the identifiers
# a profile-backed Developer ID signature must carry.
resolve_entitlements() { # source bundle-id output
    sed -e "s/\$(AppIdentifierPrefix)/$TEAM_ID./g" \
        -e "s/\$(TeamIdentifierPrefix)/$TEAM_ID./g" \
        -e "s/\$(CFBundleIdentifier)/$2/g" \
        -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$2/g" "$1" > "$3"
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM_ID.$2" "$3"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$3"
    ! grep -q '\$(' "$3" || fail "Unresolved build variable left in $3."
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
sign() { codesign --force --timestamp --options runtime --sign "$IDENTITY" "$@"; }

echo "▸ Signing…"
# Inside out: each signature seals the code inside it.
if [ -d "$EXT" ]; then
    [ -n "${EXT_PROFILE:-}" ] && [ -f "$EXT_PROFILE" ] || fail "The app embeds $EXT_ID; set EXT_PROFILE to its Developer ID profile."
    check_profile "$EXT_PROFILE" "$EXT_ID" VaultPass/CredentialProvider/CredentialProvider.entitlements
    cp "$EXT_PROFILE" "$EXT/Contents/embedded.provisionprofile"
    resolve_entitlements VaultPass/CredentialProvider/CredentialProvider.entitlements "$EXT_ID" "$WORK/ext.entitlements"
    sign --entitlements "$WORK/ext.entitlements" "$EXT"
fi
# Safari has a separate App ID and provisioning profile; never reuse EXT_PROFILE.
SAFARI_EXT="$APP/Contents/PlugIns/VaultPassSafariExtension.appex"
if [ -d "$SAFARI_EXT" ]; then
    [ -n "${SAFARI_PROFILE:-}" ] || fail "SAFARI_PROFILE is required for us.myong.vaultpass.safari (own provisioning profile)."
    check_profile "$SAFARI_PROFILE" us.myong.vaultpass.safari VaultPass/SafariExtension/SafariExtension.entitlements
    cp "$SAFARI_PROFILE" "$SAFARI_EXT/Contents/embedded.provisionprofile"
    resolve_entitlements VaultPass/SafariExtension/SafariExtension.entitlements us.myong.vaultpass.safari "$WORK/safari.entitlements"
    sign --entitlements "$WORK/safari.entitlements" "$SAFARI_EXT"
fi
while IFS= read -r -d '' fw; do sign "$fw"; done < <(find "$APP/Contents/Frameworks" -maxdepth 1 -name '*.framework' -print0 2>/dev/null)
cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
resolve_entitlements VaultPass/VaultPass/VaultPass.entitlements "$APP_ID" "$WORK/app.entitlements"
sign --entitlements "$WORK/app.entitlements" "$APP"

echo "▸ Checking signatures…"
codesign --verify --deep --strict "$APP"
# Notarization refuses any executable not signed by the team with the hardened
# runtime and a secure timestamp.
while IFS= read -r -d '' file; do
    case "$(file -b "$file")" in Mach-O*) ;; *) continue ;; esac
    where="${file#"$APP/"}"
    info=$(codesign -dvv "$file" 2>&1) || fail "Not signed: $where"
    grep -q "^TeamIdentifier=$TEAM_ID\$" <<<"$info" || fail "Not signed by team $TEAM_ID: $where"
    grep -q '^CodeDirectory .*flags=.*runtime' <<<"$info" || fail "No hardened runtime: $where"
    grep -q '^Timestamp=' <<<"$info" || fail "No secure timestamp: $where"
done < <(find "$APP" -type f -print0)
# A stable designated requirement (team + bundle ID, not cdhash) is what lets keychain
# "Always Allow" decisions survive updates.
codesign --verify -R "=identifier \"$APP_ID\" and anchor apple generic and certificate leaf[subject.OU] = \"$TEAM_ID\"" "$APP"

# Xcode registers what it builds. Safari and AutoFill prefer the highest version, so they
# would run the extensions of this build folder instead of those in /Applications.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" >/dev/null 2>&1 || true
for extension in "$APP"/Contents/PlugIns/*.appex; do pluginkit -r "$extension" 2>/dev/null || true; done

if [ "$SIGN_ONLY" = 1 ]; then
    echo "✓ Signed and checked: $APP"
    echo "  SIGN_ONLY: not notarized or zipped."
    exit 0
fi

echo "▸ Notarizing…"
ditto -c -k --keepParent "$APP" "$WORK/upload.zip"
# Set NOTARY_S3_ACCELERATION=0 if the accelerated upload endpoint times out.
NOTARY_UPLOAD=()
if [ "${NOTARY_S3_ACCELERATION:-1}" = 0 ]; then
    NOTARY_UPLOAD+=(--no-s3-acceleration)
fi
OUT=$(xcrun notarytool submit "$WORK/upload.zip" "${NOTARY_AUTH[@]}" ${NOTARY_UPLOAD[@]+"${NOTARY_UPLOAD[@]}"} --wait --output-format json)
ID=$(plutil -extract id raw - <<<"$OUT")
STATUS=$(plutil -extract status raw - <<<"$OUT")
if [ "$STATUS" != "Accepted" ]; then
    xcrun notarytool log "$ID" "${NOTARY_AUTH[@]}" >&2 || true
    fail "Notarization $STATUS ($ID)."
fi
xcrun stapler staple -q "$APP"
spctl --assess --type execute "$APP" || fail "Gatekeeper rejects the stapled app."

mkdir -p "$DIST"
ZIP="$DIST/VaultPass-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
SIZE=$(stat -f%z "$ZIP")
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')
python3 - "$DIST/update.json" "$VERSION" "$REPO" "$SIZE" "$SHA" <<'PYMANIFEST'
import json, sys
path, version, repo, size, sha = sys.argv[1:]
asset = f"VaultPass-{version}.zip"
release = dict(tag_name=f"v{version}", draft=False, prerelease=False, body="",
               html_url=f"https://github.com/{repo}/releases/tag/v{version}",
               assets=[dict(name=asset, size=int(size),
                            browser_download_url=f"https://github.com/{repo}/releases/download/v{version}/{asset}",
                            digest=f"sha256:{sha}")])
with open(path, "w") as output:
    output.write(json.dumps(release, indent=2) + "\n")
PYMANIFEST

# publish-release.sh uses this to refuse a zip that does not match the sources.
if [ "$SOURCE_TREE" = "$(git rev-parse 'HEAD^{tree}')" ] && [ -z "$(git status --porcelain)" ]; then
    echo "$SOURCE_TREE" > "$ZIP.commit"
else
    rm -f "$ZIP.commit"; echo "! The sources had uncommitted changes; publish-release.sh will not accept this zip." >&2
fi
echo "✓ Built, signed, notarized and stapled: $ZIP"
