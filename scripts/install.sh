#!/usr/bin/env bash
set -euo pipefail

REPO_SLUG="tommyyzhao/muse-macos-auto-approver"
INSTALL_REF="${MUSE_AUTO_APPROVER_REF:-v1.0.0}"

APP_SUPPORT_DIR="$HOME/Library/Application Support/muse-auto-approver"
APP_BUNDLE="$APP_SUPPORT_DIR/MuseAutoApprover.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/MuseAutoApprover"
BIN_DIR="$HOME/.local/bin"
STATE_DIR="$HOME/.local/state/muse-auto-approver"
DAEMON_LOG="$STATE_DIR/daemon.log"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_LABEL="com.local.muse-auto-approver"
PLIST_DEST="$LAUNCH_AGENTS_DIR/$PLIST_LABEL.plist"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
LOAD_AGENT=1

for arg in "$@"; do
  case "$arg" in
    --no-load) LOAD_AGENT=0 ;;
    -h|--help)
      echo "Usage: install.sh [--no-load]"
      echo "  --no-load                 Build and install files without loading the LaunchAgent"
      echo "  CODESIGN_IDENTITY=...     Optional signing identity (default: '-' ad-hoc)"
      echo "  MUSE_AUTO_APPROVER_REF=.. Git tag/branch when piped via curl (default: v1.0.0)"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: swiftc not found. Install Xcode Command Line Tools: xcode-select --install" >&2
  exit 1
fi

FETCH_TMP_DIR=""
PLIST_TMP=""
cleanup() {
  if [[ -n "$PLIST_TMP" ]]; then
    rm -f "$PLIST_TMP"
  fi
  if [[ -n "$FETCH_TMP_DIR" ]]; then
    rm -rf "$FETCH_TMP_DIR"
  fi
}
trap cleanup EXIT

SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
REPO_ROOT=""
if [[ -n "$SCRIPT_SOURCE" && -f "$SCRIPT_SOURCE" ]]; then
  CANDIDATE_ROOT="$(cd "$(dirname "$SCRIPT_SOURCE")/.." && pwd)"
  if [[ -f "$CANDIDATE_ROOT/src/main.swift" && -f "$CANDIDATE_ROOT/packaging/Info.plist" ]]; then
    REPO_ROOT="$CANDIDATE_ROOT"
  fi
fi

if [[ -z "$REPO_ROOT" ]]; then
  FETCH_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/muse-auto-approver-src.XXXXXX")"
  TARBALL_URL="https://github.com/$REPO_SLUG/archive/$INSTALL_REF.tar.gz"
  echo "Downloading $REPO_SLUG ($INSTALL_REF)..."
  curl -fsSL "$TARBALL_URL" | tar -xz --strip-components=1 -C "$FETCH_TMP_DIR"
  REPO_ROOT="$FETCH_TMP_DIR"
fi

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$BIN_DIR" "$STATE_DIR" "$LAUNCH_AGENTS_DIR"
chmod 700 "$STATE_DIR"

echo "Compiling MuseAutoApprover..."
swiftc -O -o "$APP_BINARY" "$REPO_ROOT/src/main.swift"
cp "$REPO_ROOT/packaging/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

echo "Signing $APP_BUNDLE (identity: $CODESIGN_IDENTITY)..."
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$PLIST_LABEL" "$APP_BUNDLE"
codesign --verify --strict "$APP_BUNDLE"

ln -sf "$APP_BINARY" "$BIN_DIR/muse-auto-approver"

# Render LaunchAgent plist safely via plutil (safe for any $HOME characters) and move atomically
PLIST_TMP="$(mktemp "$LAUNCH_AGENTS_DIR/.${PLIST_LABEL}.XXXXXX")"
cp "$REPO_ROOT/packaging/com.local.muse-auto-approver.plist.template" "$PLIST_TMP"
plutil -replace ProgramArguments.0 -string "$APP_BINARY" "$PLIST_TMP"
plutil -replace StandardOutPath -string "$DAEMON_LOG" "$PLIST_TMP"
plutil -replace StandardErrorPath -string "$DAEMON_LOG" "$PLIST_TMP"
plutil -lint "$PLIST_TMP" >/dev/null
mv -f "$PLIST_TMP" "$PLIST_DEST"
PLIST_TMP=""

if [[ "$LOAD_AGENT" -eq 1 ]]; then
  UID_NUM="$(id -u)"
  launchctl bootout "gui/$UID_NUM/$PLIST_LABEL" 2>/dev/null || true
  bootstrapped=0
  for attempt in 1 2 3; do
    if launchctl bootstrap "gui/$UID_NUM" "$PLIST_DEST" 2>/dev/null; then
      bootstrapped=1
      break
    fi
    if [[ "$attempt" -lt 3 ]]; then
      sleep 0.3
    fi
  done
  if [[ "$bootstrapped" -ne 1 ]]; then
    launchctl bootstrap "gui/$UID_NUM" "$PLIST_DEST"
  fi
  echo "LaunchAgent loaded ($PLIST_LABEL)."
fi

cat <<EOF

Installed:
  App bundle:   $APP_BUNDLE
  CLI symlink:  $BIN_DIR/muse-auto-approver
  LaunchAgent:  $PLIST_DEST
  Logs:         $STATE_DIR/approvals.log (audit), $DAEMON_LOG (daemon)

Next step (first install or after ad-hoc rebuild):
  1. Open System Settings -> Privacy & Security -> Accessibility
     (shortcut: open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
  2. Click '+' and press Cmd+Shift+G to go to:
     "$APP_SUPPORT_DIR"
     (or run: open -R "$APP_BUNDLE" and drag MuseAutoApprover.app into the list)
  3. Select MuseAutoApprover.app and toggle it ON.
EOF

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *)
    echo ""
    echo "Note: $BIN_DIR is not in your PATH. Add this to ~/.zshrc to run 'muse-auto-approver' directly:"
    echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    ;;
esac
