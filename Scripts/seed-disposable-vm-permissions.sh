#!/usr/bin/env bash
set -euo pipefail

APP_PATH="/Applications/JustNow.app"
BUNDLE_ID="sg.tk.JustNow"
# The guest agent of an Amp Mac satellite. Commands an agent runs there, such as the
# smoke-test driver, are attributed to it.
SATELLITE_AGENT="/opt/namespace/vmguest"
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"
APPROVALS="${HOME}/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"

usage() {
  cat <<'EOF'
Usage:
  ./Scripts/seed-disposable-vm-permissions.sh --disposable-vm

Pre-approves the installed /Applications/JustNow.app and the smoke-test driver on an
Amp Mac satellite, a disposable macOS VM, so no one has to type a password or click a
permission prompt. It refuses to run anywhere else. It writes the system TCC database
directly, which needs SIP disabled and passwordless sudo. Never run it on a Mac that
holds personal data: see Docs/local-development.md.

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
# A VM someone keeps can also have SIP off and passwordless sudo, so require the satellite's agent.
[ -x "${SATELLITE_AGENT}" ] || fail "not an Amp Mac satellite (${SATELLITE_AGENT} is missing); refusing to change permissions."
csrutil status | grep -q "disabled" || fail "SIP is enabled, so the system TCC database is not writable."
sudo -n true 2>/dev/null || fail "passwordless sudo is required."
[ -d "${APP_PATH}" ] || fail "install ${APP_PATH} first."
if pgrep -x JustNow >/dev/null; then
  fail "quit JustNow first; macOS rewrites its capture approval while the app runs."
fi

# Prints the designated requirement of the code at $1 as hex, the form TCC stores.
requirement_hex() {
  local requirement
  requirement="$(codesign -dr - "$1" 2>/dev/null | sed -n 's/^.*designated => //p')" || true
  [ -n "${requirement}" ] || fail "no designated requirement for $1; it must be signed, ad-hoc at least."
  printf '%s\n' "${requirement}" | csreq -r- -b /dev/stdout | xxd -p | tr -d '\n'
}

# Grants TCC service $1 to client $2 (type $3: 0 bundle ID, 1 path), bound to requirement $4.
grant() {
  sudo sqlite3 "${TCC_DB}" "INSERT OR REPLACE INTO access
    (service, client, client_type, auth_value, auth_reason, auth_version, csreq, indirect_object_identifier, flags)
    VALUES ('$1', '$2', $3, 2, 4, 1, X'$4', 'UNUSED', 0);"
}

# Read both signatures before writing anything, so a failure leaves no partial grants.
app_requirement="$(requirement_hex "${APP_PATH}")"
agent_requirement="$(requirement_hex "${SATELLITE_AGENT}")"

grant kTCCServiceScreenCapture "${BUNDLE_ID}" 0 "${app_requirement}"
# Watch mode reads approval prompts and presses their buttons.
grant kTCCServiceAccessibility "${BUNDLE_ID}" 0 "${app_requirement}"
grant kTCCServicePostEvent "${BUNDLE_ID}" 0 "${app_requirement}"
# The smoke-test driver reads JustNow's windows and posts key events.
grant kTCCServiceAccessibility "${SATELLITE_AGENT}" 1 "${agent_requirement}"
grant kTCCServicePostEvent "${SATELLITE_AGENT}" 1 "${agent_requirement}"

# replayd owns the "requesting to bypass the system private window picker" alert. It
# keeps approvals in memory and writes them back on a normal exit, so stop it outright
# on both sides of the edit.
killall -9 replayd 2>/dev/null || true
defaults write "${APPROVALS}" "${BUNDLE_ID}" \
  '<dict><key>kScreenCaptureApprovalLastAlerted</key><date>2099-01-01T00:00:00Z</date><key>kScreenCaptureApprovalLastUsed</key><date>2099-01-01T00:00:00Z</date></dict>'
killall -9 replayd 2>/dev/null || true

# Sparkle's first-run question would sit over the screen being captured.
defaults write "${BUNDLE_ID}" SUEnableAutomaticChecks -bool false

echo "Seeded ${BUNDLE_ID} in this VM: Screen Recording, capture approval, Accessibility, driver Accessibility."
