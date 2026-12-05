#!/bin/bash
# t3-muse cloudflared wrapper:
# 1. Injects `--dns-resolver-addrs 127.0.0.1:53 --protocol http2` after `run`
#    so tunnel bootstrap uses TCP/HTTP2 despite the VM's blocked UDP and
#    refused SRV queries.
# 2. Unsets http_proxy, https_proxy, HTTP_PROXY, HTTPS_PROXY, and ALL_PROXY
#    while intentionally KEEPING lowercase `all_proxy`, so Go sends a proper
#    HTTP CONNECT through the VM egress proxy to the pinned Cloudflare edge
#    IPs (198.41.x:7844). All outbound TCP is transparently intercepted to
#    the egress proxy on Muse's Linux VM — stripping `all_proxy` stalls TLS.
set -euo pipefail

T3_MUSE_DIR="${T3_MUSE_DIR:-/home/hatch/workspace/t3-muse-env}"
echo "$(date -u +%FT%TZ) args: $*" >> "$T3_MUSE_DIR/cloudflared-wrapper.log"

args=()
for a in "$@"; do
  args+=("$a")
  if [[ "$a" == "run" ]]; then
    args+=(--dns-resolver-addrs 127.0.0.1:53 --protocol http2)
  fi
done

exec env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
  "$(dirname "$0")/cloudflared.real" "${args[@]}"
