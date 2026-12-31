#!/usr/bin/env python3
"""Turn a probe log (+ optional cashud /status samples) into the #726 numbers.

Reads probes.jsonl from probe.py and, if present, status.jsonl written by
sustained.sh (one cashud /status sample per second). Writes one JSON and one
Markdown report. The definitions below are the contract; they are printed in
every report so nobody has to read this file to trust a number.

Definitions
  resolution R        median interval between probe attempts (s). An outage
                      shorter than R can go unseen; one lost request is
                      indistinguishable from an outage of R.
  gap                 a maximal run of consecutive failed probes. Its length is
                      t(first success after) - t(last success before). A gap
                      that starts or ends the log is marked open_start/open_end.
  downtime_seconds    sum of gap lengths with at least min_failures failures.
                      Reported for min_failures=1 (strict) and 2 (a single
                      lost request does not count).
  expected gaps       the part of a gap that overlaps a window where cashud
                      reported wifi.on_tollgate_ap == false (the fallback
                      watchdog). Everything else is unexpected.
  renewals            cashud's own /status renewals counter: the last value seen.
                      The first purchase is not a renewal.
  verdict             PASS iff renewals >= min_renewals, no unexpected
                      downtime at min_failures=1, the probe log is complete,
                      autopay was never halted and nothing was quarantined.

A failing verdict is a finding, not a bug in this script (ops#726: do not
iterate on a run that shows downtime; report it).
"""
import argparse
import json
import statistics
import sys
from datetime import datetime, timezone


def load_jsonl(path):
    rows = []
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if line:
                try:
                    rows.append(json.loads(line))
                except json.JSONDecodeError:
                    pass  # a torn last line is not a measurement
    return rows


def find_gaps(probes):
    """Maximal runs of failed probes, with the surrounding successes' times."""
    gaps, i, n = [], 0, len(probes)
    while i < n:
        if probes[i]["ok"]:
            i += 1
            continue
        j = i
        while j < n and not probes[j]["ok"]:
            j += 1
        before = probes[i - 1]["t_epoch"] if i > 0 else None
        after = probes[j]["t_epoch"] if j < n else None
        gaps.append({
            "first_fail_i": probes[i]["i"], "n_failures": j - i,
            "start": probes[i]["t_epoch"], "end": probes[j - 1]["t_epoch"],
            "before": before, "after": after,
            "open_start": before is None, "open_end": after is None,
            "seconds": (after if after is not None else probes[j - 1]["t_epoch"])
                       - (before if before is not None else probes[i]["t_epoch"]),
            "errors": sorted({p["err"] or str(p["status"]) for p in probes[i:j]}),
        })
        i = j
    return gaps


def overlap(a0, a1, w0, w1):
    return max(0.0, min(a1, w1) - max(a0, w0))


def summarise(probe_rows, status_rows, min_renewals):
    start = next((r for r in probe_rows if r.get("type") == "start"), None)
    end = next((r for r in reversed(probe_rows) if r.get("type") == "end"), None)
    probes = [r for r in probe_rows if r.get("type") == "probe"]
    probes.sort(key=lambda p: p["i"])
    out = {"definitions": __doc__.split("Definitions", 1)[1].split("\n\n")[0].strip(),
           "generated": datetime.now(timezone.utc).isoformat(timespec="seconds")}
    if start:
        out["probe"] = {"url": start.get("url"), "source": start.get("source"),
                        "interval_requested": start.get("interval")}
    if len(probes) < 2:
        out["verdict"] = "INCONCLUSIVE"
        out["reason"] = "fewer than two probe attempts"
        return out

    dts = [b["t_epoch"] - a["t_epoch"] for a, b in zip(probes, probes[1:])]
    resolution = statistics.median(dts)
    gaps = find_gaps(probes)
    ok_n = sum(1 for p in probes if p["ok"])
    lat = sorted(p["ms"] for p in probes if p["ok"]) or [0.0]

    # windows off the TollGate AP, from the status log (watchdog = expected).
    # Two sources, by venue: sustained.sh samples the gateway's :2121
    # advertisement (`gateway_up`) in every mode; in a Wi-Fi venue cashud's
    # own wifi.on_tollgate_ap (SSID-based) is used when no gateway samples exist.
    off_windows, renewals_seen, renewal_times, halts, quarantined = [], 0, [], 0, 0
    has_gw = any("gateway_up" in s for s in status_rows)
    prev_on, prev_ren, prev_t = None, None, None
    for s in status_rows:
        w = s.get("wifi") or {}
        on = (s.get("gateway_up") if has_gw else None)
        if on is None:
            on = w.get("on_tollgate_ap")
        ren = s.get("renewals")
        if prev_on is True and on is False:
            off_windows.append({"start": prev_t, "end": None})
        if prev_on is False and on is True and off_windows and off_windows[-1]["end"] is None:
            off_windows[-1]["end"] = s["t_epoch"]
        if on is False and not off_windows:
            off_windows.append({"start": s["t_epoch"], "end": None})
        prev_on, prev_t = on, s["t_epoch"]
        if ren is not None:
            if prev_ren is not None and ren > prev_ren:
                renewal_times.append({"t": s["t_epoch"], "renewals": ren})
            renewals_seen = max(renewals_seen, ren)
            prev_ren = ren
        if s.get("autopay_halted"):
            halts += 1
        quarantined = max(quarantined, s.get("quarantined_payments") or 0)
    for w in off_windows:
        if w["end"] is None:
            w["end"] = (status_rows[-1]["t_epoch"] if status_rows else probes[-1]["t_epoch"])
        w["seconds"] = w["end"] - w["start"]

    def dt(min_failures, only_unexpected):
        total = 0.0
        for g in gaps:
            if g["n_failures"] < min_failures:
                continue
            if only_unexpected:
                lo = g["before"] if g["before"] is not None else g["start"]
                hi = g["after"] if g["after"] is not None else g["end"]
                exp = sum(overlap(lo, hi, w["start"], w["end"]) for w in off_windows)
                total += max(0.0, g["seconds"] - exp)
            else:
                total += g["seconds"]
        return round(total, 3)

    out.update({
        "probes": len(probes), "probes_ok": ok_n, "probes_failed": len(probes) - ok_n,
        "resolution_seconds": round(resolution, 3),
        "coverage_seconds": round(probes[-1]["t_epoch"] - probes[0]["t_epoch"], 1),
        "latency_ms": {"p50": round(latency_pct(lat, 0.5), 1), "p99": round(latency_pct(lat, 0.99), 1)},
        "probe_complete": end is not None,
        "gaps": [{"n_failures": g["n_failures"], "seconds": round(g["seconds"], 3),
                  "open_start": g["open_start"], "open_end": g["open_end"],
                  "errors": g["errors"], "first_fail_i": g["first_fail_i"]} for g in gaps],
        "gap_count": len(gaps),
        "max_gap_seconds": round(max((g["seconds"] for g in gaps), default=0.0), 3),
        "downtime_seconds": dt(1, False),
        "downtime_seconds_ge2": dt(2, False),
        "downtime_seconds_expected": round(dt(1, False) - dt(1, True), 3),
        "downtime_seconds_unexpected": dt(1, True),
        "off_ap_windows": [{"seconds": round(w["seconds"], 3)} for w in off_windows],
        "off_ap_source": ("gateway :2121 advertisement" if has_gw else "cashud wifi.on_tollgate_ap"
                          if status_rows else "none"),
        "renewals": renewals_seen,
        "renewal_times": renewal_times,
        "autopay_halted_samples": halts,
        "quarantined_payments_max": quarantined,
        "min_renewals": min_renewals,
    })
    reasons = []
    if not out["probe_complete"]:
        reasons.append("probe log has no end record (probe died or was killed)")
    if renewals_seen < min_renewals:
        reasons.append(f"renewals {renewals_seen} < {min_renewals}")
    if out["downtime_seconds_unexpected"] > 0:
        reasons.append(f"unexpected downtime {out['downtime_seconds_unexpected']} s")
    if halts:
        reasons.append(f"autopay halted in {halts} status samples")
    if quarantined:
        reasons.append(f"{quarantined} payment(s) quarantined")
    out["verdict"] = "PASS" if not reasons else "FAIL"
    out["reasons"] = reasons
    return out


def latency_pct(sorted_ms, q):
    if not sorted_ms:
        return 0.0
    k = min(len(sorted_ms) - 1, max(0, int(round(q * (len(sorted_ms) - 1)))))
    return sorted_ms[k]


def to_markdown(r):
    L = ["# Sustained TollGate run — probe report (#726)", ""]
    L += [f"- **verdict: {r.get('verdict')}**" + (f" — {'; '.join(r['reasons'])}" if r.get("reasons") else ""), ""]
    if r.get("verdict") == "INCONCLUSIVE":
        L += [f"- {r['reason']}", ""]
        return "\n".join(L)
    p = r.get("probe", {})
    L += [
        f"- target `{p.get('url')}` from `{p.get('source')}`; resolution **{r['resolution_seconds']} s** "
        f"(requested {p.get('interval_requested')} s); coverage {r['coverage_seconds']} s; "
        f"{r['probes']} probes, {r['probes_failed']} failed; latency p50 {r['latency_ms']['p50']} ms, p99 {r['latency_ms']['p99']} ms",
        f"- **renewals: {r['renewals']}** (cashud /status counter; minimum {r['min_renewals']})",
        f"- **downtime: {r['downtime_seconds']} s** strict, {r['downtime_seconds_ge2']} s counting only gaps of ≥2 failed probes; "
        f"of which {r['downtime_seconds_expected']} s expected (off the AP: {len(r['off_ap_windows'])} window(s)) and "
        f"**{r['downtime_seconds_unexpected']} s unexpected**; largest gap {r['max_gap_seconds']} s over {r['gap_count']} gap(s)",
        f"- autopay halted samples: {r['autopay_halted_samples']}; quarantined payments: {r['quarantined_payments_max']}; "
        f"probe log complete: {r['probe_complete']}",
        "", "## Definitions", "", "```", r["definitions"].strip(), "```", "",
        "## Gaps", "",
    ]
    if not r["gaps"]:
        L += ["none", ""]
    else:
        L += ["| failures | seconds | open start | open end | errors |", "|---|---|---|---|---|"]
        for g in r["gaps"]:
            L += [f"| {g['n_failures']} | {g['seconds']} | {g['open_start']} | {g['open_end']} | {'; '.join(g['errors'])} |"]
        L += [""]
    return "\n".join(L)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--probes", required=True)
    ap.add_argument("--status", default=None, help="status.jsonl from sustained.sh (optional)")
    ap.add_argument("--min-renewals", type=int, default=13)
    ap.add_argument("--json", required=True)
    ap.add_argument("--md", required=True)
    a = ap.parse_args(argv)
    report = summarise(load_jsonl(a.probes), load_jsonl(a.status) if a.status else [], a.min_renewals)
    with open(a.json, "w") as fh:
        json.dump(report, fh, indent=2)
        fh.write("\n")
    with open(a.md, "w") as fh:
        fh.write(to_markdown(report))
    sys.stdout.write(to_markdown(report))
    return 0 if report.get("verdict") == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
