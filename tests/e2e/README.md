# tests/e2e — the TollGate harness (real client ↔ real router)

Moved here from `Amperstrand/tollgate-rig` (commit `59d4fe5`, 2026-10-04) by the
tollgate-rig harvest (amperstrand-ops#725, DO-1). 19 of the 20 harness files
are **byte-identical** to the rig's — verified by sha256 at the move — so
everything the rig's `demo-logs/` recorded on 2026-09-30 still describes what
these scripts do. The one exception is `router-upstream.sh`, in two lines: its
`test` cycle used to default to a guest network's SSID and password when run
without arguments; those are now required arguments (`usage:` error, exit 2)
so a third party's WiFi credential does not live in this repo. Nothing here
changes the daemon; these are tests and venue tooling.

What it proved (historical, 2026-09-30, the rig's `demo-logs/20260930-*`): a
real wallet on a laptop pays a real GL.iNet MT3000 running TollGate — join the
AP, `cashud` auto-pays, internet flows through the paid tunnel, the laptop's
WiFi is restored. "13+ auto-renewals, zero downtime" (`hackathon-submission.md`)
is a **log line**, not yet an assertion; ops#726 turns it into one on a
repeatable venue. Until then treat that number as the rig's claim.

## Layout

| path | role |
|---|---|
| `run.sh` | the entrypoint; every mode below. Sources `lib/*.sh` and `cli/unattended.sh` |
| `cli/e2e-payment.sh` | `run.sh e2e`: one pay-through-the-tunnel loop, restores WiFi via a `trap` |
| `cli/demo.sh` | `run.sh demo`: the on-camera demo sequence |
| `cli/unattended.sh` | `run.sh cli`: deploy through the installer API, then verify |
| `lib/*.sh` (12) | access · build · common · creds · device · feed · installer · link · preflight · provision · record · verify |
| `router-upstream.sh` | runs **on the router**: switch the WAN between WiFi STA and USB tether (`upstream wifi\|usb\|status\|test`) |
| `upstream-test.sh` | runs **on the laptop**: detached WiFi↔USB switching cycle, writes `RESULT.json` + `test.log` |
| `wizard_drive.mjs`, `package.json` | `run.sh gui`: Playwright drive of the installer wizard (needs `npm install`) |
| `config.example.json` | the schema of `config.json`; copy and fill in — a filled one is git-ignored, never commit it |

## The venue contract — what the harness expects

Read this before running anything. The scripts are unchanged from the rig and
carry the x280 demo venue's names; a venue that differs needs those names, not
a different harness.

1. **A router running TollGate**, reachable at `router.ip` (default
   `192.168.1.1`) over SSH as root — via `credentials.harnessKey` (installed by
   `run.sh provision`), or a known password, or a fresh reset with no password.
   Tested hardware: GL.iNet MT3000 (OpenWrt, `tollgate-wrt`).
2. **A mint URL the router accepts.** `deploy.mint` in `config.json` is the
   Cashu mint the deployment configures; `run.sh mint <url>` adds one to the
   router's `/etc/tollgate/config.json` `accepted_mints` and restarts
   `tollgate-wrt`. The client wallet must hold proofs of a keyset that mint
   issues, or the loop cannot pay.
3. **A `cashud` socket on the client**: `http://127.0.0.1:3939` (the daemon in
   this repo, `daemon/`). The harness uses `GET /status`, `GET /wifi`,
   `GET /tollgate/session`, `POST /wifi/connect`, `POST /wifi/fallback`,
   `POST /tollgate/pay`. Nothing else is driven directly — payments go through
   the wallet, which is the point.
4. **A TollGate AP the client can see.** `e2e` takes `.tollgates[0].ssid` from
   `cashud wifi`; if no TollGate AP is visible the run stops there.
5. **A fallback connection the scripts name.** After the paid session the
   harness restores the client's previous WiFi with `cashud wifi/fallback`
   and, failing that, `nmcli con up stargate` (`cli/e2e-payment.sh`,
   `cli/demo.sh`); `upstream-test.sh` restores to `w3.hub Guests` by name.
   Both are the x280 venue's networks; `wifi.ssid`/`wifi.psk` in
   `config.json` are the `stargate` credentials. On another venue, name the
   fallback connection accordingly or accept that the restore step is a no-op.
6. **NetworkManager on the client** (`nmcli`), and `wlp59s0` as the WiFi
   interface in one diagnostic path of `cli/e2e-payment.sh` (the portal check,
   line 71).
7. **x280 paths in two scripts.** `upstream-test.sh` writes its evidence under
   `$HOME/src/tollgate-demo/upstream-tests/` and reads the harness key from
   `$HOME/src/tollgate-demo/keys/harness_key`; `run.sh` prepends a `mise` node
   path. Symlink `~/src/tollgate-demo` to this directory to run them as-is.
8. **Tools**: bash, jq, curl, OpenSSH, systemctl (user units for recording),
   and for `gui` mode a Chromium plus `npm install` (Playwright).

Dependencies the harness installs on the router when it provisions: the
TollGate feed packages, and for USB tethering `kmod-usb-net-cdc-ncm` —
modern Android tethering is CDC-NCM, not RNDIS (see `docs/upstream-options.md`).

## Running

```bash
cd tests/e2e
cp config.example.json config.json       # fill in; config.json, keys/, shots*/ are git-ignored
./run.sh                                 # usage
./run.sh preflight                       # fail-fast checks: laptop, router, deployment, payment
./run.sh e2e                             # one pay-through-the-tunnel loop
systemd-run --user --unit=upstream-test --collect bash upstream-test.sh   # detached upstream switch
```

`CONFIG_FILE=<path> ./run.sh …` points the harness at a config elsewhere.
`run.sh provision` mutates the router (installs the harness key, sets the
password, pins the host key) — only on a DUT you own. Acquire the bench place
first when the router is on the lab bench (`~/conwrt-bench/` is the registry).

## Sustained run with a probe (amperstrand-ops#726)

`sustained.sh` turns the rig's "13+ auto-renewals, zero downtime" log line
into two measured numbers. It runs `run.sh e2e` once, joins the TollGate AP
again and **stays**, holds for `--duration` with `probe/probe.py` sampling the
tunnel at 1 Hz and one `cashud /status` sample per second, optionally runs the
fallback watchdog (`--watchdog-at`, `--ap-down`, `--ap-up`), then writes
`report.json` + `report.md` and restores the previous WiFi — also from the
`EXIT` trap, whatever went wrong.

```bash
./sustained.sh --duration 3600 --out /tmp/run-$(date -u +%Y%m%dT%H%M%SZ) --min-renewals 13
# with the watchdog: needs two venue commands that stop and restart the AP
./sustained.sh --duration 3600 --watchdog-at 600 \
  --ap-down 'ssh root@192.168.1.1 "wifi down"' --ap-up 'ssh root@192.168.1.1 "wifi up"'
```

Definitions that the report prints next to every number (see `probe/report.py`):
resolution = the median interval between probes (an outage shorter than one
interval can go unseen; one lost request is indistinguishable from an outage of
one interval); a gap is a maximal run of failed probes, measured from the last
success to the next; `downtime_seconds` sums gaps of ≥1 failure, a second
figure counts only ≥2; gaps inside a window where `cashud` reported
`wifi.on_tollgate_ap == false` are *expected* (the watchdog), the rest
*unexpected*; `renewals` is cashud's own `/status` counter, and the first
purchase is not a renewal. **Verdict PASS** iff renewals ≥ the minimum, no
unexpected downtime, the probe log is complete, autopay was never halted and
nothing was quarantined. A FAIL is the finding — report it, do not iterate on
the run (ops#726).

`probe/test_report.py` is the offline self-test (synthetic logs, no network):
`python3 -m unittest tests/e2e/probe/test_report.py`. On the venue, `cashud`
is configured by environment, not flags: `CASHUD_WIFI=1 CASHUD_AUTOPAY=1
CASHUD_MINT=<the venue mint's URL> cashud` (plus `CASHUD_LISTEN`, default
`127.0.0.1:3939`) — the way `deploy/omarchy-cashud.service` does it. The bare
binary comes up with `autopay=false wifi_enabled=false` and the public default
mint, and then nothing in this section can happen.

## Provenance and what stayed in the rig

`Amperstrand/tollgate-rig` keeps the record (archived at the end of the same
harvest, ops#725 DO-6): `demo-logs/`
(the 2026-09-30 runs), `upstream-tests/` (the 2026-10-01 switch evidence),
the demo videos and `bin/` (built installers), `hackathon-submission.md`, and
the sign-off package that became `profile/templates/upstream-pr-signoff.md` in
`Amperstrand/project-context`. The server-side record for the same DUT family
is `conwrt-bench/docs/handoff-tollgate-validation-20261123.md`.
`tests/ad_validate.py` in this repo was already identical to the rig's; the
rig's `docs/upstream-options.md` was the older copy and was not taken.
