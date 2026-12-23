#!/usr/bin/env bash
# Install and configure ClawTank for an RDP session on an Apple silicon runner.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
# shellcheck source=scripts/common.sh
source ./common.sh

VERSION=0.9.0
SHA256=a6fdec19888541574dc41d9a4dcb18dde5f9bdb0dbccb73cfe47915670f5e6af
APP=/Applications/ClawTank.app
BUNDLE_ID=dev.clawtank.ClawTank
RDP_PASSWORD=${RDP_PASSWORD:?RDP_PASSWORD is required}
RUN_USER=$(console_user)

[[ "$(uname -m)" == arm64 ]] || die "ClawTank requires an Apple silicon runner (arm64)"
[[ "$RUN_USER" != root ]] || die "ClawTank requires an active macOS GUI session"

python3 - "$RUN_USER" <<'PY' || die "RDP_PASSWORD must be at least 20 characters, avoid common/repetitive values, and not contain the macOS username"
import os
import sys

password = os.environ["RDP_PASSWORD"]
username = sys.argv[1]
lower = password.lower()
common = {
    "password1234", "123456789012", "qwertyuiopas", "passwordpassword",
    "letmeinletmein", "administrator", "iloveyou1234", "welcome12345",
    "000000000000", "111111111111",
}
if (
    len(password) < 20
    or len(set(password)) < 4
    or username.lower() in lower
    or lower in common
    or lower.startswith(("password", "qwerty"))
):
    raise SystemExit(1)
PY

log "downloading ClawTank $VERSION"
DMG="$RUNNER_TEMP/ClawTank-$VERSION-arm64.dmg"
MOUNT="$RUNNER_TEMP/clawtank-mount"
mkdir -p "$MOUNT"
curl -fsSL \
  "https://github.com/HMAKT99/ClawTank/releases/download/v$VERSION/ClawTank-$VERSION-arm64.dmg" \
  -o "$DMG" || die "could not download ClawTank"
printf '%s  %s\n' "$SHA256" "$DMG" | shasum -a 256 -c - >/dev/null \
  || die "ClawTank download checksum did not match"

hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$DMG" \
  || die "could not mount the ClawTank disk image"
if [[ ! -d "$MOUNT/ClawTank.app" ]]; then
  hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
  die "ClawTank.app was not present in the disk image"
fi
sudo ditto "$MOUNT/ClawTank.app" "$APP" || die "could not install ClawTank"
hdiutil detach "$MOUNT" -quiet || die "could not unmount the ClawTank disk image"
xattr -dr com.apple.quarantine "$APP" || die "could not clear the quarantine flag from verified ClawTank"

log "granting ClawTank screen capture and input permissions"
TCC_USERS=("$RUN_USER")
CSREQ=$(csreq_hex "$APP") || CSREQ=""
if [[ -n "$CSREQ" ]]; then
  tcc_grant_all kTCCServiceScreenCapture "$BUNDLE_ID" 0 "$CSREQ" \
    || warn "Screen Recording could not be pre-approved; RDP may show a test pattern"
  tcc_grant_all kTCCServiceAccessibility "$BUNDLE_ID" 0 "$CSREQ" \
    || warn "Accessibility could not be pre-approved; remote keyboard and mouse may not work"
  restart_tccd
else
  warn "could not read ClawTank's code requirement; permissions were not pre-approved"
fi

log "configuring ClawTank for the RDP tunnel"
as_user "$RUN_USER" defaults write "$BUNDLE_ID" port -int 3389 \
  || die "could not configure the ClawTank RDP port"
as_user "$RUN_USER" defaults write "$BUNDLE_ID" lanOnly -bool false \
  || die "could not configure ClawTank for the ngrok tunnel"
as_user "$RUN_USER" defaults write "$BUNDLE_ID" onboarded -bool true \
  || die "could not suppress first-run setup"
as_user "$RUN_USER" defaults write "$BUNDLE_ID" keepAwake -bool true \
  || die "could not enable keep-awake"

HOME_DIR=$(dscl . -read "/Users/$RUN_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
[[ -n "$HOME_DIR" ]] || die "could not find the home directory for $RUN_USER"
SECRET_DIR="$HOME_DIR/Library/Application Support/ClawTank/secrets"
sudo -u "$RUN_USER" mkdir -p "$SECRET_DIR" || die "could not create the ClawTank secret directory"
sudo chmod 700 "$SECRET_DIR"
sudo chown "$RUN_USER" "$SECRET_DIR"
printf '%s' "$RDP_PASSWORD" | sudo -u "$RUN_USER" sh -c 'umask 077; cat > "$1"' sh "$SECRET_DIR/rdp-password.secret" \
  || die "could not configure the RDP password"
sudo chmod 600 "$SECRET_DIR/rdp-password.secret"

log "starting ClawTank in the runner's GUI session"
as_user "$RUN_USER" /usr/bin/open -g -a "$APP" || die "could not launch ClawTank"
log "waiting for the RDP listener on port 3389"
for _ in $(seq 1 60); do
  if nc -z 127.0.0.1 3389 >/dev/null 2>&1; then
    log "ClawTank is accepting RDP connections on port 3389"
    keep_display_awake "$RUN_USER"
    summary "ClawTank RDP is ready on port 3389 for macOS user \`$RUN_USER\`."
    exit 0
  fi
  sleep 2
done

warn "ClawTank did not open port 3389; recent app logs follow"
log show --last 2m --style compact --predicate "process == \"ClawTank\"" 2>/dev/null | tail -40 || true
die "ClawTank failed to start its RDP listener"
