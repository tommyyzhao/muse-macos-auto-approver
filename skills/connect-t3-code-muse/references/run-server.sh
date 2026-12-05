#!/bin/bash
# Launcher for the Muse T3 environment server. ALWAYS start the server
# through this script (via systemd) — it sets up the DNS workaround
# in a private mount namespace before exec'ing t3, and children
# (cloudflared) inherit it:
#   1. DoH forwarder on TCP 127.0.0.1:53 (Muse's VM blocks UDP and its
#      resolvers REFUSE SRV queries, which cloudflared needs).
#   2. Bind-mount resolv.conf.muse over /etc/resolv.conf
#      (nameserver 127.0.0.1 + options use-vc -> resolvers use TCP).
#   3. Bind-mount hosts.muse over /etc/hosts: pins the Cloudflare
#      Tunnel edge hostnames to working 198.41.x IPs. The VM gateway
#      resolver can return dead 198.18.32.x for these names, and UDP DNS
#      is blocked (all UDP sendto -> EPERM, even loopback). Go's resolver
#      reads /etc/hosts first, before any DNS query.
# Mount namespaces are per-launch: a plain `mount --bind` fails because
# both files are read-only bind mounts, so the server runs in a private
# mount namespace via `unshare -m`.
# cloudflared itself is wrapped (see cloudflared-wrapper.sh) to force
# --protocol http2 and to unset http_proxy/https_proxy/HTTP_PROXY/
# HTTPS_PROXY/ALL_PROXY while keeping lowercase all_proxy, so Go sends a
# proper HTTP CONNECT through the VM egress proxy. All outbound TCP is
# transparently intercepted to that proxy, so no direct dial exists.
set -euo pipefail

T3_MUSE_DIR="${T3_MUSE_DIR:-/home/hatch/workspace/t3-muse-env}"
T3_PORT="${T3_PORT:-3773}"
T3_BIN="${T3_BIN:-$(command -v t3 || echo /home/hatch/.local/bin/t3)}"
export T3_MUSE_DIR T3_PORT T3_BIN

cd "$T3_MUSE_DIR"

# 1. Forwarder alive? (TCP query test)
if ! dig +tcp +short +time=3 +tries=1 A example.com @127.0.0.1 >/dev/null 2>&1; then
  setsid nohup python3 "$T3_MUSE_DIR/doh-forwarder.py" \
    >> "$T3_MUSE_DIR/doh-forwarder.log" 2>&1 < /dev/null &
  sleep 1
fi

# 2+3. Private mount namespace + server (fail loudly if bind-mounts fail).
# shellcheck disable=SC2016
exec unshare -m bash -c '
  set -e
  mount --bind "$T3_MUSE_DIR/resolv.conf.muse" /etc/resolv.conf
  mount --bind "$T3_MUSE_DIR/hosts.muse" /etc/hosts
  grep -q 127.0.0.1 /etc/resolv.conf
  grep -q "region1.v2.argotunnel.com" /etc/hosts
  exec "$T3_BIN" serve \
    --base-dir "$T3_MUSE_DIR/base" \
    --port "$T3_PORT" --no-browser
'
