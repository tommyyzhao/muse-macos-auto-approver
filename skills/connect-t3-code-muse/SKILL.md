---
name: connect-t3-code-muse
description: Connect Meta's Muse (running inside its Linux VM with Muse for macOS on the host) to T3 Code as a linked remote coding environment using an ACP v1 stdio file bridge, systemd + unshare -m TCP DoH + HTTP/2 cloudflared tunnel, a non-blocking side-chat dispatcher, and muse-macos-auto-approver for unattended macOS egress approvals. Use when setting up, repairing, or verifying a T3 Code ↔ Muse connection.
---

# Connect T3 Code to Muse

Wire up Meta's **Muse** (Linux VM + Muse for macOS) as a first-class linked remote environment in **T3 Code** so you can delegate coding threads straight from T3 Code into Muse side chats and receive replies back unattended.

> **Split execution model:** Steps 1–6 run **inside Muse's Linux VM** (via a Muse chat or shell). Step 7 runs **on the host Mac** (`muse-macos-auto-approver`). Step 5's one-time T3 Connect pairing requires a human to approve the device code in a browser.

## Architecture Overview

```text
[T3 Code on macOS]
   │  delegate_task / remote thread (provider: muse-bridge, model: muse-side-chat)
   ▼  T3 Connect relay ↔ cloudflared (--protocol http2)
[Muse Linux VM]
   ├── systemd: t3-muse-env.service (Restart=always, escapes ~2m cron cgroup reaping)
   │     └── run-server.sh (unshare -m private mount ns + TCP DoH :53 + pinned hosts.muse)
   │           ├── t3 serve :3773 (control plane via https_proxy)
   │           ├── cloudflared --protocol http2 (CONNECT via lowercase all_proxy → edge 198.41.x:7844)
   │           └── local ACP v1 stdio ↔ bridge/agent.mjs (v0.3.0)
   │                 ├── extracts <user_request> → .request
   │                 ├── writes inbox/<sessionId>__<n>__<epochMs>.json (0600, tmp+rename)
   │                 └── polls outbox/<turnId>.json every 1s → streams reply → archives inbox/done/
   ├── 2-min Muse scheduled wake → Dispatcher chat (non-blocking, cap 3 via claims/<turnId>.lock)
   └── Dedicated per-session Muse Side Chats (write outbox/<turnId>.json atomically when done)
   │
   ▼  Outbound VM egress prompts in Muse.app (edge IPs, argotunnel, relay, DoH)
[macOS Host: Muse.app + muse-macos-auto-approver]
   └── Native Swift AXUIElement LaunchAgent (~12 MB RSS, strict button allowlist)
```

## Critical Constraints (Read Before Changing Anything)

1. **No direct outbound dial exists in Muse's Linux VM.** All outbound TCP is transparently intercepted by the VM egress proxy, and all UDP `sendto` calls fail with `EPERM` (even loopback).
   - `t3 serve` needs `https_proxy` / `http_proxy` injected into the `systemd` manager via `systemctl set-environment` — **never** write credentialed proxy URLs into unit files or workspace files.
   - `cloudflared` must **keep lowercase `all_proxy`** while unsetting `http_proxy`, `https_proxy`, `HTTP_PROXY`, `HTTPS_PROXY`, and `ALL_PROXY`. Stripping `all_proxy` causes `cloudflared` to dial "directly", which the VM still intercepts to the proxy without an HTTP `CONNECT`, stalling TLS handshakes.
2. **Never launch `t3 serve` or `doh-forwarder.py` from a Muse cron/agent turn.** Muse reaps every process tree launched from an agent or scheduled run within ~2 minutes (even `setsid`-detached children). Only the `systemd` service (`t3-muse-env.service`) survives.
3. **Never write secrets to disk.** Proxy URLs stay in the systemd manager environment; T3 Connect pairing uses the device-code flow completed by the user.

## Reference Templates

All ready-to-deploy templates live in `references/` alongside this skill:

| Template | VM Destination | Purpose |
|---|---|---|
| `references/agent.mjs` | `~/workspace/t3-muse-env/bridge/agent.mjs` | ACP v1 stdio bridge (v0.3.0) |
| `references/DISPATCHER-INSTRUCTIONS.md` | `~/workspace/t3-muse-env/DISPATCHER-INSTRUCTIONS.md` | Non-blocking cap-3 dispatcher prompt |
| `references/doh-forwarder.py` | `~/workspace/t3-muse-env/doh-forwarder.py` | TCP `127.0.0.1:53` → DoH via `curl` |
| `references/run-server.sh` | `~/workspace/t3-muse-env/run-server.sh` | `unshare -m` private mount ns launcher |
| `references/t3-muse-env.service` | `~/workspace/t3-muse-env/systemd/t3-muse-env.service` (and `/etc/systemd/system/`) | Durable `systemd` unit |
| `references/cloudflared-wrapper.sh` | `<base>/tools/cloudflared/<ver>/linux-x64/cloudflared` | Keeps `all_proxy`, forces `--protocol http2` |
| `references/resolv.conf.muse` | `~/workspace/t3-muse-env/resolv.conf.muse` | Forces TCP DNS (`options use-vc`) to `127.0.0.1` |
| `references/settings-provider-snippet.json` | Merge into `~/workspace/t3-muse-env/base/userdata/settings.json` | Registers `muse-bridge` (`acpRegistry`) |

---

## Step-by-Step Setup Procedure

### Step 1 — Install T3 CLI & Workspace Layout (Inside Muse Linux VM)

1. Confirm `node` (>= 20), `python3`, `curl`, `dig`, `unshare`, and `systemctl` exist inside the VM.
2. Install the T3 Code CLI/runtime if not already installed, and locate the exact `t3` binary path (typically `~/.local/bin/t3` or `~/.t3/runtime/versions/<ver>/t3`).
3. Create the durable workspace layout:
   ```bash
   T3_MUSE_DIR="$HOME/workspace/t3-muse-env"
   mkdir -p "$T3_MUSE_DIR"/{bridge,systemd,base/userdata}
   ```
4. Copy `references/agent.mjs`, `references/doh-forwarder.py`, `references/run-server.sh`, `references/resolv.conf.muse`, `references/DISPATCHER-INSTRUCTIONS.md`, and `references/t3-muse-env.service` into their destinations above, and `chmod +x` `agent.mjs`, `doh-forwarder.py`, and `run-server.sh`.

### Step 2 — Build `hosts.muse` & Verify Live Cloudflare Edge IPs (Inside VM)

Muse's VM gateway resolver refuses `SRV` records and can return unreachable `198.18.32.x` addresses for Cloudflare Tunnel edge hostnames. Go's resolver checks `/etc/hosts` first, so we pin working Cloudflare edge IPs inside a private copy of `/etc/hosts`:

```bash
T3_MUSE_DIR="$HOME/workspace/t3-muse-env"
cp /etc/hosts "$T3_MUSE_DIR/hosts.muse"

# Verify live edge IPs via DoH before pinning (fallback defaults shown if DoH returns 198.41.x):
curl -fsS -H 'accept: application/dns-json' 'https://cloudflare-dns.com/dns-query?name=region1.v2.argotunnel.com&type=A'
curl -fsS -H 'accept: application/dns-json' 'https://cloudflare-dns.com/dns-query?name=region2.v2.argotunnel.com&type=A'

cat <<'EOF' >> "$T3_MUSE_DIR/hosts.muse"

# Cloudflare Tunnel edge IPs (pinned for Go resolver inside unshare -m)
198.41.192.27 region1.v2.argotunnel.com
198.41.200.113 region2.v2.argotunnel.com
EOF
```

*(If the DoH query returns different `198.41.x` IPs, substitute those in `hosts.muse` and update the sanity `grep` in `run-server.sh`.)*

### Step 3 — Register `muse-bridge` in T3 Server Settings (Inside VM)

Merge `references/settings-provider-snippet.json` into `$T3_MUSE_DIR/base/userdata/settings.json` (preserving any existing keys), updating `commandArgs[0]` to the absolute path of `bridge/agent.mjs` and ensuring `"linkedEnvironmentsEnabled": true`.

Verify `bridge/agent.mjs` parses and answers `initialize` cleanly:

```bash
printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}\n' \
  | node "$T3_MUSE_DIR/bridge/agent.mjs"
```

Expected: a JSON-RPC result with `"protocolVersion": 1` and `"agentInfo": {"name": "muse-bridge", ..., "version": "0.3.0"}`.

### Step 4 — Install `systemd` Service & Inject Proxy Environment (Inside VM)

1. Update `WorkingDirectory` and `ExecStart` in `systemd/t3-muse-env.service` if `$T3_MUSE_DIR` differs from `/home/hatch/workspace/t3-muse-env`, and update `T3_BIN` in `run-server.sh` if needed.
2. Install the unit and pass the shell's ambient egress proxy variables into the `systemd` manager (never into any file on disk):
   ```bash
   cp "$T3_MUSE_DIR/systemd/t3-muse-env.service" /etc/systemd/system/t3-muse-env.service
   systemctl daemon-reload
   systemctl enable t3-muse-env.service
   systemctl set-environment \
     http_proxy="$http_proxy" https_proxy="$https_proxy" \
     HTTP_PROXY="$HTTP_PROXY" HTTPS_PROXY="$HTTPS_PROXY" \
     ALL_PROXY="$ALL_PROXY" all_proxy="$all_proxy"
   systemctl restart t3-muse-env.service
   ```
3. Verify the local server responds and DoH works over TCP:
   ```bash
   systemctl is-active t3-muse-env.service
   curl -fsS http://127.0.0.1:3773/.well-known/t3/environment
   dig +tcp +short +time=3 +tries=1 A example.com @127.0.0.1
   ```

### Step 5 — Pair With T3 Connect & Wrap `cloudflared` (Human + VM)

1. Run the one-time T3 Connect pairing command on the VM (prints a sign-in link + 10-minute device code for the human to approve on any device signed into the same T3 Connect account):
   ```bash
   export PATH="$HOME/.local/bin:$PATH"
   t3 up --connect --base-dir "$T3_MUSE_DIR/base"
   ```
   *(If the account requires new-device approval, approve with `t3 auth connect-device approve <code>` from an existing device.)*
2. Once `t3` downloads its managed `cloudflared` binary under `$T3_MUSE_DIR/base/tools/cloudflared/<ver>/linux-x64/cloudflared`, wrap it once so it keeps lowercase `all_proxy` and forces `--protocol http2`:
   ```bash
   CF_BIN=$(find "$T3_MUSE_DIR/base/tools/cloudflared" -name cloudflared -type f | head -n 1)
   if [ -n "$CF_BIN" ] && [ ! -f "${CF_BIN}.real" ]; then
     mv "$CF_BIN" "${CF_BIN}.real"
     cp /path/to/references/cloudflared-wrapper.sh "$CF_BIN"
     chmod +x "$CF_BIN"
     systemctl restart t3-muse-env.service
   fi
   ```
3. Confirm the tunnel registers cleanly over `http2`:
   ```bash
   t3 connect status --base-dir "$T3_MUSE_DIR/base"
   grep -E "Registered tunnel connection|protocol=http2" "$T3_MUSE_DIR/base/userdata/logs/relay-client.ndjson" | tail -n 5
   ```
4. On your Mac in **T3 Code**, enable **Settings → Labs → Linked environments** and verify the Muse VM appears as connected with provider `muse-bridge` / model `muse-side-chat` (`Muse Spark (side chat)`).

### Step 6 — Create the Muse Dispatcher Chat & 2-Minute Scheduled Wake

1. Create a dedicated chat in **Muse** named `T3 dispatcher`.
2. Send the contents of `references/DISPATCHER-INSTRUCTIONS.md` (with `<DISPATCHER_CHAT_ID>` and paths filled in) as its operating instructions.
3. Create a Muse scheduled task (`T3 Dispatcher Wake`) that sends `"T3 dispatcher wake"` to that dispatcher chat every **2 minutes**.
   - The dispatcher drains `inbox/*.json` first, claims up to 3 concurrent turns (`claims/<turnId>.lock`), maps each `sessionId` to its own Muse side chat via `dispatcher-map.json`, and returns immediately without blocking.
   - Each side chat runs the task directly inside the VM and writes `bridge/outbox/<turnId>.json` atomically (`tmp file + rename`) as soon as it finishes; `agent.mjs` picks it up within 1 second.

### Step 7 — Install `muse-macos-auto-approver` on macOS (Unattended Egress)

VM-local file, Git, and shell work inside Muse's Linux VM requires zero macOS approval popups, but outbound VM egress (Cloudflare edge `198.41.x`, `region1/2.v2.argotunnel.com`, `*.t3coderelay.com`, `cloudflare-dns.com`, and `T3 Dispatcher Wake`) triggers `"Always allow this site"` / `"Always allow for this scheduled task"` dialogs in `Muse.app`.

Install the macOS helper from this repository:

```bash
curl -fsSL https://raw.githubusercontent.com/tommyyzhao/muse-macos-auto-approver/v1.0.0/scripts/install.sh | bash
```

Grant Accessibility permission once to `~/Library/Application Support/muse-auto-approver/MuseAutoApprover.app` in **System Settings → Privacy & Security → Accessibility**.

Optionally restrict auto-approval to only the T3 ↔ Muse hosts:

```bash
cat <<'EOF' > ~/.local/state/muse-auto-approver/allowed-hosts.txt
t3coderelay.com
argotunnel.com
198.41.
cloudflare-dns.com
dns.google
T3 Dispatcher Wake
EOF
```

---

## End-to-End Verification Checklist

1. **Local VM health:** `systemctl is-active t3-muse-env.service` prints `active`; `curl -fsS http://127.0.0.1:3773/.well-known/t3/environment` returns JSON with your environment label.
2. **Tunnel health:** `relay-client.ndjson` shows `protocol=http2` registrations to `198.41.x`.
3. **macOS helper health:** `muse-auto-approver --dry-run` exits `0` (not `2` for missing Accessibility or `3` for Muse not running).
4. **Live T3 delegation:** Start or delegate a task from T3 Code targeting your linked Muse environment (`muse-bridge` / `muse-side-chat`). Confirm:
   - `bridge/inbox/<sessionId>__1__<ms>.json` is created (`0600`)
   - Dispatcher claims `claims/<turnId>.lock` and opens a side chat
   - Side chat writes `bridge/outbox/<turnId>.json` atomically
   - `agent.mjs` streams the reply back to T3 Code and moves the inbox file to `bridge/inbox/done/`

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `t3 serve` dies after ~2 minutes | Started from an agent/cron shell instead of `systemd` | Start exclusively via `systemctl restart t3-muse-env.service` |
| Public URL returns `530`, no relay client spawned | `systemd` manager lacks egress proxy vars | Re-run `systemctl set-environment ...` from a shell that has proxy vars, then restart the service |
| `cloudflared` TLS handshake stalls or resets to proxy | `all_proxy` was stripped by wrapper | Ensure wrapper keeps lowercase `all_proxy` (only unsets `http_proxy`, `https_proxy`, `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`) |
| `cloudflared` cannot resolve `region1/2.v2.argotunnel.com` | Missing `unshare -m` bind-mounts or stale edge IPs | Verify `run-server.sh` runs under `unshare -m` and re-query edge IPs via DoH |
| `/etc/systemd/system/t3-muse-env.service` disappeared | VM image recycled (`/etc` is ephemeral) | Dispatcher watchdog (or manual copy) restores it from `~/workspace/t3-muse-env/systemd/t3-muse-env.service` |
| Turn hangs >2 minutes with pending approval in `Muse.app` | `MuseAutoApprover.app` lacks Accessibility grant or host blocked by `allowed-hosts.txt` | Check `~/.local/state/muse-auto-approver/daemon.log` and `approvals.log` |
