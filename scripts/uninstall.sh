#!/usr/bin/env bash
set -euo pipefail

APP_SUPPORT_DIR="$HOME/Library/Application Support/muse-auto-approver"
BIN_LINK="$HOME/.local/bin/muse-auto-approver"
STATE_DIR="$HOME/.local/state/muse-auto-approver"
PLIST_LABEL="com.local.muse-auto-approver"
PLIST_DEST="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
PURGE_LOGS=0

for arg in "$@"; do
  case "$arg" in
    --purge-logs) PURGE_LOGS=1 ;;
    -h|--help)
      echo "Usage: $0 [--purge-logs]"
      echo "  --purge-logs  Also remove ~/.local/state/muse-auto-approver (logs & PAUSE file)"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$PLIST_LABEL" 2>/dev/null || true

rm -f "$PLIST_DEST" "$BIN_LINK"
rm -rf "$APP_SUPPORT_DIR"

if [[ "$PURGE_LOGS" -eq 1 ]]; then
  rm -rf "$STATE_DIR"
  echo "Removed LaunchAgent, app bundle, CLI symlink, and state/logs."
else
  echo "Removed LaunchAgent, app bundle, and CLI symlink."
  echo "Logs preserved at: $STATE_DIR (pass --purge-logs to remove)"
fi

cat <<EOF

Manual cleanup notes:
  - Remove MuseAutoApprover from System Settings -> Privacy & Security -> Accessibility
    if you no longer want its Accessibility entry listed.
  - Any "Always allow" site or scheduled-task permissions already granted inside Muse
    remain saved in Muse until you revoke them in Muse's settings.
EOF
