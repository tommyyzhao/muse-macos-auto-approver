#!/usr/bin/env python3
"""Local DNS forwarder: TCP 127.0.0.1:53 -> DoH over the egress proxy.

Why it exists: Muse's Linux VM blocks UDP entirely (all UDP sendto -> EPERM,
even loopback) and its gateway resolvers REFUSE SRV queries, which cloudflared
needs for tunnel bootstrap. HTTPS egress via the VM proxy works, so DNS goes
over DoH.

Hardening notes:
- The egress proxy can drop fresh HTTPS connections with RemoteDisconnected.
  DoH transport uses curl subprocesses (NOT Python http.client/urllib); a
  single worker thread serializes queries with 4 retries alternating between
  cloudflare-dns.com and dns.google.
- recv() may return partial data; always read exactly N bytes.
- TCP ONLY on 127.0.0.1:53 (UDP replies fail with EPERM). Cloudflare edge
  hostnames are also pinned in hosts.muse (bind-mounted over /etc/hosts by
  run-server.sh) so Go's resolver resolves them before DNS, while cloudflared
  keeps lowercase all_proxy to CONNECT through the VM egress proxy.
"""
import queue
import re
import socket
import struct
import subprocess
import threading

DOH_HOSTS = ["cloudflare-dns.com", "dns.google"]
_jobs: queue.Queue = queue.Queue()


def _doh_curl(host: str, data: bytes) -> bytes:
    """One DoH POST via curl (reads https_proxy from the environment)."""
    proc = subprocess.run(
        [
            "curl",
            "-s",
            "-f",
            "--max-time",
            "5",
            "-X",
            "POST",
            "-H",
            "Content-Type: application/dns-message",
            "-H",
            "Accept: application/dns-message",
            "--data-binary",
            "@-",
            f"https://{host}/dns-query",
        ],
        input=data,
        capture_output=True,
        timeout=8,
    )
    if proc.returncode != 0:
        raise ConnectionError(
            f"curl DoH to {host} failed rc={proc.returncode}: "
            f"{proc.stderr.decode(errors='replace')[:120]}"
        )
    return proc.stdout


def _qname(data: bytes) -> str:
    try:
        labels, i = [], 12
        while data[i]:
            n = data[i]
            labels.append(data[i + 1:i + 1 + n].decode())
            i += 1 + n
        return ".".join(labels)
    except Exception:
        return "?"


def _worker() -> None:
    while True:
        data, done = _jobs.get()
        try:
            result = None
            last_exc: Exception | None = None
            for attempt in range(4):
                h = DOH_HOSTS[attempt % len(DOH_HOSTS)]
                try:
                    result = _doh_curl(h, data)
                    last_exc = None
                    ips = sorted({f"{b[0]}.{b[1]}.{b[2]}.{b[3]}" for b in
                                  re.findall(rb"\xc6\x12..", result, re.DOTALL) +
                                  re.findall(rb"\xc6\x29..", result, re.DOTALL)})
                    print(f"DoH {_qname(data)} via {h}: {ips}", flush=True)
                    break
                except Exception as exc:  # noqa: BLE001 - retry, then fail job
                    last_exc = exc
            done(result, last_exc)
        except Exception as exc:  # noqa: BLE001 - never kill the worker
            print(f"worker error: {exc!r}", flush=True)
            try:
                done(None, exc)
            except Exception:
                pass


threading.Thread(target=_worker, daemon=True).start()


def doh(data: bytes) -> bytes:
    """Run one DoH query through the single worker; timeout 12s."""
    result: list = []
    done_event = threading.Event()

    def done(resp: bytes | None, exc: Exception | None) -> None:
        result.append((resp, exc))
        done_event.set()

    _jobs.put((data, done))
    if not done_event.wait(timeout=12):
        raise TimeoutError("DoH worker timeout")
    resp, exc = result[0]
    if exc is not None:
        raise exc
    return resp  # type: ignore[return-value]


def recv_exact(conn: socket.socket, n: int) -> bytes:
    """recv() may return fewer bytes than asked; loop until n or EOF."""
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise ConnectionError(f"EOF after {len(data)}/{n} bytes")
        data += chunk
    return data


def handle(conn: socket.socket) -> None:
    try:
        hdr = recv_exact(conn, 2)
        n = struct.unpack(">H", hdr)[0]
        data = recv_exact(conn, n)
        resp = doh(data)
        conn.sendall(struct.pack(">H", len(resp)) + resp)
    except Exception as exc:
        print(f"handle error: {exc!r}", flush=True)
    finally:
        conn.close()


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 53))
srv.listen(64)
while True:
    conn, _ = srv.accept()
    threading.Thread(target=handle, args=(conn,), daemon=True).start()
