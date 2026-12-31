#!/usr/bin/env python3
"""Continuous probe through the paid TollGate tunnel (amperstrand-ops#726).

One HTTP request every --interval seconds, from the client's address on the
TollGate AP, so a request can only leave through the paid tunnel. Every
attempt is written as one JSON line; nothing is summarised here, report.py
does that from the log.

Resolution is the interval (default 1 s). An outage shorter than one
interval can go unseen, and one lost request is indistinguishable from an
outage of one interval: report.py states this next to every number.
Stdlib only (Python 3.8+); no third-party code sits between the probe and
the measurement.
"""
import argparse
import http.client
import json
import signal
import socket
import sys
import time
from datetime import datetime, timezone
from urllib.parse import urlparse

STOP = False


def _on_term(signum, frame):
    global STOP
    STOP = True


def now_iso():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def source_ip_for_default_route():
    """The source address the kernel would pick for the default route.

    Connects a UDP socket (no packet leaves) to a TEST-NET-3 address so the
    routing decision is made without touching the network.
    """
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("203.0.113.1", 9))
        return s.getsockname()[0]
    except OSError:
        return None
    finally:
        s.close()


def attempt(host, port, path, source, timeout):
    conn = http.client.HTTPConnection(
        host, port, timeout=timeout, source_address=(source, 0) if source else None
    )
    t0 = time.time()
    status, err = None, None
    try:
        conn.request("HEAD", path, headers={"User-Agent": "nutbar-e2e-probe/1"})
        resp = conn.getresponse()
        status = resp.status
        resp.read()
    except (OSError, http.client.HTTPException) as e:  # timeouts are OSError
        err = type(e).__name__ + ": " + str(e)[:80]
    finally:
        conn.close()
    return (time.time() - t0) * 1000.0, status, err


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--out", required=True, help="JSONL log of attempts")
    ap.add_argument("--url", default="http://example.com/",
                    help="target through the tunnel (default %(default)s)")
    ap.add_argument("--interval", type=float, default=1.0,
                    help="seconds between attempts = the resolution (default %(default)s)")
    ap.add_argument("--source-ip", default=None,
                    help="bind to this address (the client's IP on the AP); "
                         "default: the default route's source address")
    ap.add_argument("--timeout", type=float, default=2.0)
    ap.add_argument("--duration", type=float, default=0,
                    help="stop after this many seconds (0 = until SIGTERM/SIGINT)")
    ap.add_argument("--ok-min", type=int, default=200, help="lowest HTTP status that counts as ok")
    ap.add_argument("--ok-max", type=int, default=399, help="highest HTTP status that counts as ok")
    a = ap.parse_args(argv)

    u = urlparse(a.url)
    host, port = u.hostname, u.port or (443 if u.scheme == "https" else 80)
    path = (u.path or "/") + (("?" + u.query) if u.query else "")
    source = a.source_ip or source_ip_for_default_route()

    signal.signal(signal.SIGTERM, _on_term)
    signal.signal(signal.SIGINT, _on_term)

    t_start = time.time()
    n = 0
    with open(a.out, "a", buffering=1) as fh:
        fh.write(json.dumps({"type": "start", "t": now_iso(), "t_epoch": t_start,
                             "url": a.url, "source": source, "interval": a.interval,
                             "timeout": a.timeout, "ok": [a.ok_min, a.ok_max]}) + "\n")
        while not STOP:
            if a.duration and time.time() - t_start >= a.duration:
                break
            ms, status, err = attempt(host, port, path, source, a.timeout)
            ok = status is not None and a.ok_min <= status <= a.ok_max
            fh.write(json.dumps({"type": "probe", "i": n, "t": now_iso(),
                                 "t_epoch": time.time(), "ok": ok, "ms": round(ms, 1),
                                 "status": status, "err": err, "src": source}) + "\n")
            n += 1
            # sleep the remainder of the interval, never longer (probe latency counts)
            time.sleep(max(0.0, a.interval - ms / 1000.0))
        fh.write(json.dumps({"type": "end", "t": now_iso(), "t_epoch": time.time(),
                             "probes": n, "seconds": round(time.time() - t_start, 3)}) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
