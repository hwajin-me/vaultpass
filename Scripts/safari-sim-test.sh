#!/bin/bash
# Runs the iOS Safari extension journeys (VaultPassiOS/UITests/SafariExtensionJourneyTests) in a
# Simulator against Scripts/safari-test-site served over HTTPS on localhost:8443.
# Usage: Scripts/safari-sim-test.sh SIMULATOR_UDID [DERIVED_DATA] [RESULT_BUNDLE]
# A throwaway self-signed certificate is made in a temporary folder and trusted by that
# Simulator only (simctl keychain); nothing is added to the Mac's keychain.
set -euo pipefail
udid="${1:?Simulator UDID}"
derived="${2:-$(mktemp -d)/dd}"
result=(); [ -n "${3:-}" ] && result=(-resultBundlePath "$3")
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'kill "${server:-0}" 2>/dev/null || true; rm -rf "$work"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout "$work/key.pem" -out "$work/cert.pem" \
    -subj "/CN=VaultPass Safari test (localhost)" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "extendedKeyUsage=serverAuth" -addext "keyUsage=critical,digitalSignature,keyCertSign" 2>/dev/null
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl keychain "$udid" add-root-cert "$work/cert.pem"

# Apple's own Python: the Mac's firewall lets built-in software accept connections.
/usr/bin/python3 -I "$root/Scripts/safari-test-site/serve.py" "$work/cert.pem" "$work/key.pem" &
server=$!
sleep 1
curl -sf --max-time 10 --cacert "$work/cert.pem" https://localhost:8443/login.html >/dev/null

TEST_RUNNER_VAULTPASS_SAFARI_TEST_SITE="https://localhost:8443" xcodebuild test \
    -project "$root/VaultPass/VaultPass.xcodeproj" -scheme VaultPass-iOS -destination "id=$udid" \
    -derivedDataPath "$derived" "${result[@]}" \
    -only-testing:VaultPassUITests-iOS/SafariExtensionJourneyTests
