#!/usr/bin/env bash
#
# Release VaultPass from this Mac: sign, notarize, push main, create the GitHub release
# and publish the central distribution release. Nothing is signed in CI and no secret leaves the Mac:
# the certificate and notary password stay in the login keychain, the profiles in
# ~/Library/Application Support/VaultPassRelease.
#
# Usage: Scripts/publish-release.sh
#   REUSE_ZIP=1     publish the existing dist/VaultPass-<version>.zip instead of building
#   DRAFT=1         create a draft; the cask is then left unchanged
#   NOTES_FILE=<f>  release notes (otherwise GitHub generates them)
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/team-id.sh
export TEAM_ID
REPO=hwajin-me/vaultpass   # explicit: gh would otherwise pick the upstream of this fork
fail() { echo "✗ $*" >&2; exit 1; }

[ "$(git branch --show-current)" = main ] || fail "Switch to main first."
[ -z "$(git status --porcelain)" ] || fail "Commit or discard local changes first."
[[ "$(git remote get-url origin)" == *"$REPO"* ]] || fail "origin is not $REPO."
gh auth status >/dev/null 2>&1 || fail "Sign in first: gh auth login"
git fetch -q origin main
git merge-base --is-ancestor origin/main HEAD || fail "origin/main has commits that are not here. Merge them first."
Scripts/check-private-info.sh origin/main

VERSION=$(grep -oE 'MARKETING_VERSION = [^;]+' VaultPass/VaultPass.xcodeproj/project.pbxproj | sort -u | sed 's/.*= //')
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "MARKETING_VERSION must be one MAJOR.MINOR.PATCH for all targets (found: $VERSION)."
TAG="v$VERSION"
[ -z "$(git ls-remote --tags origin "refs/tags/$TAG")" ] || fail "$TAG already exists. Raise MARKETING_VERSION."

ZIP="dist/VaultPass-$VERSION.zip"
COMMIT_MARK="$ZIP.commit"   # written by release.sh: source tree the zip was built from
[ "${REUSE_ZIP:-0}" = 1 ] || env -u SIGN_ONLY Scripts/release.sh
[ -f "$ZIP" ] || fail "$ZIP is missing."
# Compare file contents, not commit IDs: rewriting commit authors must not force a rebuild.
[ -f "$COMMIT_MARK" ] && [ "$(cat "$COMMIT_MARK")" = "$(git rev-parse 'HEAD^{tree}')" ] ||
    fail "$ZIP was not built from the current sources. Run without REUSE_ZIP."

echo "▸ Checking the notarized app…"
CHECK=$(mktemp -d); trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$ZIP" "$CHECK"
APP="$CHECK/VaultPass.app"
codesign --verify --deep --strict -R="anchor apple generic and identifier \"us.myong.vaultpass\" and certificate leaf[subject.OU] = \"$TEAM_ID\"" "$APP" || fail "Signature check failed."
xcrun stapler validate -q "$APP" || fail "No notarization ticket is stapled."
spctl --assess --type execute "$APP" || fail "Gatekeeper rejects the app."
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$VERSION" ] || fail "The zip holds another version."

# Validate before publishing so CDN clients receive the exact notarized archive.
python3 - "dist/update.json" "$ZIP" "$VERSION" "$REPO" <<'PYMANIFEST'
import hashlib, json, pathlib, sys
manifest, archive, version, repo = sys.argv[1:]
release = json.loads(pathlib.Path(manifest).read_text())
archive = pathlib.Path(archive)
hasher = hashlib.sha256()   # Chunked: works on the system Python 3.9 too (no file_digest).
with archive.open("rb") as source:
    for chunk in iter(lambda: source.read(1 << 20), b""):
        hasher.update(chunk)
digest = "sha256:" + hasher.hexdigest()
expected = dict(name=archive.name, size=archive.stat().st_size, digest=digest,
                browser_download_url=f"https://github.com/{repo}/releases/download/v{version}/{archive.name}")
if (release.get("tag_name") != f"v{version}" or release.get("draft") is not False
        or release.get("prerelease") is not False
        or release.get("html_url") != f"https://github.com/{repo}/releases/tag/v{version}"
        or release.get("assets") != [expected]):
    raise SystemExit("update.json does not match the release archive; rebuild it.")
PYMANIFEST

echo "▸ Pushing main and creating ${TAG}…"
git push origin HEAD:main
ARGS=(--repo "$REPO" --target "$(git rev-parse HEAD)" --title "VaultPass $VERSION")
if [ -n "${NOTES_FILE:-}" ]; then ARGS+=(--notes-file "$NOTES_FILE"); else ARGS+=(--generate-notes); fi
[ "${DRAFT:-0}" != 1 ] || ARGS+=(--draft)
gh release create "$TAG" "$ZIP" "dist/update.json" "${ARGS[@]}"
if [ "${DRAFT:-0}" = 1 ]; then
    echo "✓ Draft created. After publishing it, update the legacy feed and publish the signed ZIP and notes as vaultpass-v$VERSION in hwajin-me/homebrew-tap."
    exit 0
fi

# Only now can Homebrew download the file, so the cask changes last.
cp dist/update.json update.json
git add -- update.json
if ! git diff --cached --quiet -- update.json; then
    git commit -q -m "chore: update legacy release feed to $VERSION" -- update.json
    git push origin HEAD:main
fi
# Keep the source release for installed versions using the original endpoints.
CENTRAL_NOTES=$(gh release view "$TAG" --repo "$REPO" --json body --jq .body)
printf '%s\n' "$CENTRAL_NOTES" > "$CHECK/release-notes.md"
gh release create "vaultpass-v$VERSION" "$ZIP" --repo hwajin-me/homebrew-tap \
    --title "VaultPass $VERSION" --latest=false --notes-file "$CHECK/release-notes.md"
echo "✓ Released VaultPass $VERSION."
