#!/usr/bin/env bash
set -euo pipefail

APP_PATH="/Applications/JustNow.app"
BUNDLE_ID="sg.tk.JustNow"
# Commands an Amp Mac satellite runs for an agent are attributed to this process.
DRIVER_HOST="${DRIVER_HOST:-/opt/namespace/vmguest}"
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"
APPROVALS="${HOME}/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"

usage() {
  cat <<'EOF'
Usage:
  ./Scripts/seed-disposable-vm-permissions.sh --disposable-vm

Pre-approves the installed /Applications/JustNow.app and the smoke-test driver in a
disposable macOS VM, so no one has to type a password or click a permission prompt.
It writes the system TCC database directly, which needs SIP disabled and passwordless
sudo. Never run it on a Mac that holds personal data: see Docs/local-development.md.

Run it after installing the build under test and while JustNow is not running. The
Screen Recording grant is bound to that build's code signature, so run it again after
replacing the app.
EOF
}

fail() {
  echo "error: $*" >&2
  exit 1
}

if [ "$#" -ne 1 ] || [ "$1" != "--disposable-vm" ]; then
  usage >&2
  exit 2
fi

[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = "1" ] || fail "not a virtual machine; refusing to change permissions."
csrutil status | grep -q "disabled" || fail "SIP is enabled, so the system TCC database is not writable."
sudo -n true 2>/dev/null || fail "passwordless sudo is required."
[ -d "${APP_PATH}" ] || fail "install ${APP_PATH} first."
if pgrep -x JustNow >/dev/null; then
  fail "quit JustNow first; macOS rewrites its capture approval while the app runs."
fi

# Grants a TCC service to the code at $4, bound to its designated requirement.
grant() {
  local service="$1" client="$2" client_type="$3" code_path="$4" requirement hex quote="'"
  requirement="$(codesign -dr - "${code_path}" 2>/dev/null | sed -n 's/^.*designated => //p')"
  [ -n "${requirement}" ] || fail "no designated requirement for ${code_path}."
  hex="$(printf '%s\n' "${requirement}" | csreq -r- -b /dev/stdout | xxd -p | tr -d '\n')"
  # A client path may contain an apostrophe; SQLite string literals double it.
  sudo sqlite3 "${TCC_DB}" "INSERT OR REPLACE INTO access
    (service, client, client_type, auth_value, auth_reason, auth_version, csreq, indirect_object_identifier, flags)
    VALUES ('${service}', '${client//${quote}/${quote}${quote}}', ${client_type}, 2, 4, 1, X'${hex}', 'UNUSED', 0);"
}

grant kTCCServiceScreenCapture "${BUNDLE_ID}" 0 "${APP_PATH}"

# The smoke-test driver reads JustNow's windows and posts key events.
if [ -e "${DRIVER_HOST}" ]; then
  grant kTCCServiceAccessibility "${DRIVER_HOST}" 1 "${DRIVER_HOST}"
  grant kTCCServicePostEvent "${DRIVER_HOST}" 1 "${DRIVER_HOST}"
else
  echo "warning: ${DRIVER_HOST} not found; the smoke-test driver was not granted Accessibility." >&2
fi

# replayd owns the "requesting to bypass the system private window picker" alert. It
# keeps approvals in memory and writes them back on a normal exit, so stop it outright
# on both sides of the edit.
killall -9 replayd 2>/dev/null || true
defaults write "${APPROVALS}" "${BUNDLE_ID}" \
  '<dict><key>kScreenCaptureApprovalLastAlerted</key><date>2099-01-01T00:00:00Z</date><key>kScreenCaptureApprovalLastUsed</key><date>2099-01-01T00:00:00Z</date></dict>'
killall -9 replayd 2>/dev/null || true

# Sparkle's first-run question would sit over the screen being captured.
defaults write "${BUNDLE_ID}" SUEnableAutomaticChecks -bool false

echo "Seeded ${BUNDLE_ID} in this VM: Screen Recording, capture approval, driver Accessibility."
