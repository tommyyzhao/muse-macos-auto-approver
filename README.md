# muse-macos-auto-approver

A lightweight, native macOS Accessibility (`AXUIElement`) background helper that automatically clicks **"Always allow this site"** and **"Always allow for this scheduled task"** prompts in Muse for macOS (`com.meta.endo`) — without raising windows or moving your cursor.

> **Security / Trust Notice**
> By default, this tool automatically grants **all** approval prompts in Muse that offer the exact labels `"Always allow this site"` or `"Always allow for this scheduled task"`. Unrecognized `"Always allow..."` labels (including plain `"Always allow"` on local file/folder prompts) are logged (throttled) and skipped rather than clicked. You can optionally restrict auto-approval to specific hosts/contexts by creating `~/.local/state/muse-auto-approver/allowed-hosts.txt` (one host or substring per line; `#` comments ignored). Every approval is recorded (with `0600` permissions) in `~/.local/state/muse-auto-approver/approvals.log`.

## How It Works

Muse's macOS app renders its chat and approvals UI inside a `WKWebView` (`AXWebArea`), exposing two approval surfaces:

1. **Inline chat cards** — expose a direct `AXButton("Always allow this site")`, clicked via `AXUIElementPerformAction(..., kAXPressAction)`.
2. **Right-hand `Approvals` panel (queued & scheduled tasks)** — expose a Radix `AXPopUpButton("More allow options")`. Because Radix dropdown triggers ignore synthetic `AXPress` clicks in WebKit, `muse-auto-approver` focuses the trigger (`kAXFocusedAttribute`), verifies `kAXFocusedUIElementAttribute` actually points to that trigger, posts a `Return` key event directly to Muse's PID via `CGEvent.postToPid(_:)`, and activates the resulting `AXMenuItem` (`"Always allow this site"` or `"Always allow for this scheduled task"`).
3. **Closed `Approvals` tab** — when a `"Needs approval"` badge is visible while `AXCheckBox("Approvals")` is closed, the helper opens the tab so queued approvals mount and clear.

The daemon combines `NSWorkspace` launch/quit observers, a debounced `AXObserver` (coalescing rapid layout bursts during streaming), and a 1.5-second fallback poll (~10–15 MB RSS, ~0% idle CPU).

## Requirements

- macOS 15+ (matching Muse for macOS's `LSMinimumSystemVersion`)
- Xcode Command Line Tools (`swiftc`): `xcode-select --install`
- Muse for macOS (`com.meta.endo`)

## Quick Install

**One-liner** (downloads the pinned `v1.0.0` source, compiles locally with `swiftc`, and loads the LaunchAgent):

```bash
curl -fsSL https://raw.githubusercontent.com/tommyyzhao/muse-macos-auto-approver/v1.0.0/scripts/install.sh | bash
```

**Or clone and inspect first:**

```bash
git clone https://github.com/tommyyzhao/muse-macos-auto-approver.git
cd muse-macos-auto-approver
./scripts/install.sh
```

> If `~/.local/bin` is not already in your `PATH`, add `export PATH="$HOME/.local/bin:$PATH"` to your `~/.zshrc` (the installer will remind you if needed).

Then grant Accessibility permission once:

1. Open **System Settings → Privacy & Security → Accessibility**
   (shortcut: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"`)
2. Click **`+`**, press **`⌘⇧G`** (since `~/Library` is hidden in Finder), and go to:
   `~/Library/Application Support/muse-auto-approver`
   *(or run `open -R ~/Library/Application\ Support/muse-auto-approver/MuseAutoApprover.app` and drag it into the list)*
3. Select **MuseAutoApprover.app** and toggle it **ON**.

> **Note on ad-hoc signing:** By default, `install.sh` ad-hoc signs the `.app` bundle (`CODESIGN_IDENTITY=-`). If you rebuild later, macOS may require removing (`-`) and re-adding `MuseAutoApprover.app` in Accessibility unless you pass a stable signing identity via `CODESIGN_IDENTITY="Apple Development: ..." ./scripts/install.sh`.

## Usage

### CLI Modes

```bash
# Preview all pending approvals without clicking
muse-auto-approver --dry-run

# Drain currently pending approvals once and exit
muse-auto-approver --once

# Run continuously (used by the LaunchAgent)
muse-auto-approver --daemon
```

> Both `--dry-run` and `--once` exit `2` if Accessibility is not granted and `3` if Muse is not running. Note that interactive CLI runs inherit your **terminal app's** Accessibility permission (macOS responsible-process rules), while the background LaunchAgent uses `MuseAutoApprover.app`'s permission.

### Optional Host Allowlist, Pause / Resume, Stopping, & Logs

```bash
# Optional: restrict auto-approval to specific hosts or contexts (one per line)
cat <<'EOF' > ~/.local/state/muse-auto-approver/allowed-hosts.txt
# Only auto-approve prompts whose card context matches one of these substrings
t3coderelay.com
198.41.
github.com
EOF

# Pause without unloading the LaunchAgent
touch ~/.local/state/muse-auto-approver/PAUSE

# Resume
rm -f ~/.local/state/muse-auto-approver/PAUSE

# Stop the LaunchAgent (KeepAlive is enabled, so use bootout rather than pkill)
launchctl bootout "gui/$(id -u)/com.local.muse-auto-approver"

# Start the LaunchAgent again
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.local.muse-auto-approver.plist

# Tail the audit log of approved prompts (auto-rotates at 5 MB to approvals.log.1)
tail -f ~/.local/state/muse-auto-approver/approvals.log

# Tail daemon diagnostics (auto-rotates on startup at 5 MB)
tail -f ~/.local/state/muse-auto-approver/daemon.log
```

## Agent Skill: Connect T3 Code to Muse

Want to use **Muse** as a linked remote coding agent right inside **T3 Code**? This repository includes a ready-to-use Agent Skill with the complete setup guide and sanitized templates (`systemd` service, `unshare -m` TCP DoH workaround, `cloudflared` wrapper, ACP v1 stdio bridge `agent.mjs` v0.3.0, and non-blocking side-chat dispatcher instructions):

- Skill: [`skills/connect-t3-code-muse/SKILL.md`](skills/connect-t3-code-muse/SKILL.md)
- Templates: [`skills/connect-t3-code-muse/references/`](skills/connect-t3-code-muse/references/)

Install the skill with the Skills CLI (or point your coding agent / Muse directly at the repo):

```bash
npx skills add tommyyzhao/muse-macos-auto-approver
```

## Uninstall

```bash
./scripts/uninstall.sh
# Or also remove logs and state:
./scripts/uninstall.sh --purge-logs
```

After uninstalling:
- You can remove **MuseAutoApprover** from **System Settings → Privacy & Security → Accessibility**.
- Any `"Always allow"` permissions already granted inside Muse remain saved in Muse until revoked in Muse's settings.

## Disclaimer & License

This is an independent open-source utility and is not affiliated with or endorsed by Meta. Muse and Meta are trademarks of their respective owners.

Licensed under the [MIT License](LICENSE).
