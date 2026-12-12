#!/usr/bin/env python3
"""netdash central server -- Python 3 standard library only.

Routes:
  POST /api/ingest        collector push (JSON, X-Netdash-Token header)
  GET  /api/overview      all hosts, latest sample + rolled-up status
  GET  /api/host/<name>   one host: latest + recent history, with its service checks
  GET  /api/events        the state-change log, filtered by host, kind and since
  GET  /api/ups           every configured UPS, read over NUT
  GET  /api/ups/<id>      one UPS: current reading, history and its events
  GET  /                  dashboard UI
"""

import json
import os
import random
import re
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import db  # noqa: E402
import eol  # noqa: E402
import hubitat  # noqa: E402
import nut  # noqa: E402
import reach  # noqa: E402
import services  # noqa: E402
import manifest  # noqa: E402
import truenas  # noqa: E402
import unifi  # noqa: E402
import zfs  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")

CFG = {}
CONN = None

# /api/host/<name>/ack keeps meaning patches, so links and muscle memory from
# before end-of-life became acknowledgeable still work.
_ACK_PATH = re.compile(r"^/api/host/([^/]+)/(?:(patches|eol)/)?(ack|unack)$")
_FORGET_PATH = re.compile(r"^/api/host/([^/]+)/forget$")


# Defaults for keys added after the first release. deploy.sh never overwrites an
# existing /etc/netdash/server.json -- that is the point of it -- so an upgraded
# server reads a config written before these keys existed, and a bare
# CFG["patch_stale_hours"] would KeyError on every request.
DEFAULTS = {
    # Per-host settings, keyed by the hostname the collector reports. Each entry
    # may carry "thresholds" and/or "stale_after_seconds"; anything absent falls
    # back to the global value.
    "hosts": {},
    # Whether a host's OS is still supported upstream, from endoflife.date.
    # Sends nothing about the fleet: it fetches public product files and matches
    # locally. Set "enabled": false to make no outbound request at all.
    "eol": {"enabled": True, "refresh_hours": 24, "warn_days": 30, "overrides": {},
            "extended_support": []},
    # Downsampled history kept long after the raw samples are gone. 400 days so
    # "this time last year" is always answerable, not just sometimes.
    # keep_event_days null means events are never pruned: they are a few
    # thousand rows a year and they are the only record that an outage happened.
    "history": {
        "enabled": True,
        "keep_rollup_days": 400,
        "keep_event_days": None,
        "roll_seconds": 900,
    },
    # How old a patch check may be before the dashboard stops believing it.
    # Two days: the checks run daily, so this tolerates one missed run before
    # the badge drops to "unknown".
    "patch_stale_hours": 48,
    # Turning "we have not heard from it" into "it is down". See the block
    # comment above reach_state for why this exists at all.
    "reachability": {
        "enabled": True,
        # Tried in order until one answers; any single success means up. ICMP
        # for hosts that drop connections, a TCP port for hosts that drop ICMP.
        # 22 is the pragmatic choice: a refusal counts as alive, so it works
        # even where nothing is listening on it.
        "checks": ["icmp", "tcp:22"],
        "interval_seconds": 30,
        "timeout_seconds": 2,
        # One dropped packet is not an outage.
        "failures_before_down": 2,
        # The backstop for when probing cannot reach a verdict at all -- no
        # route to that subnet, no ping binary, a host that answers nothing by
        # design. A host expected to be up and silent for this long is down
        # whether or not anything confirmed it. null disables this path and
        # leaves the probe as the only route to red.
        "down_after_seconds": 900,
    },
}


def load_config(path):
    with open(path) as f:
        cfg = json.load(f)
    for k, v in DEFAULTS.items():
        cfg.setdefault(k, v)
    return cfg


# ---------- status logic ----------

def host_cfg(host):
    return (CFG.get("hosts") or {}).get(host) or {}


# Virtualisation answers that mean "shares the host's kernel" rather than "runs
# a kernel of its own": systemd-detect-virt's container names, plus "jail",
# which the FreeBSD collector reports from security.jail.jailed. A container is
# neither bare metal nor a VM, and filing it under either would be a guess the
# tabs exist to avoid.
CONTAINER_VIRTS = frozenset({
    "jail", "lxc", "lxc-libvirt", "systemd-nspawn", "docker", "podman", "rkt",
    "openvz", "wsl", "proot", "pouch", "container-other",
})


def thresholds_for(host):
    """Global thresholds with any per-host override merged over the top.

    Merged per metric AND per level, so an override can say just
    {"mem": {"warn": 92}} and still inherit crit from the global block. Making
    it replace the whole metric would mean restating numbers you did not want
    to change, which is how a fleet's thresholds quietly drift apart.
    """
    base = CFG["thresholds"]
    ov = host_cfg(host).get("thresholds") or {}
    if not ov:
        return base
    out = {}
    for metric, levels in base.items():
        merged = dict(levels)
        merged.update(ov.get(metric) or {})
        out[metric] = merged
    return out


def stale_after_for(host):
    ov = host_cfg(host).get("stale_after_seconds")
    return int(ov if ov is not None else CFG["stale_after_seconds"])


def expect_up_for(host):
    """Is this host supposed to be reporting at all times?

    Servers are; a laptop that is closed for the night is not, and the whole
    down/stale distinction is meaningless for it. Default true because that is
    what a fleet mostly is, and because the failure mode of the wrong default
    matters: a laptop wrongly marked down is a nuisance you fix with one config
    line, a locked server wrongly left grey is the bug this exists to fix.
    """
    ov = host_cfg(host).get("expect_up")
    return True if ov is None else bool(ov)


def reach_cfg():
    """Read defensively, like host_cfg and the truenas block above it.

    load_config fills this in from DEFAULTS, so a real server always has it --
    but subscripting it directly turns any caller holding a hand-built CFG into
    a KeyError, which is the exact failure DEFAULTS exists to prevent one step
    further out.
    """
    return CFG.get("reachability") or {}


def down_after_for(host):
    ov = host_cfg(host).get("down_after_seconds")
    if ov is None:
        ov = reach_cfg().get("down_after_seconds")
    return None if ov is None else int(ov)


# ---------- reachability ----------
#
# Push-only monitoring has one blind spot, and it is the outage you most need
# to see: nothing arrives from a host whose kernel has stopped scheduling, and
# nothing arrives from a host whose collector was never installed properly.
# Both land in the same silence, so both used to read as the same muted "Stale"
# -- the colour you learn to ignore. A hard-locked VM sat there in grey.
#
# The fix is to stop treating silence as one state. A host that is expected to
# report and has gone quiet is *already* a problem (amber), and it becomes an
# outage (red) once something confirms it: either a probe that got a clean
# no-answer, or an absence long enough that no other explanation fits.
#
# Live state, not history: this is deliberately in memory rather than the
# database. It is a fact about right now, it is cheap to re-establish -- a
# restarted server has a fresh verdict within one sweep -- and writing a row
# per host per 30s to buy nothing would be the wrong trade.
REACH = {}
REACH_LOCK = threading.Lock()


def reach_state(host):
    with REACH_LOCK:
        r = REACH.get(host)
        return dict(r) if r else None


# ---------- service checks ----------
#
# What runs ON a host, as opposed to whether the host is up -- see services.py.
# Same treatment as REACH and for the same reasons: live state in memory, a
# fresh verdict within one round of a restart, and nothing written per check
# per minute. Only transitions reach the database, as events, because "Plex
# was down for twenty minutes at 03:00" is the thing worth keeping.
SVC = {}
SVC_LOCK = threading.Lock()
_SVC_PARSED = {"block": None, "checks": []}


def service_checks():
    """The configured checks, parsed once per config block.

    Keyed on the block itself so a test that swaps CFG gets its own checks,
    and a server without a `services` block -- every config written before
    this existed -- gets none and does nothing at all.
    """
    block = CFG.get("services")
    if _SVC_PARSED["block"] is not block:
        _SVC_PARSED["checks"] = services.parse_config(block)
        _SVC_PARSED["block"] = block
    return _SVC_PARSED["checks"]


_SEV_RANK = {"unknown": 0, "ok": 1, "warning": 2, "critical": 3}


def services_for(host, now):
    """Every check attached to this host, as the API shows them, and the worst
    severity among those that are switched on. Never raises: a broken check
    must not take a host's card with it."""
    out = []
    try:
        for c in service_checks():
            if c["host"] != host:
                continue
            with SVC_LOCK:
                live = dict(SVC[c["id"]]) if c["id"] in SVC else None
            out.append(services.view(c, live, now))
    except Exception as e:
        sys.stderr.write("services view %s: %s\n" % (host, e))
    worst = None
    for v in out:
        if v["state"] == "disabled":
            continue
        if worst is None or _SEV_RANK[v["severity"]] > _SEV_RANK[worst]:
            worst = v["severity"]
    return out, worst


def service_only_hosts(known, now=None):
    """Samples standing in for the hosts that only service checks name.

    A printer or a camera will never run a collector, and its checks need a
    card to be on. So a host named by an enabled check that has never reported
    gets one, built from config: no readings, source "services", and the
    address its first check goes to, which the prober uses. Its dot is
    the probe's answer and nothing else -- the checks stay their own axis here
    as everywhere, or a printer with a dead web page would read as a printer
    that is off.

    The day a collector does report under that name, its samples take over
    and this steps aside.
    """
    now = time.time() if now is None else now
    out = {}
    for c in service_checks():
        h = c["host"]
        # A check that cannot run still gets its card: there it shows as
        # misconfigured, where otherwise the typo would be invisible.
        if not h or not c["enabled"] or h in known or h in out:
            continue
        if not _GUEST_NAME.match(h):
            continue
        out[h] = {"host": h, "ts": now, "source": "services", "disks": [],
                  "address": services.endpoint(c)[0]}
    return list(out.values())


def fleet_samples(now=None):
    """Every host on the dashboard: those that report, then those that exist
    only because a service check names them."""
    samples = db.latest_per_host(CONN)
    return samples + service_only_hosts({s["host"] for s in samples}, now)


def service_worker(c, last_recorded=None):
    """Run one check for ever. One thread per check, so a service that hangs
    holds up nothing but itself -- and every request inside is bounded by its
    own timeout, so even that ends; if it somehow does not, the check goes
    stale on the card rather than showing its last good answer.

    Transitions between settled states become events. A failure still being
    held ("1 of 2 failed checks") is not one: it either turns into a failure,
    which is recorded then, or it clears and nothing happened.
    """
    memo = {}
    interval = c["interval_seconds"]
    # Spread the first round so a restart does not fire every check at once.
    time.sleep(random.uniform(0, min(10.0, interval)))
    while True:
        try:
            last_recorded = service_round(c, memo, last_recorded)
        except Exception as e:  # never let the thread die quietly
            sys.stderr.write("service %s: %s\n" % (c["id"], e))
        time.sleep(interval)


def service_round(c, memo, last_recorded, now=None):
    """One check, folded into SVC, with an event if the settled state moved.
    Returns the state now on record."""
    now = now or time.time()
    outcome, detail, facts, ms = services.run(c, memo, now)
    with SVC_LOCK:
        prev = SVC.get(c["id"])
        new = services.fold(prev, c, outcome, detail, facts, ms, now)
        SVC[c["id"]] = new
    state = new["state"]
    if state == "unknown" or state == last_recorded:
        return last_recorded
    if last_recorded is not None and CONN is not None:
        try:
            db.record_event(CONN, c["host"], "service:" + c["id"], last_recorded,
                            state, "%s: %s" % (c["name"], new["detail"]), ts=now)
        except Exception as e:
            sys.stderr.write("service event %s: %s\n" % (c["id"], e))
    elif last_recorded is None and state != services.OK:
        # The first verdict after a start is not a transition, but a failing
        # one is worth a line in the journal.
        sys.stderr.write("service %s on %s: %s -- %s\n"
                         % (c["id"], c["host"], state, new["detail"]))
    return state


# ---------- UPS over NUT ----------
#
# A UPS is its own kind of thing -- see nut.py -- so it is neither a host nor
# a service check. Live state in memory, like SVC: the last reading and the
# last attempt, judged for freshness at read time. Every good reading also
# goes to ups_samples for the charts, and only transitions reach the events
# table: a power change, communication lost or regained, a device alarm
# raised or cleared.
UPS = {}
UPS_LOCK = threading.Lock()
_UPS_PARSED = {"block": None, "devices": []}


def ups_devices():
    """The configured UPSes, parsed once per config block."""
    block = CFG.get("ups")
    if _UPS_PARSED["block"] is not block:
        _UPS_PARSED["devices"] = nut.parse_config(block)
        _UPS_PARSED["block"] = block
    return _UPS_PARSED["devices"]


def ups_views(now=None, full=False):
    now = time.time() if now is None else now
    out = []
    for d in ups_devices():
        with UPS_LOCK:
            live = dict(UPS[d["id"]]) if d["id"] in UPS else None
        out.append(nut.view(d, live, now, full=full))
    return out


def ups_round(d, recorded, now=None, query=None):
    """One poll of one UPS, folded into UPS, stored if good, and the events it
    earns recorded. Returns the events, for tests. `query` is for tests too."""
    now = now or time.time()
    query = query or nut.query
    vars_ = None
    try:
        vars_ = query(d["host"], d["port"], d["ups"], d["timeout_seconds"])
        result = nut.interpret(vars_, d["thresholds"])
    except nut.NutError as e:
        result = e
    with UPS_LOCK:
        prev = UPS.get(d["id"])
        live = nut.fold(prev, d, result, now, vars_)
        UPS[d["id"]] = live
    prev_read_at = (prev or {}).get("read_at")
    if not isinstance(result, nut.NutError) and CONN is not None:
        try:
            db.insert_ups_sample(CONN, d["id"], now, result)
        except Exception as e:
            sys.stderr.write("ups %s: reading not stored: %s\n" % (d["id"], e))
    events = nut.transitions(recorded, d, live, prev_read_at, now)
    for kind, frm, to, detail in events:
        if CONN is None:
            continue
        try:
            db.record_event(CONN, d["id"], kind, frm, to, detail, ts=now)
        except Exception as e:
            sys.stderr.write("ups event %s: %s\n" % (d["id"], e))
    return events


def ups_worker(d, recorded):
    """Poll one UPS for ever. Each poll is bounded by its own timeout; a worker
    that wedges anyway shows as stale on the card, never as its last answer."""
    time.sleep(random.uniform(0, min(5.0, d["poll_seconds"])))
    last_err = None
    while True:
        try:
            ups_round(d, recorded)
            with UPS_LOCK:
                err = (UPS.get(d["id"]) or {}).get("error")
            if err and err != last_err:
                sys.stderr.write("ups %s: %s\n" % (d["id"], err))
            last_err = err
        except Exception as e:  # never let the thread die quietly
            sys.stderr.write("ups %s: %s\n" % (d["id"], e))
        time.sleep(d["poll_seconds"])


def start_ups_pollers():
    devices = ups_devices()
    if not devices:
        return
    try:
        seeded = db.last_ups_states(CONN)
    except Exception:
        seeded = {}
    started = []
    for d in devices:
        if d["config_error"]:
            sys.stderr.write("ups: %s cannot be read: %s\n" % (d["id"], d["config_error"]))
            continue
        if not d["enabled"]:
            continue
        threading.Thread(target=ups_worker, args=(d, dict(seeded.get(d["id"]) or {})),
                         daemon=True).start()
        started.append("%s->%s:%s" % (d["id"], d["host"], d["port"]))
    sys.stderr.write("ups pollers started (%s)\n" % (", ".join(started) or "none enabled"))


def guest_for(host):
    """The parent's latest word on this jail, or None. Never raises: a CFG or
    CONN built by hand for a test has no database behind it."""
    if CONN is None:
        return None
    try:
        return db.guest(CONN, host)
    except Exception:
        return None


def guest_vouched(g, now):
    """A parent's report counts only while the parent itself is reporting. One
    that has gone quiet is no longer saying anything about its jails."""
    return bool(g) and now - g["seen_at"] <= stale_after_for(g["parent"])


# The states a parent may report a jail in. Anything else is read as running,
# which is the claim with nothing to hide behind: a running jail still has to
# answer for itself through its samples and its probe.
GUEST_STATES = ("running", "stopped")
GUEST_ONLY = ("jails", "state", "boot", "address")


# Characters a host name keeps unescaped in a dashboard URL -- the routes match
# the raw path, so anything encodeURIComponent would escape could never be
# looked up again.
_GUEST_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$")


def _guest_name(name, parent, now):
    """The name a jail is listed under: its own, unless that is taken.

    Jail names are unique per host, not per network -- mercury and cerium each
    have a "transmission". The first to claim a name keeps it; a second jail of
    the same name on another host is listed as name.parent. Taken means either
    another parent is still reporting a jail of that name, or the name belongs
    to a host that is not a jail at all. A host of that name that IS a jail,
    with no parent on record, is this jail's own collector, and the two are
    the same machine.
    """
    # Once qualified, always: the name a jail was listed under is where its
    # history is, and it must not move back the day the other one goes quiet.
    q = db.guest(CONN, "%s.%s" % (name, parent))
    if q and q["parent"] == parent:
        return q["host"]
    g = db.guest(CONN, name)
    if g:
        if g["parent"] == parent or not guest_vouched(g, now):
            return name
        return "%s.%s" % (name, parent)
    h = db.host_row(CONN, name)
    if h and h["source"] != "guest" and h.get("virt") != "jail":
        return "%s.%s" % (name, parent)
    return name


def ingest_jails(payload, now=None):
    """Store the jails a host or a TrueNAS box reported alongside itself.

    Each becomes a host of its own, with a sample of its own, because that is
    what it is on the network: an address, a release, packages, a reason to be
    up or not. The exception is a jail running its own collector. Its pushes
    are the richer report, so while they are fresh the parent's adds only the
    guests row -- where it runs and whether it is up -- and no second sample to
    interleave with them.
    """
    entries = payload.get("jails")
    if not isinstance(entries, list) or CONN is None:
        return
    parent = payload["host"]
    now = now or time.time()
    ts = int(payload.get("ts") or now)
    keep = []
    for e in entries:
        if not isinstance(e, dict):
            continue
        name = e.get("host")
        if not isinstance(name, str) or not _GUEST_NAME.match(name) or name == parent:
            continue
        name = _guest_name(name, parent, now)
        addr = e.get("address")
        keep.append({"host": name,
                     "state": e.get("state") if e.get("state") in GUEST_STATES else "running",
                     "boot": e.get("boot"),
                     "address": addr if isinstance(addr, str) and addr else None})
        h = db.host_row(CONN, name)
        if h and h["source"] == "push" and now - h["last_seen"] <= stale_after_for(name):
            continue
        sample = {k: v for k, v in e.items() if k not in GUEST_ONLY}
        sample["host"] = name
        sample["ts"] = ts
        sample["virt"] = sample.get("virt") or "jail"
        db.insert_sample(CONN, sample, source="guest")
    db.record_guests(CONN, parent, keep, ts)


def ingest_zpool(payload):
    """A collector's `zpool status -p` text -> payload["pools"], in place.

    Parsed here rather than on the host, so a parser fix ships with the
    server instead of to every ZFS host. The text itself is not stored. A
    collector that sent none leaves the payload alone, and a ZFS host whose
    zpool call failed sends none, so its last report ages out rather than
    being replaced by a report of no pools.
    """
    text = payload.pop("zpool_status", None)
    if isinstance(text, str) and text.strip():
        payload["pools"] = zfs.parse_zpool_status(text, payload.get("tz"))
    return payload


def address_for(host, sample):
    """Where to probe, and how we decided -- ("10.0.0.4", "config").

    Order matters, and the last entry is the one to be careful about. An
    operator's explicit address wins; failing that the reported hostname, which
    on a LAN with working name resolution is both correct and zero-config.
    Only if neither works do we fall back to the address the collector's own
    push came from, because behind any NAT that is a gateway, and a gateway
    answers a probe cheerfully while the host behind it is dead -- a false
    green, which is the one answer a down-detector must never give. The source
    is reported alongside the verdict so that fallback is visible rather than
    inferred, the same way virt_source is.
    """
    ov = host_cfg(host).get("address")
    if ov:
        return ov, "config"
    # A host with no collector is where its service check goes.
    if sample.get("source") == "services" and sample.get("address"):
        return sample["address"], "check"
    # A jail's host knows its address from the jail's own configuration, which
    # beats a DNS lookup that may not have caught up with a DHCP lease.
    g = guest_for(host)
    if g and g.get("address"):
        return g["address"], "parent"
    if reach.resolve(host):
        return host, "name"
    peer = sample.get("peer_addr")
    if peer:
        return peer, "ingest"
    return None, None


def _level(pct, t):
    if pct is None:
        return "unknown"
    if pct >= t["crit"]:
        return "critical"
    if pct >= t["warn"]:
        return "warning"
    return "ok"


# How long CPU must stay over warn or crit before it counts as either.
# A default in code, not in DEFAULTS: thresholds is a required block that every
# existing config already has, so setdefault would never reach inside it.
# thresholds.cpu.sustain_seconds overrides it, per host too; 0 restores the
# old one-reading behaviour.
CPU_SUSTAIN_SECONDS = 300


# "down" outranks "critical": a host at 99% disk is a problem you can still log
# in and fix, a host that is not answering is not. "stale" sits below both --
# it is the honest middle state, a host we have lost track of but have no
# evidence against.
_RANK = {"unknown": 0, "ok": 1, "warning": 2, "critical": 3, "stale": 4, "down": 5}


def _vparts(v):
    """'0.3.10' -> (0, 3, 10). Unparseable or missing sorts lowest."""
    if not v:
        return ()
    out = []
    for part in str(v).split("."):
        digits = "".join(c for c in part if c.isdigit())
        if not digits:
            break
        out.append(int(digits))
    return tuple(out)


def newest_version(hosts):
    """The highest collector version any host is reporting.

    Compared numerically per component, not as a string: "0.3.10" is newer than
    "0.3.9" but sorts before it alphabetically, which would mark the whole fleet
    outdated the first time a minor number reached double digits.

    Using the newest *seen* rather than the server's own version is deliberate:
    the server does not know what has been released, only what its hosts run, and
    upgrading one host is what makes the rest visibly stale.
    """
    best = ()
    for h in hosts:
        p = _vparts(h.get("collector_version"))
        if p > best:
            best = p
    return best


def patch_summary(sample, now):
    """Patch status for one sample.

    Derived here rather than in the collector because staleness is judged
    against patch_stale_hours, which is server configuration -- a collector
    cannot know the threshold it will be measured by.

    The one rule that matters: an old or missing check is "unknown", never
    "ok". "0 pending" from metadata last refreshed months ago is
    indistinguishable from a patched host, and quietly showing it green is the
    worst thing a security indicator can do. Anything uncertain reads as a
    dash. See PATCH-CHECKS.md.
    """
    sec = sample.get("patch_security")
    oth = sample.get("patch_other")
    reboot = sample.get("patch_reboot")
    reboot = None if reboot is None else bool(reboot)
    checked = sample.get("patch_checked_at")
    age = int(now - checked) if checked else None

    # A check that ran before this machine last booted is describing a machine
    # that is no longer there. Same rule as patch_stale_hours -- an old check
    # is unknown, never ok -- measured against the host's own clock instead of
    # ours. `checked_at` is the host's date(1); the boot moment is put on that
    # same clock as host_ts -- the host's date(1) when it read its uptime --
    # minus that uptime. `ts` is NOT the host's clock: it is when this server
    # received the sample, and ts minus uptime carried the host's clock offset
    # and the collection delay into the boot moment -- slackware15dot0's sat
    # 9.5 seconds from one measured on the host itself (issue #67). A
    # collector older than host_ts falls back to ts, with that error.
    #
    # reboot_required is why this earns a rule of its own rather than waiting
    # for tomorrow's check. It is read from /var/run/reboot-required, which is
    # tmpfs and is emptied by the very reboot that satisfied it, so a pending
    # reboot dated before the last boot is not merely doubtful -- it is known
    # to be wrong. Cleared to None here ("no way to answer"), because the card
    # and its tooltip would otherwise go on asking for a reboot that already
    # happened. ubuntu22dot04server did exactly that for two hours.
    #
    # The counts go with it rather than being shown beside a stale flag: if
    # the reboot was the end of a patch run, whatever was pending before it is
    # the thing that just got installed.
    #
    # Not airtight, and deliberately erring the same way the rest of this
    # does. A host whose refresh failed dates its counts by the package cache
    # rather than by the run (see CHECKED in netdash-patchcheck.sh), so a
    # cache older than the last boot lands here too. Its counts really are
    # that old, which is the reading this gives them.
    up = sample.get("uptime_seconds")
    clock = sample.get("host_ts") or sample.get("ts")
    booted_at = clock - up if up and clock else None
    before_boot = bool(checked and booted_at and checked < booted_at)
    if before_boot:
        reboot = None

    # Stale wins over the reboot as the stated reason. "Checked before reboot"
    # is for a check that was current until the host went down; one already
    # past patch_stale_hours had stopped arriving before that, and blaming the
    # reboot sends whoever reads the card after the wrong cause. rhenium read
    # "checked before reboot" on a check twenty days old, because its patch
    # check job had stopped running seventeen days before the reboot.
    # The reboot flag above is still dropped either way.
    stale = (checked is None or age is None
             or age > CFG["patch_stale_hours"] * 3600)
    predates_boot = before_boot and not stale

    # Three things a patch reading carries, kept apart because collapsing them
    # is how a failed audit came to read green (issues #50, #54):
    #   freshness  is the reading current: never / stale / predates_boot /
    #              invalidated / current
    #   audit      did the security audit run: ok / partial / failed /
    #              unsupported, from the check itself -- or None from a check
    #              older than the field, which cannot tell a failed audit from
    #              a platform with none, so is not taken to be either
    #   status     the verdict, which needs a current reading and an audit
    freshness = ("never" if checked is None else "stale" if stale
                 else "predates_boot" if predates_boot else "current")
    # Current on the clock, but the packages or the indexes it was computed
    # from have changed since: hermes went on reporting libcups2t64 and patch
    # as pending security updates for hours after both were installed, because
    # nothing but the daily check rewrites its answer (issue #55), and an
    # Ubuntu index refresh can add updates the same way (issue #56). The
    # collector re-reads the fingerprints the check recorded; a change makes
    # the old answer history, exactly as a stale one is -- never zero, and
    # never a current finding.
    meta = (db.patch_meta(CONN, sample["host"])
            if CONN is not None and sample.get("host") and checked else {})
    changed = [c for c in (meta.get("basis_changed") or "").split(",") if c]
    if freshness == "current" and changed:
        freshness = "invalidated"
    audit = sample.get("patch_audit")
    if audit is None and sec is not None:
        audit = "ok"

    unknown_reason = None
    if freshness != "current":
        status, unknown_reason = "unknown", freshness
    elif sec:
        status = "security"
    elif reboot:
        # Nothing left to install, but what was installed is not running yet.
        # A Fedora host reached exactly this state: a clean package database
        # while still booted on the old kernel and the old libbluez, both of
        # which had been on its security list. Green here would be a lie.
        status = "reboot"
    elif audit == "failed":
        # Ran, and could not audit. Whatever it counted besides, this is not
        # an answer to "is anything vulnerable", and nothing about it may
        # read as one -- not green, and not an amber update count either.
        status, unknown_reason = "unknown", "audit_failed"
    elif oth:
        status = "updates"
    elif sec is None and oth is None:
        # The check ran but could count nothing at all.
        status, unknown_reason = "unknown", "uncounted"
    elif sec is None and audit != "unsupported":
        # Nothing pending, but nobody said whether anything was audited: an
        # older check that cannot tell a failed audit from a platform that
        # has none. Zero ordinary updates is not a security all-clear.
        status, unknown_reason = "unknown", "unaudited"
    else:
        status = "ok"

    # An ack silences one package, not "security issues" on this host in
    # general. A FreeBSD box can carry a pkg audit hit on python312 for months
    # with no upstream fix yet; that is worth silencing once reviewed, and it
    # stays reviewed while the rest of the list churns around it -- which is the
    # whole reason the ack is per package and not per state. A *different*
    # package turning up vulnerable is not the thing that got reviewed, so it
    # arrives unacknowledged and the badge goes back to red until it too has
    # been looked at. Nothing has to be re-acknowledged for that to work.
    #
    # Every entry is a package the check actually named. There is no longer a
    # group standing in for the ones it did not: an ack is a person saying they
    # reviewed a specific thing, and an anonymous "+2 more" is not something
    # anyone can review. See the note on patch_pending.
    named = (db.patch_pending(CONN, sample["host"])
             if CONN is not None and sample.get("host") else [])
    # What the last reading found, kept when it is no longer current rather
    # than thrown away with the verdict: "the scan went stale, and when last
    # seen it found 2 security issues in zstd and openssl" is the useful
    # thing to say. Dated, never acknowledgeable, never presented as current
    # (issue #47).
    last_known = None
    if (freshness in ("stale", "predates_boot", "invalidated")
            and (sec is not None or oth is not None)):
        last_known = {"security": sec, "other": oth, "checked_at": checked,
                      "age_seconds": age, "audit": audit,
                      "packages": list(named)}
    # Only a live security state is acknowledgeable. The names are still read
    # for a stale check, because "what was pending when we last heard" is the
    # useful thing to show on a card that has gone unknown -- it just is not
    # something anyone gets to sign off on.
    entries = named if status == "security" else []
    acks = (db.get_patch_acks(CONN, sample["host"]) if entries else {})
    items = [
        {
            "package": e,
            "acknowledged": e in acks,
            "acked_at": acks.get(e),
        }
        for e in entries
    ]
    acked = [i for i in items if i["acknowledged"]]
    # A check that counts more security items than it can name has told us
    # something is pending that nobody can review, and a host cannot be
    # silenced over packages it never named. Two ways to get here: openSUSE
    # Leap's patch-check, which reports a count and no names at all, and the
    # window after a server upgrade while a host is still running the old
    # capped collector -- its last stored list stops at six and the rest exist
    # only in the count. Acknowledging the six would otherwise read as
    # "reviewed" for a host with more still pending.
    #
    # Loud, rather than an ack target for the remainder: an anonymous group is
    # what this replaced, and it could not be reviewed either.
    unnamed_count = (max(0, sec - len(items))
                     if status == "security" and sec is not None else 0)
    # The host is silenced only when every pending item is: one unreviewed
    # package is a reason to look, however much of the list is already known.
    acknowledged = bool(items) and len(acked) == len(items) and not unnamed_count

    return {
        "status": status,
        "security": sec,
        "other": oth,
        "reboot_required": reboot,
        "checked_at": checked,
        "age_seconds": age,
        # Why this one is unknown, so the card can say "checked before the
        # reboot" rather than the bare "check stale" it shares with a host
        # nobody has looked at in a fortnight. False once the check is stale
        # on the clock anyway: that is the reason worth giving.
        "predates_boot": predates_boot,
        "freshness": freshness,
        "audit": audit,
        # Why status is unknown: never / stale / predates_boot / invalidated
        # (freshness), or audit_failed / unaudited / uncounted on a current
        # reading.
        "unknown_reason": unknown_reason,
        "last_known": last_known,
        # Is the check itself current and running? A host whose patch state
        # is stale for want of a schedule, or whose checker is an old build
        # behind an unchanged version label, needs the check fixed, not the
        # packages (issues #52, #53).
        "checker": {
            "sha256": sample.get("patch_checker_sha256"),
            "build": (manifest.checker_build(sample.get("patch_checker_sha256"))
                      if checked else None),
            "scheduled": (None if sample.get("patch_schedule") is None
                          else bool(sample["patch_schedule"])),
        },
        "source": sample.get("patch_source"),
        "detail": sample.get("patch_detail"),
        # The names the check reported, for the card's one-line summary. Built
        # from the same list the entries are, so the summary and the things you
        # can act on can never disagree.
        "packages": ", ".join(named) or None,
        "entries": items,
        "acked_count": len(acked),
        # How many pending security items the check counted but did not name.
        # Zero on a healthy host; non-zero means this card cannot go quiet.
        "unnamed_count": unnamed_count,
        "acknowledged": acknowledged,
        # When the whole state is silenced, the moment it became so -- the last
        # of the packages to be acknowledged, not the first.
        "acked_at": max(i["acked_at"] for i in acked) if acknowledged else None,
        # Additive detail on what the answer rests on. Each is {} or None from
        # a check older than its fields, which reads as "not reported" -- never
        # as validated, current or assessed.
        "assessment": {
            "assessed_at": meta.get("assessed_at"),
            # True: the package database and indexes are as the check found
            # them. False: something changed (see invalidated_by). None: the
            # check recorded nothing to compare, so nobody can say.
            "validated": (None if "basis_changed" not in meta else not changed),
            "invalidated_by": changed,
            # What became of the re-check the collector starts on a moved
            # basis, so "changed since check" can say whether a new answer
            # is coming. ubuntu26dot04server's was killed with the collector's
            # unit on every attempt and the card never said so. None when the
            # answer is not invalidated, or the collector does not report it.
            "reassessment": ({"state": meta["reassess"],
                              "started_at": meta.get("reassess_at"),
                              "exit": meta.get("reassess_exit")}
                             if changed and meta.get("reassess") else None),
        },
        "inputs": patch_inputs(meta, now),
        "plan": patch_plan(meta, oth),
        "staged": patch_staged(meta, sec),
        "coverage": patch_coverage(sample.get("patch_source"), audit, reboot,
                                   freshness, sample.get("os")),
    }


# What a declared method code means, said once here so the card, the API and
# the MCP all say the same thing. A host that declares nothing gets nothing:
# its readings are the platform's own kernel measures, but that is the
# collector's to say, and an old one never did.
METRIC_BASIS = {
    # Hubitat (issue #65)
    "load5_per_core": {
        "quantity": "load", "measured": False,
        "label": "5-minute load average per core",
        "detail": "the hub's 5-minute load average divided by its processor count, "
                  "as a percentage: a demand proxy, not measured busy time, and "
                  "clamped at 100 although load can exceed the core count"},
    "configured_total_minus_free": {
        "quantity": "memory", "measured": False,
        "label": "configured total less reported free",
        "detail": "used = the RAM total configured for this hub (hubitat.mem_total_bytes) "
                  "minus the free OS memory the hub reports; the total is declared, "
                  "not measured"},
    # FreeBSD jails (issue #66)
    "process_cpu_decay_per_parent_core": {
        "quantity": "cpu", "measured": True,
        "label": "jail processes' %cpu per parent core",
        "detail": "the sum of the jail's visible processes' ps %cpu -- a decaying "
                  "average, not a one-second sample -- divided by the parent "
                  "host's cores"},
    "process_rss_sum_of_parent_ram": {
        "quantity": "memory", "measured": True,
        "label": "jail processes' RSS of parent RAM",
        "detail": "the sum of the jail's processes' resident sizes against the "
                  "parent host's physical RAM: shared pages count once per "
                  "process, and no jail memory limit is implied by a low figure"},
    "jail_root_dataset": {
        "quantity": "disk", "measured": True,
        "label": "jail root dataset",
        "detail": "the jail root's filesystem or dataset accounting; datasets on "
                  "one pool share its space, so these are not unique physical use "
                  "and do not add up across jails"},
    # macOS (issue #49)
    "apfs_container_important": {
        "quantity": "disk", "measured": True,
        "label": "whole APFS container, purgeable space counted free",
        "detail": "the shared APFS container holding System, Data, VM, Preboot and "
                  "the rest: used = capacity less what macOS reports available for "
                  "important usage (purgeable space counted free), not the files "
                  "on the System volume"},
    "apfs_container_df": {
        "quantity": "disk", "measured": True,
        "label": "whole APFS container, df's free space",
        "detail": "the shared APFS container holding System, Data, VM, Preboot and "
                  "the rest: used = capacity less df's available, which leaves "
                  "purgeable space out (the important-usage query failed)"},
}


def metric_basis(host, mounts):
    """The latest sample's declared metric methods, described. None per
    metric when nothing was declared -- unknown, not the host default."""
    if CONN is None:
        return None
    m = db.metric_meta(CONN, host)
    b = m.get("basis") or {}
    if not b and not m.get("meta"):
        return None
    def desc(code):
        if not code:
            return None
        return dict(METRIC_BASIS.get(code) or {"label": "unrecognised method", "detail": None},
                    code=code)
    disk = b.get("disk")
    out = {"cpu": desc(b.get("cpu")), "mem": desc(b.get("mem")),
           "disk": ({mt: desc(disk.get(mt)) for mt in mounts if disk.get(mt)}
                    if isinstance(disk, dict)
                    else {mt: desc(disk) for mt in mounts} if disk else {}),
           "meta": m.get("meta") or {}}
    return out


def patch_inputs(meta, now):
    """When each thing a check read was last confirmed current.

    Kept apart because they are different inputs: dragonflybsd6dot4dot0 had a
    vulnerability feed two hours old and a package catalogue 515 hours old
    (issue #61), and one checked_at could only describe one of them. Only a
    refresh the check saw succeed is a confirmation; an artifact's mtime is
    not, so a host that never reported one is "unknown", not "stale".
    """
    out = {}
    for name, key in (("index", "index"), ("security_feed", "feed")):
        result = meta.get(key + "_refresh")
        at = meta.get(key + "_refreshed_at")
        if result is None and at is None:
            continue
        out[name] = {
            # ok / failed / off (refresh forbidden) / none (not attempted)
            "refresh": result or "unknown",
            "confirmed_at": at,
            "age_seconds": int(now - at) if at else None,
        }
    return out


def patch_plan(meta, oth):
    """What `other` counts, and what a solver would do beside it.

    The catalogue count and the solver's are different questions: on
    freebsd14dot4package 24 installed packages were older than the repository
    and pkg's solver would upgrade 23, holding libdatachannel back (issue #59);
    pkgin on NetBSD proposed one upgrade and two same-version refreshes, and
    `other` said 1 (issue #60). Neither count is redefined here -- `other`
    keeps its meaning -- this says which one it is and adds the rest.
    """
    basis = meta.get("other_basis")
    if not basis and "solver_status" not in meta and "refreshes" not in meta:
        return None
    split = lambda v: db.split_packages(v) if v else []
    solver = None
    if "solver_status" in meta:
        ok = meta.get("solver_status") == "ok"
        solver = {
            "status": meta.get("solver_status"),
            # Null unless the solver answered: a failed dry run is not zero.
            "upgrades": meta.get("solver_upgrades") if ok else None,
            "held_back": split(meta.get("held_back")) if ok else [],
            "installs": meta.get("plan_installs") if ok else None,
            "removals": meta.get("plan_removals") if ok else None,
            "reinstalls": meta.get("refreshes") if ok else None,
        }
    out = {"basis": basis or "unknown", "solver": solver}
    if "refreshes" in meta and solver is None:
        out["upgrades"] = oth
        out["upgrade_names"] = split(meta.get("upgrade_names"))
        out["refreshes"] = meta.get("refreshes")
        out["refresh_names"] = split(meta.get("refresh_names"))
        out["installs"] = meta.get("plan_installs")
        out["removals"] = meta.get("plan_removals")
    return out


def patch_staged(meta, sec):
    """A staged freebsd-update, by what it touches -- not as a package.

    It rides in `security` as one item so the card still asks for attention,
    but it is not a vulnerable package: fastfetch's stage was 81 paths, every
    one under /usr/src, and plexserver's 17 was 16 audited packages plus one
    stage (issue #63). Whether a stage is already applied, stale or a live
    fix cannot be told from its index alone, so nothing here says so.
    """
    st = meta.get("staged_status")
    if not st:
        return None
    paths = {k: meta.get("staged_" + k) for k in ("src", "config", "runtime")}
    scope = None
    if st == "ok":
        nz = [k for k, v in paths.items() if v]
        scope = nz[0] if len(nz) == 1 else "mixed" if nz else "empty"
    return {
        "mechanism": "freebsd-update",
        "status": st,
        "paths": meta.get("staged_paths") if st == "ok" else None,
        "by_component": paths if st == "ok" else None,
        # src / config / runtime / mixed, or None when the index was unread.
        "scope": scope,
        # The stage is one of `security`; the packages are the rest.
        "vulnerable_packages": (sec - 1) if isinstance(sec, int) and sec >= 1 else None,
        "reconciled": False,
    }


# What each patch source can assess, per domain. "supported": the source
# classifies security there; "partial": it answers part of the question;
# "availability": it can say an update exists, not whether it is a security
# one; "unsupported": it does not look; "included": covered by the package
# domain because the distribution ships it as packages. Taken from what each
# check actually runs -- see PATCH-CHECKS.md -- and deliberately narrow: a
# clean answer in one domain says nothing about another (issue #64).
_LINUX_PKG = {"base": ("included", None), "kernel": ("included", None),
              "firmware": ("unsupported", None)}
PATCH_COVERAGE = {
    "apt": dict(_LINUX_PKG, packages=("supported", "apt -security pocket of pending upgrades")),
    "dnf": dict(_LINUX_PKG, packages=("supported", "dnf updateinfo security advisories")),
    "dnf5": dict(_LINUX_PKG, packages=("supported", "dnf updateinfo security advisories")),
    "zypper-patches": dict(_LINUX_PKG, packages=("supported", "zypper security patches (counted, not named)")),
    "zypper-rolling": dict(_LINUX_PKG, packages=("availability", "zypper list-updates; rolling releases publish no patch metadata")),
    "pacman": dict(_LINUX_PKG, packages=("availability", "checkupdates; no arch-audit installed")),
    "pacman+arch-audit": dict(_LINUX_PKG, packages=("partial", "arch-audit: advisories with a fix available")),
    "apk": dict(_LINUX_PKG, packages=("availability", "apk upgradable list; Alpine secdb is not consulted")),
    "slackpkg": dict(_LINUX_PKG, packages=("supported", "ChangeLog security-fix marks on pending packages")),
    "pkg-audit": {"packages": ("supported", "pkg audit against VuXML"),
                  "base": ("unknown", "no base-system check ran"), "kernel": ("unknown", None),
                  "firmware": ("unsupported", None)},
    "pkg-audit+freebsd-update": {"packages": ("supported", "pkg audit against VuXML"),
                                 "base": ("supported", "freebsd-update staged updates"),
                                 "kernel": ("supported", "freebsd-update staged updates"),
                                 "firmware": ("unsupported", None)},
    "pkg-audit-pkgbase": {"packages": ("supported", "pkg audit against VuXML"),
                          "base": ("supported", "pending base-release package upgrades"),
                          "kernel": ("supported", "pending base-release package upgrades"),
                          "firmware": ("unsupported", None)},
    "pkg_admin-audit": {"packages": ("supported", "pkg_admin audit against pkg-vulnerabilities"),
                        "base": ("unsupported", "NetBSD ships no binary base patch mechanism"),
                        "kernel": ("unsupported", None), "firmware": ("unsupported", None)},
    "mport-audit": {"packages": ("supported", "mport audit against the online MidnightBSD feed"),
                    "base": ("unsupported", None), "kernel": ("unsupported", None),
                    "firmware": ("unsupported", None)},
    "syspatch": {"packages": ("availability", "pkg_add -u -n; packages carry no security classification"),
                 "base": ("supported", "syspatch errata"), "kernel": ("supported", "syspatch errata"),
                 "firmware": ("unsupported", None)},
    "softwareupdate": {"packages": ("unsupported", None),
                       "base": ("partial", "Apple's recommended-update classification, not a CVE audit"),
                       "kernel": ("included", None), "firmware": ("partial", "Apple's recommended-update classification")},
    "softwareupdate+brew": {"packages": ("availability", "brew outdated; Homebrew publishes no security classification"),
                            "base": ("partial", "Apple's recommended-update classification, not a CVE audit"),
                            "kernel": ("included", None), "firmware": ("partial", "Apple's recommended-update classification")},
    "ips-update": {"packages": ("availability", "pkg update -n; IPS publishes no security classification"),
                   "base": ("included", None), "kernel": ("included", None), "firmware": ("unsupported", None)},
    "truenas-update": {"packages": ("unsupported", None), "base": ("included", None), "kernel": ("included", None),
                       "firmware": ("availability", "appliance update availability, not a security classification")},
    "hubitat-cloud": {"packages": ("unsupported", None), "base": ("unsupported", None), "kernel": ("unsupported", None),
                      "firmware": ("availability", "hub firmware availability, not a security classification")},
    "unifi-controller": {"packages": ("unsupported", None), "base": ("unsupported", None), "kernel": ("unsupported", None),
                         "firmware": ("availability", "controller firmware availability, not a security classification")},
}


def patch_coverage(source, audit, reboot, freshness, os_name=None):
    """Per domain: whether the source can assess it, and whether it did.

    Capability and outcome are separate on purpose: a domain can be supported
    and have failed this time (MidnightBSD's feed), be unsupported rather than
    failed (Alpine), or be answered only in part (OpenBSD's syspatch covers
    base errata, never packages). None of it is a compliance claim. A source
    this server does not know is "unknown" everywhere -- not assumed covered.
    """
    table = PATCH_COVERAGE.get(source or "")
    if source == "pkg-audit" and "dragonfly" in (os_name or "").lower():
        table = dict(table, base=("unsupported", "DragonFly ships no binary base patch mechanism"),
                     kernel=("unsupported", None))
    if table is None:
        return {"version": 1, "source": source, "domains": {
            d: {"capability": "unknown", "method": None, "outcome": "unknown"}
            for d in ("packages", "base", "kernel", "firmware")},
            "reboot": "determined" if reboot is not None else "unknown"}
    domains = {}
    for d in ("packages", "base", "kernel", "firmware"):
        cap, method = table.get(d, ("unknown", None))
        if cap in ("unsupported", "unknown", "included"):
            outcome = "not_assessed" if cap != "included" else "via_packages"
        elif freshness != "current":
            # never / stale / predates_boot / invalidated: not this answer.
            outcome = freshness
        elif cap in ("supported", "partial") and d == "packages" and audit == "failed":
            outcome = "failed"
        elif cap in ("supported", "partial") and d == "packages" and audit == "partial":
            outcome = "failed"
        elif cap == "availability":
            outcome = "availability_only"
        else:
            outcome = "assessed"
        domains[d] = {"capability": cap, "method": method, "outcome": outcome}
    return {"version": 1, "source": source, "domains": domains,
            # Whether this host can say if a reboot is pending at all.
            "reboot": "determined" if reboot is not None else "unknown"}


def eol_for(sample):
    """The host's end-of-life state, with any acknowledgement folded in.

    Acknowledging is only offered for the two states that are warnings. The
    ack pins the phase as well as the release, which is the point: "Debian 12
    goes EOL in three weeks" is a thing you can know and have a plan for, and
    saying so is not consent to be silent on the day it actually goes
    unsupported. That is a worse fact about the machine and gets to interrupt
    again, on its own, with no action needed to un-silence it.
    """
    e = (eol.lookup(sample.get("os"), CFG["eol"])
         if CFG["eol"].get("enabled") else eol._unknown())
    out = dict(e)
    ackable = e.get("status") in ("eol", "eol_soon")
    ack = (db.get_eol_ack(CONN, sample["host"])
           if ackable and CONN is not None and sample.get("host") else None)
    acknowledged = bool(
        ack
        and ack["status"] == e["status"]
        and (ack["product"] or "") == (e.get("product") or "")
        and (ack["cycle"] or "") == (e.get("cycle") or "")
        and (ack["eol_date"] or "") == (e.get("eol_date") or "")
    )
    out["ackable"] = ackable
    out["acknowledged"] = acknowledged
    out["acked_at"] = ack["acked_at"] if acknowledged else None
    return out


def fleet_summary(sample, th):
    """The devices an appliance reports, rolled up for the card and listed for detail.

    Deliberately NOT folded into the host's own status. That dot answers "is
    this console healthy", and a gateway that is running perfectly while two of
    its access points are offline is a true statement that a red dot would turn
    into a lie. The count gets its own badge instead, beside the patch badge --
    the same separation this file already argues for with patches, and for the
    same reason: a colour that can mean two different things stops meaning
    either.

    Members are scored against the console's own thresholds so the detail page
    can colour them, but those scores go nowhere near the rollup.
    """
    members = sample.get("fleet") or []
    if not members:
        return None
    out = []
    offline = []
    for m in members:
        online = (m.get("state") or "").upper() == "ONLINE"
        if not online:
            offline.append(m.get("name") or "?")
        out.append({
            "name": m.get("name"),
            "model": m.get("model"),
            "state": m.get("state"),
            "online": online,
            "cpu_pct": m.get("cpu_pct"),
            "cpu_status": _level(m.get("cpu_pct"), th["cpu"]),
            "mem_pct": m.get("mem_pct"),
            "mem_status": _level(m.get("mem_pct"), th["mem"]),
            "uptime_seconds": m.get("uptime_seconds"),
            "firmware": m.get("firmware"),
            "firmware_updatable": (None if m.get("firmware_updatable") is None
                                   else bool(m["firmware_updatable"])),
        })
    return {
        "total": len(out),
        "online": len(out) - len(offline),
        "offline": len(offline),
        # Named, not just counted: "1 of 6 offline" sends you to the detail page
        # to find out which, and the card has room to just say.
        "offline_names": offline,
        "updatable": sum(1 for m in out if m["firmware_updatable"]),
        "members": out,
    }


def zfs_limits(host):
    """scrub_max_age_days and smart_max_age_days, from thresholds.zfs with a
    per-host override over it. Defaults in code, like CPU_SUSTAIN_SECONDS:
    thresholds is a block every config already has, so a default put in
    DEFAULTS would never reach inside it. thresholds_for merges only the
    metrics the global block names, so this reads the override itself."""
    out = {"scrub_max_age_days": zfs.SCRUB_MAX_AGE_DAYS,
           "smart_max_age_days": zfs.SMART_MAX_AGE_DAYS}
    out.update((CFG.get("thresholds") or {}).get("zfs") or {})
    out.update((host_cfg(host).get("thresholds") or {}).get("zfs") or {})
    return out


def storage_summary(sample, now):
    """Pool health, scrubs and SMART, judged. None for a host with none.

    Unlike patches and an appliance's fleet, this counts toward the host's
    status. A pool that has lost redundancy is the machine itself failing,
    and the next disk to go takes the data with it: a NAS at 40% used with a
    DEGRADED pool must not read green.

    What colours the dot: a pool's state and error counts, a scrub that found
    errors or is older than scrub_max_age_days, and a failed SMART test. What
    is only noted: a pool never scrubbed (nothing here knows how old it is),
    a disk with no test in smart_max_age_days, and a disk with no tests at all.

    `checks` is one entry per thing that can change state, keyed for the
    event log: storage:pool:<name>, storage:scrub:<name>, storage:smart:<serial>.
    """
    st = sample.get("storage")
    if not st:
        return None
    # A host that stopped sending pool health has not said its pools are fine.
    # The row is ignored once it is older than staleness allows, measured
    # against the host's own latest sample so a quiet host keeps its last word
    # until the host itself is stale.
    if st["ts"] < sample["ts"] - stale_after_for(sample["host"]):
        return None
    lim = zfs_limits(sample["host"])
    smart = st.get("smart")
    if not st.get("pools") and not smart:
        return None
    serial_of = {d["disk"]: d.get("serial") for d in smart or [] if d.get("disk")}
    checks = []
    pools = []
    for p in st.get("pools") or []:
        sev, why = zfs.judge_pool(p)
        ssev, swhy, sage = zfs.judge_scrub(p.get("scan"), now, lim["scrub_max_age_days"])
        bad = [dict(b, serial=serial_of.get(b.get("name"))) for b in p.get("bad_devices") or []]
        pools.append({
            "name": p.get("name"), "state": p.get("state"), "boot": bool(p.get("boot")),
            "severity": sev, "reason": why,
            "read_errors": p.get("read_errors"), "write_errors": p.get("write_errors"),
            "checksum_errors": p.get("checksum_errors"),
            "data_errors": p.get("data_errors"),
            "bad_devices": bad,
            "scan": p.get("scan"),
            "scrub": {"severity": ssev, "reason": swhy,
                      "age_days": None if sage is None else round(sage, 1)},
            "detail": p.get("detail"),
            "disks": p.get("disks") or [],
        })
        # "tank DEGRADED · ada4 FAULTED (WD-WCC7K0000000)": the pool, then
        # the reason when the state alone is not it, then the disk to pull.
        said = ["%s %s" % (p.get("name"), p.get("state"))]
        if why and sev != "ok" and not why.startswith("pool "):
            said.append(why)
        said += ["%s %s%s" % (b["name"], b["state"], " (%s)" % b["serial"] if b.get("serial") else "")
                 for b in bad]
        checks.append({"key": "pool:%s" % p.get("name"), "severity": sev,
                       "detail": " · ".join(said)})
        checks.append({"key": "scrub:%s" % p.get("name"), "severity": ssev,
                       "detail": "%s: %s" % (p.get("name"), swhy or "scrubbed")})
    pool_of = {}
    for p in pools:
        for d in p["disks"]:
            pool_of[d] = p["name"]
    disks = []
    max_h = float(lim["smart_max_age_days"]) * 24
    for d in smart or []:
        status = d.get("status")
        note = None
        if status == "FAILED":
            sev = "critical"
        elif status in ("SUCCESS", "RUNNING"):
            sev = "ok"
            if d.get("age_hours") is not None and d["age_hours"] > max_h:
                note = "no test in %d days" % (d["age_hours"] // 24)
        elif status is None:
            sev, note = "unknown", "no self-test on record"
        else:
            sev, note = "unknown", "last test %s" % status.lower()
        name = d.get("serial") or d.get("disk")
        disks.append(dict(d, severity=sev, note=note, pool=pool_of.get(d.get("disk"))))
        checks.append({"key": "smart:%s" % name, "severity": sev,
                       "detail": "%s (%s): SMART %s" % (
                           name, d.get("disk"),
                           (d.get("status_verbose") or status or "no test").lower())})
    # Only what is wrong colours the dot. "unknown" is a note, not a fault.
    worst = "ok"
    for c in checks:
        if c["severity"] in ("warning", "critical") and _RANK[c["severity"]] > _RANK[worst]:
            worst = c["severity"]
    return {
        "status": worst,
        "pools": pools,
        # None, not [], when nothing reports SMART for this host.
        "smart": disks if smart is not None else None,
        "failing": [d.get("serial") or d.get("disk") for d in disks
                    if d["severity"] == "critical"],
        "limits": lim,
        "checks": checks,
        "ts": st["ts"],
    }


def summarize(sample, now=None):
    """Turn a raw sample row into the shape the UI consumes."""
    now = now or time.time()
    th = thresholds_for(sample["host"])
    age = now - sample["ts"]

    # A collector may legitimately report a metric it could not read -- OpenBSD
    # refuses to expose vm.uvmexp via sysctl, for instance. Every ratio here
    # needs BOTH halves: with only the total, this raised TypeError and the
    # whole /api/overview response 500'd, so one quiet host took the entire
    # dashboard down rather than showing itself as unknown.
    # A source that reports a percentage directly wins over the ratio. The
    # UniFi API gives memoryUtilizationPct and no byte counts at all, so there
    # is nothing to divide; everything that does report bytes leaves mem_pct
    # null and lands in the branch below, so the two can never disagree.
    mem_pct = sample.get("mem_pct")
    if mem_pct is None and sample.get("mem_total_bytes") \
            and sample.get("mem_used_bytes") is not None:
        mem_pct = 100.0 * sample["mem_used_bytes"] / sample["mem_total_bytes"]

    disks = []
    worst_disk_pct = None
    for d in sample.get("disks", []):
        pct = None
        if d.get("total_bytes") and d.get("used_bytes") is not None:
            pct = 100.0 * d["used_bytes"] / d["total_bytes"]
            if worst_disk_pct is None or pct > worst_disk_pct:
                worst_disk_pct = pct
        disks.append({
            "mount": d["mount"],
            "used_bytes": d["used_bytes"],
            "total_bytes": d["total_bytes"],
            "pct": pct,
            "status": _level(pct, th["disk"]),
            # What the reading counts as free -- on a Mac, purgeable space
            # included -- so the figure behind the percentage is visible.
            "free_bytes": (d["total_bytes"] - d["used_bytes"]
                           if d.get("total_bytes") is not None
                           and d.get("used_bytes") is not None else None),
        })

    cpu_status = _level(sample.get("cpu_pct"), th["cpu"])
    # One high reading is a spike, and a spike is normal operation: a package
    # build, a backup starting, a cron job -- every host does it daily. So CPU
    # is judged on what has held for sustain_seconds, not on the latest
    # reading: warning and critical each mean every reading across that span
    # was over the line. A host that has not been reporting that long has
    # nothing that has held, and reads ok.
    #
    # Only CPU. Memory and disk do not spike and fall back inside a minute;
    # when they are over the line they are over it.
    cpu_brief = False
    if cpu_status in ("warning", "critical"):
        sustain = th["cpu"].get("sustain_seconds", CPU_SUSTAIN_SECONDS)
        if sustain:
            floor = (db.cpu_floor(CONN, sample["host"], sample["ts"], sustain)
                     if CONN is not None else None)
            held = "ok" if floor is None else _level(floor, th["cpu"])
            cpu_brief = held != cpu_status
            cpu_status = held
    mem_status = _level(mem_pct, th["mem"])
    disk_status = _level(worst_disk_pct, th["disk"])
    storage = storage_summary(sample, now)
    storage_status = storage["status"] if storage else "unknown"

    host = sample["host"]
    stale = age > stale_after_for(host)
    expect_up = expect_up_for(host)

    # Silence only becomes an outage once something corroborates it. Two
    # independent routes, so neither is a single point of failure:
    #
    #   the probe    a clean no-answer from the host's own address. Fast --
    #                red within a sweep of going stale -- and specific.
    #   the clock    absence far beyond anything staleness allows, for when
    #                the probe cannot reach a verdict: no route to that
    #                subnet, no ping binary, a host that answers nothing.
    #
    # A probe that answered UP vetoes the clock. That case is real and worth
    # getting right: the host is fine and its collector is broken, which is an
    # amber "stale" -- shouting DOWN at a machine you are currently talking to
    # is how a dashboard loses its credibility.
    r = reach_state(host) if expect_up else None
    down_after = down_after_for(host)
    down_reason = None
    if stale and expect_up:
        if r and r["state"] == "down":
            down_reason = "unreachable"
        elif (not r or r["state"] != "up") and down_after and age > down_after:
            down_reason = "absent"

    # A jail its parent reports as stopped is not an outage, it is a decision
    # -- mercury keeps three jails stopped on purpose. Grey, not red, and never
    # down, whatever the probe or the clock says. Unless the jail is pushing
    # samples of its own right now, which beats anything said about it.
    #
    # The parent's last word stands even after the parent goes quiet. Nothing
    # starts a stopped jail on a host that is down, and the alternative is a
    # NAS outage adding one red row per jail it was deliberately not running.
    g = guest_for(host)
    vouched = guest_vouched(g, now)
    own_push = sample.get("source") == "push" and not stale
    stopped = bool(g and g["state"] in ("stopped", "absent") and not own_push)
    if stopped:
        down_reason = None
    # A running jail reported by its parent arrives fresh every poll, so
    # freshness proves only that the parent is up. Its own address is the jail's
    # proof of life, and a jail that stops answering it is down while its parent
    # keeps saying "running".
    elif (expect_up and sample.get("source") == "guest" and vouched
          and r and r["state"] == "down"):
        down_reason = "unreachable"

    virt_override = host_cfg(sample["host"]).get("virt")
    virt = virt_override or sample.get("virt") or ("jail" if g else None)
    # "parent": nothing of the jail's own is left to say, but a parent listing
    # it among its jails says it for it.
    virt_source = ("config" if virt_override
                   else "host" if sample.get("virt")
                   else "parent" if g else None)
    # Patch status is deliberately NOT part of this rollup. Resource pressure is
    # live and self-clearing; pending patches sit amber for a week and train you
    # to ignore amber. It gets its own badge, and "needs attention" in the header
    # stays a statement about CPU, memory and disk.
    overall = ("stopped" if stopped else "down" if down_reason
               else "stale" if stale else max(
        (cpu_status, mem_status, disk_status, storage_status), key=lambda s: _RANK[s]
    ))
    # A jail listed over the TrueNAS API has no readings to judge -- the API
    # gives none per jail -- so the rollup above can only say unknown. Its host
    # saying "running" and its own address answering is the whole of what can
    # be known about it, and it is a positive answer.
    if (overall == "unknown" and sample.get("source") == "guest" and vouched
            and g["state"] == "running" and r and r["state"] == "up"):
        overall = "ok"
    # A host with no collector has no readings to judge and no samples to go
    # stale. The probe is all that speaks for the machine itself.
    if sample.get("source") == "services":
        down_reason = "unreachable" if expect_up and r and r["state"] == "down" else None
        overall = ("down" if down_reason
                   else "ok" if r and r["state"] == "up" else "unknown")

    svcs, svc_severity = services_for(host, now)

    return {
        "host": sample["host"],
        "os": sample.get("os"),
        "source": sample.get("source", "push"),
        "ts": sample["ts"],
        "age_seconds": int(age),
        "stale": stale,
        # Every reading on this card is null because the samples behind them
        # have aged out, not because the host reported nulls. The difference
        # matters on the page: one is "we do not know", the other is "it could
        # not tell us", and only the first means the numbers are simply gone.
        "no_samples": bool(sample.get("no_samples")),
        "expect_up": expect_up,
        # None when the host is up or merely stale; else why it reads as down.
        "down_reason": down_reason,
        # What the prober last established, so a red card can be explained
        # from the API rather than taken on faith -- and so "we could not
        # probe it" is legible as itself rather than hiding inside "down".
        "reachability": r or {"state": "unknown", "detail":
                              "not probed" if expect_up else "not expected up"},
        "uptime_seconds": sample.get("uptime_seconds"),
        # The host's clock when it took this reading, beside `ts`, which is
        # when this server received it. Their difference is the host's clock
        # offset plus the collection and network delay -- not separable, so
        # given as one number. None from collectors that do not send it.
        "host_ts": sample.get("host_ts"),
        "receipt_minus_host_seconds": (int(sample["ts"] - sample["host_ts"])
                                       if sample.get("host_ts") and sample.get("ts") else None),
        # brief: over a line right now, but not for long enough to count.
        "cpu": {"pct": sample.get("cpu_pct"), "status": cpu_status,
                "brief": cpu_brief},
        "mem": {
            "pct": mem_pct,
            "used_bytes": sample.get("mem_used_bytes"),
            "total_bytes": sample.get("mem_total_bytes"),
            "status": mem_status,
        },
        "disk": {"worst_pct": worst_disk_pct, "status": disk_status, "mounts": disks},
        # What cpu, mem and each mount are measurements of, as the collector
        # declared it (issues #49, #65, #66). None from one that declares
        # nothing.
        "metric_basis": metric_basis(sample["host"], [d["mount"] for d in disks]),
        # ZFS pool health, scrubs and SMART, for any host that reports them:
        # TrueNAS over its API, a ZFS host through its collector. Counts
        # toward `status`, unlike fleet and patches; see storage_summary.
        "storage": storage,
        # The devices a console has adopted. None for everything that is not one.
        "fleet": fleet_summary(sample, th),
        # Per-metric diagnostics for a box polled over an API, where a fresh
        # report can still be missing CPU or memory: which, why, and when each
        # reading was measured. None for a pushing collector, whose sample is
        # measured as one.
        "telemetry": (truenas.telemetry(host)
                      if sample.get("source") == "truenas" else None),
        # The effective values, so an override can be confirmed from the API
        # rather than inferred from a card being a colour you did not expect.
        "thresholds": th,
        "patches": patch_summary(sample, now),
        # Derived from the OS string against a cached lookup, so it is computed
        # per request rather than stored per sample -- the answer changes with
        # the calendar, not with anything the host reports.
        "eol": eol_for(sample),
        "collector_version": sample.get("collector_version"),
        # "none", a hypervisor name, or None when nothing can tell.
        #
        # A config entry wins over the collector. Some hosts can never report it
        # -- TrueNAS is polled over its API and runs no collector at all -- and
        # on OpenBSD and NetBSD the detection is a DMI heuristic that an admin
        # may simply know better than. virt_source says which answered, so an
        # override is auditable rather than indistinguishable from a real
        # reading; is_vm stays tri-state either way.
        "virt": virt,
        "virt_source": virt_source,
        "is_vm": (None if not virt
                  else virt != "none" and virt not in CONTAINER_VIRTS),
        "is_container": (None if not virt else virt in CONTAINER_VIRTS),
        # The machine a jail or container runs on, from config only: a jail
        # cannot see its host's name, and guessing it from an address would be
        # wrong the first time two hosts share a subnet.
        "parent": host_cfg(sample["host"]).get("parent") or (g["parent"] if g else None),
        # What the parent says about this jail: running, stopped, or absent
        # from its latest report; whether it starts at boot. Null for anything
        # no parent has reported. `vouched` false means the parent has itself
        # gone quiet, so its word is old.
        "guest": ({"state": g["state"], "boot": (None if g["boot"] is None
                                                 else bool(g["boot"])),
                   "address": g["address"], "seen_at": g["seen_at"],
                   "vouched": vouched} if g else None),
        # What runs on the host, checked from here: an application answering,
        # a management controller reachable. A separate axis on purpose, never
        # folded into `status` -- that dot answers "is the machine up", and a
        # running host with a dead Plex is a true statement a red dot would
        # turn into a lie, while a green dot would hide the dead Plex. The
        # badge, the header count and the event log carry this instead.
        # Empty for every host nothing is configured against.
        "services": svcs,
        "services_severity": svc_severity,
        "status": overall,
    }


# ---------- HTTP ----------

# A client that went away. These surface from the response write rather than
# from the work, so they can land in any handler's `except Exception`.
CLIENT_GONE = (ConnectionResetError, BrokenPipeError,
               ConnectionAbortedError, TimeoutError)


class Handler(BaseHTTPRequestHandler):
    server_version = "netdash"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        if os.environ.get("NETDASH_VERBOSE"):
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _fail(self, code, where, e):
        """Answer an error, and say so in the log.

        log_message is silent unless NETDASH_VERBOSE, and BaseHTTPRequestHandler
        routes log_error through it, so before this every 4xx/5xx these handlers
        returned left no trace at all: a collector posting malformed JSON, or a
        database error, dropped a host off the dashboard with an empty journal.

        A disconnect is re-raised rather than answered -- the socket is already
        gone, so writing to it just produces a second exception. Server's
        handle_error logs it as one line."""
        if isinstance(e, CLIENT_GONE):
            raise
        sys.stderr.write("%s: %s: %s\n" % (where, type(e).__name__, e))
        return self._json(code, {"error": str(e)})

    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj))

    # -- POST /api/ingest, /api/host/<name>/ack, /api/host/<name>/unack --
    def do_POST(self):
        u = urlparse(self.path)
        path = u.path

        m = _ACK_PATH.match(path)
        if m:
            # The package rides in the query string rather than the path: names
            # carry dots, plus signs, colons and spaces, and one more path
            # segment to escape and match is one more way to get that wrong.
            # No package means the whole pending list, which is what the
            # "acknowledge all" link and every pre-existing caller send.
            pkg = (parse_qs(u.query).get("package") or [None])[0]
            return self._ack(m.group(1), m.group(2) or "patches",
                             m.group(3) == "ack", pkg)

        m = _FORGET_PATH.match(path)
        if m:
            return self._forget(m.group(1))

        if path != "/api/ingest":
            return self._json(404, {"error": "not found"})

        token = CFG.get("ingest_token") or ""
        if token and self.headers.get("X-Netdash-Token") != token:
            return self._json(401, {"error": "bad or missing X-Netdash-Token"})

        try:
            n = int(self.headers.get("Content-Length") or 0)
            if n <= 0 or n > 256 * 1024:
                return self._json(400, {"error": "bad content-length"})
            payload = json.loads(self.rfile.read(n))
        except Exception as e:
            return self._fail(400, "ingest: bad json", e)

        if not payload.get("host"):
            return self._json(400, {"error": "missing 'host'"})
        ingest_zpool(payload)

        try:
            db.insert_sample(CONN, payload, peer=self.client_address[0])
        except Exception as e:
            return self._fail(500, "ingest %s" % payload["host"], e)
        # After the parent's own sample, and never at its expense: a malformed
        # jail list is logged and dropped, the host's reading is already stored.
        try:
            ingest_jails(payload)
        except Exception as e:
            sys.stderr.write("ingest %s: jails dropped: %s\n" % (payload["host"], e))
        return self._json(200, {"ok": True, "host": payload["host"]})

    def _forget(self, host):
        """Drop a host from the fleet. The only way one ever leaves.

        Needed because nothing removes a host automatically any more: the
        register outlives the samples on purpose, so a decommissioned machine
        would otherwise sit red on the wall for ever. It is not a way to
        silence an outage -- a host that is still pushing re-registers itself
        on its very next sample, within a minute -- and the event log keeps
        the record either way.
        """
        try:
            if not db.forget_host(CONN, host):
                return self._json(404, {"error": "unknown host"})
            db.record_event(CONN, host, "host", None, "forgotten",
                            "removed from the dashboard")
        except Exception as e:
            return self._fail(500, "forget %s" % host, e)
        with REACH_LOCK:
            REACH.pop(host, None)
        return self._json(200, {"ok": True, "host": host})

    # No auth beyond what the rest of the dashboard has: this is a
    # click-a-button-on-the-page action, not a collector credential, and every
    # other host-facing route (/api/overview, /api/host/<name>) already trusts
    # anyone who can reach this server -- see the "trusted network only" note
    # in the README.
    def _ack(self, host, kind, acknowledge, package=None):
        try:
            samples = [s for s in db.latest_per_host(CONN) if s["host"] == host]
            if not samples:
                return self._json(404, {"error": "unknown host"})
            sample = samples[0]

            if kind == "eol":
                # There is one end-of-life fact per host, so naming a package
                # here is a caller that thinks it is doing something it is not.
                if package is not None:
                    return self._json(400, {"error": "an eol ack takes no package"})
                if acknowledge:
                    e = eol_for(sample)
                    # Same rule as patches: re-read the state here rather than
                    # trusting what the browser last rendered, so a page left
                    # open across a release going properly EOL cannot silence
                    # the red it has never shown.
                    if not e["ackable"]:
                        return self._json(
                            400, {"error": "nothing to acknowledge: not near end of life"})
                    db.ack_eol(CONN, host, e["status"], e.get("product"),
                               e.get("cycle"), e.get("eol_date"), int(time.time()))
                else:
                    db.unack_eol(CONN, host)
                return self._json(200, summarize(sample))

            if acknowledge:
                pp = patch_summary(sample, time.time())
                # Acknowledging is reviewing a specific pending state, not a
                # standing "never tell me about this host's patches again" --
                # there has to be something to review, and re-fetching it here
                # rather than trusting whatever the browser last rendered means
                # a stale page cannot ack a state that has since changed.
                if pp["status"] != "security":
                    return self._json(400, {"error": "nothing pending to acknowledge"})
                pending = [i["package"] for i in pp["entries"]]
                if package is not None:
                    # Same rule one level finer: the pending list is re-read
                    # here, so a page left open across a fix landing cannot
                    # acknowledge a package that is no longer pending -- which
                    # would leave a row behind to silence that package's next
                    # advisory, months from now, on nobody's decision.
                    if package not in pending:
                        return self._json(
                            400, {"error": "not pending on this host: %s" % package})
                    pending = [package]
                db.ack_patch(CONN, host, pending, int(time.time()))
            else:
                db.unack_patch(CONN, host, package)
        except Exception as e:
            return self._fail(500, "ack %s" % host, e)
        return self._json(200, summarize(sample))

    def _ups_detail(self, uid, q):
        try:
            mins = int((q.get("minutes") or ["1440"])[0])
        except ValueError:
            mins = 1440
        h = CFG.get("history") or {}
        ceiling = (int(h.get("keep_rollup_days") or 0) * 1440
                   if h.get("enabled") else 0) or CFG["retention_hours"] * 60
        mins = max(5, min(mins, max(ceiling, CFG["retention_hours"] * 60)))
        try:
            now = time.time()
            views = [v for v in ups_views(now, full=True) if v["id"] == uid]
            if not views:
                return self._json(404, {"error": "unknown ups"})
            since = now - mins * 60
            if mins <= CFG["retention_hours"] * 60:
                hist, resolution = db.ups_history(CONN, uid, since), "raw"
            else:
                hist, resolution = db.ups_rollup_series(CONN, uid, since), "hourly"
            return self._json(200, {
                "now": int(now), "current": views[0], "minutes": mins,
                "resolution": resolution, "retention_hours": CFG["retention_hours"],
                "history": hist,
                "events": db.recent_events(CONN, host=uid, kind="ups", limit=40),
            })
        except Exception as e:
            return self._fail(500, "ups %s" % uid, e)

    # -- GET --
    def do_GET(self):
        u = urlparse(self.path)
        path = u.path

        if path == "/api/overview":
            try:
                now = time.time()
                hosts = [summarize(s, now) for s in fleet_samples(now)]
                # A host is "behind" only against a version actually seen in this
                # fleet, and only when it reported one at all -- a host that has
                # not upgraded its collector yet reports nothing and must not be
                # confused with one running an old version.
                newest = newest_version(hosts)
                for h in hosts:
                    h["collector_outdated"] = bool(
                        h.get("collector_version") and _vparts(h["collector_version"]) < newest
                    )
                return self._json(200, {
                    "now": int(now),
                    "thresholds": CFG["thresholds"],
                    "collector_newest": ".".join(str(x) for x in newest) or None,
                    "hosts": hosts,
                    # Not hosts, and never counted as hosts: see nut.py.
                    "ups": ups_views(now),
                })
            except Exception as e:
                return self._fail(500, "overview", e)

        if path.startswith("/api/host/"):
            host = path[len("/api/host/"):]
            try:
                mins = int((parse_qs(u.query).get("minutes") or ["60"])[0])
            except ValueError:
                mins = 60
            h = CFG.get("history") or {}
            ceiling = (int(h.get("keep_rollup_days") or 0) * 1440
                       if h.get("enabled") else 0) or CFG["retention_hours"] * 60
            mins = max(5, min(mins, max(ceiling, CFG["retention_hours"] * 60)))
            samples = [s for s in fleet_samples() if s["host"] == host]
            if not samples:
                return self._json(404, {"error": "unknown host"})
            # Which store answers depends on how far back the question
            # reaches, not on a parameter the caller has to get right: ask for
            # a year and you get hourly points, ask for an hour and you get
            # every sample. The response says which, so a chart can label
            # itself honestly rather than implying 52-second detail it does
            # not have.
            raw_window = CFG["retention_hours"] * 60
            if mins <= raw_window:
                hist = db.history(CONN, host, mins * 60)
                for h in hist:
                    # Same precedence as summarize(): a stored percentage wins,
                    # and only a source that reported bytes falls through.
                    if h.get("mem_pct") is None:
                        if h.get("mem_total_bytes") and h.get("mem_used_bytes") is not None:
                            h["mem_pct"] = 100.0 * h["mem_used_bytes"] / h["mem_total_bytes"]
                        else:
                            h["mem_pct"] = None
                resolution = "raw"
            else:
                hist = db.rollup_series(CONN, host, time.time() - mins * 60)
                resolution = "hourly"
            # Disk picks its own resolution from the span and a point budget;
            # see disk_plan. CPU and memory above are untouched by it.
            cur = summarize(samples[0])
            disk_hist, disk_resolution, disk_meta = disk_view(
                host, mins, len(cur["disk"]["mounts"]))
            for m in cur["disk"]["mounts"]:
                m["projection"] = disk_projection(host, m["mount"])
            return self._json(200, {
                "now": int(time.time()),
                "thresholds": CFG["thresholds"],
                "current": cur,
                "resolution": resolution,
                "minutes": mins,
                "retention_hours": CFG["retention_hours"],
                "history": hist,
                "disk_history": disk_hist,
                "disk_resolution": disk_resolution,
                "disk_meta": disk_meta,
                "events": db.recent_events(CONN, host=host, limit=40),
            })

        if path == "/api/ups":
            try:
                return self._json(200, {"now": int(time.time()), "ups": ups_views()})
            except Exception as e:
                return self._fail(500, "ups", e)

        if path.startswith("/api/ups/"):
            return self._ups_detail(path[len("/api/ups/"):], parse_qs(u.query))

        if path == "/api/events":
            q = parse_qs(u.query)
            try:
                limit = max(1, min(int((q.get("limit") or ["100"])[0]), 500))
            except ValueError:
                limit = 100
            # A malformed `since` is refused rather than dropped: ignoring it
            # would answer "what happened overnight" with the whole log.
            try:
                since = int((q.get("since") or ["0"])[0]) or None
            except ValueError:
                return self._json(400, {"error": "since must be a unix timestamp"})
            # before=<ts>:<id>, the last event of the previous page.
            before = (q.get("before") or [""])[0] or None
            if before:
                try:
                    before = tuple(int(x) for x in before.split(":"))
                    assert len(before) == 2
                except (ValueError, AssertionError):
                    return self._json(400, {"error": "before must be <ts>:<id>"})
            try:
                events = db.recent_events(CONN, host=(q.get("host") or [None])[0],
                                          limit=limit, since=since,
                                          kind=(q.get("kind") or [None])[0],
                                          before=before)
            except Exception as e:
                return self._fail(500, "events", e)
            return self._json(200, {"now": int(time.time()), "events": events})

        if path == "/api/health":
            return self._json(200, {"ok": True, "hosts": len(db.known_hosts(CONN))})

        # static
        rel = "index.html" if path == "/" else path.lstrip("/")
        full = os.path.normpath(os.path.join(STATIC, rel))
        if not full.startswith(STATIC) or not os.path.isfile(full):
            return self._send(404, "not found", "text/plain; charset=utf-8")
        ctype = {
            ".html": "text/html; charset=utf-8",
            ".js": "application/javascript; charset=utf-8",
            ".css": "text/css; charset=utf-8",
            ".svg": "image/svg+xml",
            ".png": "image/png",
            ".ico": "image/x-icon",
        }.get(os.path.splitext(full)[1], "application/octet-stream")
        with open(full, "rb") as f:
            return self._send(200, f.read(), ctype)


class Server(ThreadingHTTPServer):
    """A client hanging up mid-request is routine here -- a wall-panel browser
    tab closed, a collector that hit its own timeout and walked away -- and says
    nothing about the server. socketserver's handle_error prints a full
    traceback for each one into a journal nothing rotates, so a flapping
    collector can bury real errors. These collapse to a single line; anything
    else keeps its traceback."""

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, CLIENT_GONE):
            addr = client_address[0] if isinstance(client_address, tuple) else client_address
            sys.stderr.write("client %s hung up mid-request (%s)\n"
                             % (addr, type(exc).__name__))
            return
        ThreadingHTTPServer.handle_error(self, request, client_address)


# ---------- background workers ----------

def eol_refresher():
    """Keep the endoflife.date cache warm, off the request path.

    Release dates move on the scale of months, so this is deliberately lazy:
    once at startup and then on a long timer. A failure keeps the previous
    cache rather than clearing it -- yesterday's copy of Debian's EOL date is
    still correct today.
    """
    cfg = CFG["eol"]
    interval = max(3600, int(cfg.get("refresh_hours") or 24) * 3600)
    while True:
        try:
            os_strings = [s.get("os") for s in db.latest_per_host(CONN)]
            eol.refresh(os_strings, cfg)
        except Exception as e:
            sys.stderr.write("eol refresh error: %s\n" % e)
        time.sleep(interval)


def pruner():
    while True:
        time.sleep(600)
        try:
            h = CFG.get("history") or {}
            db.prune(CONN, CFG["retention_hours"],
                     h.get("keep_rollup_days") if h.get("enabled") else None,
                     h.get("keep_event_days"), fold=bool(h.get("enabled")))
        except Exception as e:
            sys.stderr.write("prune error: %s\n" % e)


def checks_for(host):
    """Which probes to run against this host.

    Overridable per host because the right check is a property of the machine,
    not of the fleet: "banner:22" proves userspace is still being scheduled,
    but only on a host that actually runs sshd and greets on connect.
    """
    ov = host_cfg(host).get("checks")
    return ov or reach_cfg().get("checks") or ["icmp"]


def _probe_one(host, sample, cfg, now):
    """Probe one host and fold the result into REACH."""
    addr, addr_source = address_for(host, sample)
    if addr is None:
        state, via, detail = reach.ERROR, None, "no address: %s does not resolve" % host
    else:
        state, via, detail = reach.probe(
            addr, checks_for(host), float(cfg.get("timeout_seconds") or 2)
        )

    need = max(1, int(cfg.get("failures_before_down") or 2))
    with REACH_LOCK:
        prev = REACH.get(host) or {}
        fails = (prev.get("failures", 0) + 1) if state == reach.DOWN else 0
        REACH[host] = {
            # A single dropped packet is not an outage, so DOWN is held as
            # "unknown" until it repeats. The count is reported either way --
            # "1 of 2 failed probes" is exactly what you want to see on a card
            # that is about to turn red.
            "state": ("down" if fails >= need else
                      "up" if state == reach.UP else "unknown"),
            "probe": state,
            "failures": fails,
            "address": addr,
            "address_source": addr_source,
            "via": via,
            "detail": detail,
            "checked_at": int(now),
        }


def reach_prober():
    """Ask the hosts we have stopped hearing from whether they are still there.

    Only those. Probing the whole fleet every sweep would be traffic spent
    re-confirming what a fresh sample already proves -- a host that reported
    four seconds ago is up, and no ping is going to make that truer.

    Probing starts at half the staleness window rather than at the end of it,
    so by the time a host crosses into stale the verdict is already in hand and
    the card goes straight to red instead of sitting amber for another sweep
    while the prober catches up.
    """
    cfg = reach_cfg()
    interval = max(5, int(cfg.get("interval_seconds") or 30))
    while True:
        try:
            now = time.time()
            targets = []
            for sample in fleet_samples(now):
                host = sample["host"]
                if not expect_up_for(host):
                    continue
                # TrueNAS specifically, not polled devices in general. Its
                # silence is already an error this server logged, and probing
                # it would answer a question we did not have.
                #
                # The other appliances are deliberately NOT excluded. Knowing
                # the gateway and the hub are reachable on the interface you
                # actually use them on is the whole reason they are on this
                # dashboard, and for them a failed poll is the beginning of
                # that question rather than the end of it.
                if sample.get("source") == "truenas":
                    continue
                # A stopped jail is not expected to answer, and a probe that
                # says so would only be noise in the event log.
                g = guest_for(host)
                if (g and g["state"] in ("stopped", "absent")
                        and sample.get("source") != "push"):
                    continue
                # A jail its parent reports is always probed: its samples are
                # fresh because the parent is, which says nothing about the jail.
                # So is a host with no collector: there are no samples at all.
                if sample.get("source") in ("guest", "services"):
                    targets.append((host, sample))
                    continue
                if now - sample["ts"] < max(15, stale_after_for(host) / 2):
                    with REACH_LOCK:
                        REACH[host] = {"state": "up", "probe": reach.UP, "failures": 0,
                                       "address": None, "address_source": None,
                                       "via": "sample", "detail": "reporting normally",
                                       "checked_at": int(now)}
                    continue
                targets.append((host, sample))

            # A dead switch makes every host behind it a target at once, and
            # probing those serially at 2s each would take longer than the
            # sweep interval. Bounded so a large fleet cannot spawn a thread
            # per host either.
            if targets:
                with ThreadPoolExecutor(max_workers=min(8, len(targets))) as pool:
                    for host, sample in targets:
                        pool.submit(_probe_one, host, sample, cfg, now)

            # A forgotten host leaves a stale verdict behind. Nothing else
            # removes hosts now, so this is the only way an entry goes away.
            live = {s["host"] for s in fleet_samples()}
            with REACH_LOCK:
                for gone in set(REACH) - live:
                    del REACH[gone]
        except Exception as e:
            sys.stderr.write("reach probe error: %s\n" % e)
        time.sleep(interval)


def roller():
    """Fold raw samples into hourly and daily buckets, forever.

    Runs more often than hourly on purpose. Each pass folds only what arrived
    since the last, so running it four times an hour costs four cheap passes
    and means the current hour is never more than fifteen minutes stale on a
    chart -- rather than a graph whose right-hand end snaps into existence on
    the hour. Correctness does not depend on the interval: the pruner folds
    before it deletes, so a stalled roller delays the chart and loses nothing.
    """
    h = CFG.get("history") or {}
    interval = max(60, int(h.get("roll_seconds") or 900))
    while True:
        try:
            db.rollup(CONN, CFG["retention_hours"])
        except Exception as e:
            sys.stderr.write("rollup error: %s\n" % e)
        time.sleep(interval)


def storage_events(host, storage, last, now=None):
    """Log each pool, scrub and SMART check whose severity moved.

    Keyed (host, "storage:<key>"), seeded from the event log the way the host
    states are. The first sighting of a check after a restart, or ever, is
    recorded only if it is bad: a pool already DEGRADED when netdash first
    looks is worth a line, a healthy one is not news. "unknown" is never
    recorded -- it is the absence of a reading, not a state.
    """
    if not storage:
        return
    for c in storage.get("checks") or []:
        k = (host, "storage:" + c["key"])
        sev = c["severity"]
        if sev == "unknown":
            continue
        prev = last.get(k)
        if prev == sev or (prev is None and sev == "ok"):
            last[k] = sev
            continue
        db.record_event(CONN, host, k[1], prev, sev, c["detail"], ts=now)
        last[k] = sev


def _dims(view):
    """Each resource dimension the overall status is rolled up from, as
    name -> (status, measured, threshold-block). Disk is per mount, so a
    transition names the mount that crossed rather than "disk"."""
    th = view.get("thresholds") or {}
    out = {"cpu": (view["cpu"]["status"], view["cpu"]["pct"], th.get("cpu")),
           "memory": (view["mem"]["status"], view["mem"]["pct"], th.get("mem"))}
    for d in view["disk"]["mounts"]:
        out["disk " + d["mount"]] = (d["status"], d["pct"], th.get("disk"))
    st = view.get("storage")
    if st:
        out["storage"] = (st.get("status") or "unknown", None, None)
    return out


def _dim_text(name, status, pct, t):
    if pct is None:
        return "%s %s" % (name, status)
    if status in ("warning", "critical") and t:
        line = t["crit"] if status == "critical" else t["warn"]
        return "%s %.0f%% (%s at %g%%)" % (name, pct, status, line)
    if t:
        return "%s %.0f%% (under warning %g%%)" % (name, pct, t["warn"])
    return "%s %.0f%%" % (name, pct)


def status_cause(view, prev_dims=None):
    """Why a host's overall status is what it is, for the event log.

    The overall status is a rollup with two very different inputs: whether
    the host is there at all (down/stale/stopped), and how its resources are
    doing. An event has to explain the one that moved. Reachability detail
    used to be recorded for every transition, so a disk crossing critical
    read "not expected up" -- the host's travel policy, true and irrelevant
    (issue #45).
    """
    status = view["status"]
    r = view.get("reachability") or {}
    if status == "down":
        return "%s -- %s" % (view.get("down_reason") or "down",
                             r.get("detail") or "no answer")
    if status == "stopped":
        return "stopped, per its parent"
    if status == "stale":
        why = "no sample for %ds" % view["age_seconds"]
        if not view.get("expect_up"):
            return why + "; not expected to be reporting"
        return why + (" -- reachability: %s" % r["detail"] if r.get("detail") else "")

    dims = _dims(view)
    if prev_dims:
        # What moved: every dimension whose own level changed. Recovery names
        # what came back, with where it is now.
        moved = [k for k, v in dims.items()
                 if k in prev_dims and prev_dims[k][0] != v[0]]
        if moved:
            return "; ".join(_dim_text(k, *dims[k]) for k in moved)
    # Nothing to diff against (a restart, or back from stale/down): name what
    # holds the host at this level, or everything at once when it is clear.
    at = [k for k, v in dims.items() if v[0] == status]
    if status in ("warning", "critical") and at:
        return "; ".join(_dim_text(k, *dims[k]) for k in at)
    if status == "ok":
        return "reporting; all resources under warning"
    return None


def event_watcher():
    """Record status transitions, so an outage leaves a trace after it ends.

    Its own thread rather than a hook in the request path: the dashboard is a
    wall panel nobody is looking at during the outages that matter, and an
    event log that only records what happened while someone had a browser tab
    open is not a log.

    Seeded from the last recorded state per host so a deploy does not break the
    chain -- but a host first seen after a restart records nothing, because
    "the state changed" and "we have never looked before" are different claims
    and only one of them belongs in a log.
    """
    interval = max(15, int((CFG.get("history") or {}).get("watch_seconds") or 30))
    try:
        last = db.last_states(CONN)
    except Exception:
        last = {}
    try:
        last_storage = db.last_storage_states(CONN)
    except Exception:
        last_storage = {}
    last_dims = {}
    while True:
        try:
            for sample in fleet_samples():
                host = sample["host"]
                view = summarize(sample)
                storage_events(host, view.get("storage"), last_storage)
                now_state = view["status"]
                prev = last.get(host)
                # Only a reporting host's readings are worth diffing; the
                # numbers on a stale or down card are history.
                dims = (_dims(view) if now_state not in ("down", "stale", "stopped")
                        else None)
                if prev is None:
                    last[host] = now_state
                    last_dims[host] = dims
                    continue
                if now_state != prev:
                    db.record_event(CONN, host, "status", prev, now_state,
                                    status_cause(view, last_dims.get(host)))
                    last[host] = now_state
                last_dims[host] = dims
            live = {s["host"] for s in fleet_samples()}
            for gone in set(last) - live:
                del last[gone]
                last_dims.pop(gone, None)
        except Exception as e:
            sys.stderr.write("event watcher error: %s\n" % e)
        time.sleep(interval)


# Disk chart resolution. The span picks a starting tier; the budgets then step
# it coarser until the payload fits. Raw holds through 6 h (360 points a mount
# at one reading a minute), 5-minute maxima through 24 h (288), hourly maxima
# out to the raw retention window, and past it the daily rollups -- the only
# store left, which no tier here tries to second-guess.
#
# The budgets are what keep a fast collector or a host with dozens of mounts
# from shipping megabytes on a page that reloads every 30 seconds: a launchd
# Mac at 30 s gives 720 readings in 6 h, which steps to 5-minute buckets, and
# forty ZFS datasets over 24 h step from 5- to hourly maxima. A bucketed point
# is ~150 bytes of JSON, so the total caps disk at roughly 450 KB a refresh.
DISK_TIERS = ((360, 0), (1440, 300), (None, 3600))
DISK_LADDER = (0, 300, 900, 3600, 3 * 3600, 6 * 3600, 86400)
DISK_POINTS_PER_MOUNT = 400
DISK_POINTS_TOTAL = 3000
DISK_LABELS = {0: "raw", 300: "5min", 900: "15min", 3600: "hourly",
               3 * 3600: "3hourly", 6 * 3600: "6hourly", 86400: "daily"}


def disk_plan(minutes, retention_hours, raw_count, mounts):
    """The bucket length in seconds (0 = every reading) for a disk chart over
    `minutes`, or None when the span reaches past raw retention and only the
    daily rollups can answer."""
    if minutes > retention_hours * 60:
        return None
    start = next(b for lim, b in DISK_TIERS if lim is None or minutes <= lim)
    mounts = max(1, mounts)
    for b in DISK_LADDER[DISK_LADDER.index(start):]:
        est = raw_count if b == 0 else -(-minutes * 60 // b) + 1
        if est <= DISK_POINTS_PER_MOUNT and est * mounts <= DISK_POINTS_TOTAL:
            return b
    return DISK_LADDER[-1]


def disk_gap_seconds(bucket, typical):
    """How far apart two neighbouring points may be before the chart breaks the
    line rather than drawing it across silence. Raw: three missed readings, and
    never under five minutes, so a collector's jitter is not an outage. A
    bucketed chart breaks at a missing bucket, unless the host reports so
    rarely that an empty bucket is normal for it."""
    typical = typical or 60
    if not bucket:
        return int(max(300, 3 * typical))
    return int(max(1.5 * bucket, 3 * typical))


def disk_view(host, minutes, mounts, now=None):
    """(disk_history, disk_resolution, disk_meta) for the host-detail page."""
    now = int(time.time() if now is None else now)
    since = now - minutes * 60
    retention = CFG["retention_hours"]
    count, oldest = db.raw_extent(CONN, host, since)
    bucket = disk_plan(minutes, retention, count, mounts)
    typical = (now - oldest) / float(count - 1) if count > 1 else None
    if bucket is None:
        hist, bucket, source, typical = db.disk_daily(CONN, host, since), 86400, "daily_rollups", None
    else:
        hist, source = db.disk_history(CONN, host, since, bucket, now=now), "raw"
        if not bucket:
            gaps = sorted(b["ts"] - a["ts"] for pts in hist.values()
                          for a, b in zip(pts, pts[1:]))
            typical = gaps[len(gaps) // 2] if gaps else None
    resolution = DISK_LABELS[bucket]
    meta = {"resolution": resolution, "bucket_seconds": bucket or None,
            "aggregate": "max" if bucket else None, "source": source,
            "gap_seconds": disk_gap_seconds(bucket, typical),
            "retention_hours": retention,
            "points": sum(len(p) for p in hist.values()),
            "points_per_mount_max": DISK_POINTS_PER_MOUNT}
    return hist, resolution, meta


def disk_projection(host, mount, min_days=5):
    """Days until this mount hits 100%, from a least-squares fit of daily points.

    The whole point of keeping history. "78% full" is a fact you can already
    read off the card; "78% and climbing 1.4 points a day" is the one that
    tells you whether to act this week or this quarter.

    Returns None rather than a number whenever the fit would be dressing up
    noise as a forecast: fewer than min_days of data, a flat or falling trend,
    or a slope so shallow the answer is years away and therefore meaningless.
    """
    days = int((CFG.get("history") or {}).get("project_days") or 30)
    rows = [r for r in db.disk_series(CONN, host, time.time() - days * 86400)
            if r["mount"] == mount and r["pct_avg"] is not None]
    if len(rows) < min_days:
        return None
    x0 = rows[0]["ts"]
    xs = [(r["ts"] - x0) / 86400.0 for r in rows]
    ys = [r["pct_avg"] for r in rows]
    n = len(xs)
    mx, my = sum(xs) / n, sum(ys) / n
    denom = sum((x - mx) ** 2 for x in xs)
    if denom <= 0:
        return None
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / denom
    if slope <= 0.01:          # flat or shrinking: nothing to warn about
        return None
    remaining = 100.0 - ys[-1]
    if remaining <= 0:
        return {"slope_per_day": round(slope, 3), "days_to_full": 0, "days_observed": n}
    eta = remaining / slope
    if eta > 3650:             # a decade out is not a projection, it is noise
        return None
    return {"slope_per_day": round(slope, 3), "days_to_full": int(eta), "days_observed": n}


# Appliances: devices netdash polls over an API instead of hosts that install a
# collector and push. Keyed by the config block that configures one, which is
# also the `source` recorded on the sample.
#
# They are not merely collector-less servers. Neither the gateway nor the hub
# has a filesystem it will report, so a third of the card is permanently
# unknown -- which is the honest reading, and why nothing here invents a disk
# row to fill it. What they do have is the thing a push host cannot prove about
# itself: the poll only succeeds if something on the far end was scheduled to
# answer it.
APPLIANCES = {"truenas": truenas, "hubitat": hubitat, "unifi": unifi}


# Blocks that may be a list of boxes rather than one. Only modules whose caches
# are keyed per box belong here: hubitat and unifi keep one module-wide cache,
# so a second hub would be answered with the first one's update status.
MULTI_BOX = {"truenas"}


def appliance_configs(name):
    """The enabled boxes one appliance block configures.

    A `truenas` block is one box, or a list of them for a network with more
    than one -- a TrueNAS CORE and a FreeCORE are both "truenas", polled the
    same way and recorded under the same source, because to everything
    downstream (the prober exclusion included) they are the same kind of thing.
    """
    block = CFG.get(name) or {}
    if isinstance(block, list):
        if name not in MULTI_BOX:
            sys.stderr.write("config: %s takes one box, not a list; "
                             "polling only the first\n" % name)
            block = block[:1]
    else:
        block = [block]
    return [b for b in block if isinstance(b, dict) and b.get("enabled")]


def appliance_poller(name, module, cfg):
    interval = max(10, int(cfg.get("poll_seconds") or 60))
    # An unchanging failure repeats every interval into a journal nothing
    # rotates, so it is said once and again only when it changes -- the same
    # treatment the update checks give their own errors, for the same reason.
    # The first failure is always printed; silence here would look like a
    # working poller.
    last = None
    while True:
        try:
            payload = module.collect(cfg)
            if payload:
                db.insert_sample(CONN, payload, source=name)
                ingest_jails(payload)
            last = None
        except Exception as e:
            msg = str(e)[:200]
            if msg != last:
                sys.stderr.write("%s poll error (%s): %s\n"
                                 % (name, cfg.get("display_name") or cfg.get("host"), msg))
                last = msg
        time.sleep(interval)


def start_service_checks():
    """One worker per enabled check, and a word at startup about each one
    that cannot run -- a typo should be said once, out loud, not discovered
    as a grey row weeks later."""
    checks = service_checks()
    if not checks:
        return
    try:
        seen = set(db.known_hosts(CONN))
        last = db.last_service_states(CONN)
    except Exception:
        seen, last = set(), {}
    started = []
    for c in checks:
        if not c["host"]:
            sys.stderr.write("services: check %s names no host; it has no card "
                             "to appear on and is not run\n" % c["id"])
            continue
        if c["config_error"]:
            sys.stderr.write("services: check %s cannot run: %s\n"
                             % (c["id"], c["config_error"]))
            continue
        if not c["enabled"]:
            continue
        if c["host"] not in seen:
            sys.stderr.write("services: check %s is attached to %s, which has "
                             "never reported -- it gets a card of its own, with "
                             "no collector\n" % (c["id"], c["host"]))
        threading.Thread(target=service_worker,
                         args=(c, last.get("service:" + c["id"])),
                         daemon=True).start()
        started.append("%s->%s" % (c["id"], c["host"]))
    sys.stderr.write("service checks started (%s)\n" % (", ".join(started) or "none enabled"))


def main():
    global CFG, CONN
    cfg_path = os.environ.get("NETDASH_CONFIG") or os.path.join(HERE, "config.json")
    if not os.path.exists(cfg_path):
        sys.exit("config not found: %s (copy config.example.json)" % cfg_path)
    CFG = load_config(cfg_path)
    CONN = db.connect(CFG["db_path"])
    # Folds first: this runs before the roller's first pass, and after a long
    # outage everything it deletes is a sample the roller has not seen.
    db.prune(CONN, CFG["retention_hours"],
             fold=bool((CFG.get("history") or {}).get("enabled")))

    # A per-host block keyed by a hostname that never reports does nothing at
    # all, silently, and a typo looks exactly like a host not installed yet.
    # Say which, once, rather than leaving it to be discovered.
    configured = set(CFG.get("hosts") or {})
    if configured:
        # A host with no collector never reports, and is not a typo.
        unseen = sorted(configured - set(db.known_hosts(CONN))
                        - {c["host"] for c in service_checks() if c["enabled"]})
        if unseen:
            sys.stderr.write("config: per-host settings for hosts that have "
                             "never reported: %s\n" % ", ".join(unseen))

    threading.Thread(target=pruner, daemon=True).start()
    if reach_cfg().get("enabled"):
        checks = reach_cfg().get("checks") or []
        # Say up front whether the probes can actually run. ICMP is the one
        # that breaks quietly: the shipped systemd unit sets NoNewPrivileges,
        # which drops ping's file capabilities, so on a host without
        # unprivileged ICMP every probe returns "cannot run ping" -- which is
        # correctly treated as "unknown" rather than "down", and would
        # therefore fail by showing nothing at all. Better to say so at boot
        # than to have someone discover it during an outage.
        if "icmp" in checks:
            state, detail = reach.icmp("127.0.0.1", 2)
            if state == reach.ERROR:
                sys.stderr.write(
                    "reachability: icmp probes unusable (%s); relying on %s\n"
                    % (detail, ", ".join(c for c in checks if c != "icmp") or "nothing"))
        threading.Thread(target=reach_prober, daemon=True).start()
        sys.stderr.write("reachability prober started (%s)\n" % ", ".join(checks))
    if CFG["eol"].get("enabled"):
        threading.Thread(target=eol_refresher, daemon=True).start()
        sys.stderr.write("eol lookups enabled (endoflife.date)\n")
    if (CFG.get("history") or {}).get("enabled"):
        threading.Thread(target=roller, daemon=True).start()
        threading.Thread(target=event_watcher, daemon=True).start()
        sys.stderr.write("history: rollups + event log enabled\n")

    # Off the main thread: it reads the database, and the roller started just
    # above holds the database lock through its first pass. Called inline,
    # that kept the dashboard off the network for over a minute per restart.
    threading.Thread(target=start_service_checks, daemon=True).start()

    threading.Thread(target=start_ups_pollers, daemon=True).start()

    for name, module in sorted(APPLIANCES.items()):
        for cfg in appliance_configs(name):
            threading.Thread(target=appliance_poller, args=(name, module, cfg),
                             daemon=True).start()
            sys.stderr.write("%s poller started (%s)\n"
                             % (name, cfg.get("display_name") or cfg.get("host")))

    srv = Server((CFG["bind_host"], CFG["bind_port"]), Handler)
    sys.stderr.write("netdash listening on %s:%s\n" % (CFG["bind_host"], CFG["bind_port"]))
    srv.serve_forever()


if __name__ == "__main__":
    main()
