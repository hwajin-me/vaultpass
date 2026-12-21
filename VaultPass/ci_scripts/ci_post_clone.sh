#!/bin/sh
set -eu

# The shared project already includes LocalConfig.xcconfig when present.
# Leave signing to Xcode Cloud and preserve the local Developer ID build path.
fail() { echo "ci_post_clone: $*" >&2; exit 1; }

case "${CI_PRODUCT_PLATFORM:-}/${CI_XCODE_SCHEME:-}" in
    iOS/VaultPass) fail "Select VaultPass-iOS for the iOS action. VaultPass supports macOS only." ;;
    macOS/VaultPass-iOS) fail "Select VaultPass for the macOS action. VaultPass-iOS supports iOS only." ;;
esac

cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing Xcode Cloud checkout}/VaultPass" || fail "no VaultPass folder in the checkout"
test -d VaultPass.xcodeproj || fail "VaultPass.xcodeproj is missing"
test -f Signing.xcconfig || fail "Signing.xcconfig is missing"
test -f ../LocalPackages/Argon2Swift/Package.swift || fail "LocalPackages/Argon2Swift is missing"

config='// Cloud archives are distributed through App Store Connect.
SWIFT_ACTIVE_COMPILATION_CONDITIONS[config=Release][sdk=macosx*] = $(inherited) APP_STORE'

# Xcode Cloud may run this script again in a checkout it already prepared (a test
# action after its build): the file this script wrote is accepted as is. Any other
# LocalConfig.xcconfig is a developer's and is never overwritten.
if [ -L LocalConfig.xcconfig ]; then
    fail "Refusing to replace the LocalConfig.xcconfig link."
fi
if [ -e LocalConfig.xcconfig ]; then
    if [ "$(cat LocalConfig.xcconfig)" = "$config" ]; then
        echo "ci_post_clone: LocalConfig.xcconfig already prepared."
        exit 0
    fi
    fail "Refusing to overwrite an existing LocalConfig.xcconfig."
fi
set -C
printf '%s\n' "$config" > LocalConfig.xcconfig
echo "ci_post_clone: prepared LocalConfig.xcconfig."
