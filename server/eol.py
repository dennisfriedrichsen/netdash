"""Is a host's OS still supported? Answered from endoflife.date.

This is a different question from the patch badge, and the reason it exists is
TrueNAS CORE: a box that will never report a pending update again, because
there will never be another one. "0 updates pending" and "abandoned upstream"
look identical from inside the machine.

Nothing about the fleet leaves the network. The only outbound traffic is a
plain GET of a public product file (`/api/v1/products/debian`), fetched on a
slow schedule; the OS strings are matched against it locally. The server never
tells endoflife.date what it runs.

HTTP happens only on the refresh thread, never in a request handler: a
dashboard poll must not block on somebody else's API, and an unreachable
endoflife.date must leave the badge *unknown* rather than the page hanging.
"""

import json
import re
import ssl
import sys
import time
import urllib.request
from datetime import date, datetime

API = "https://endoflife.date/api/v1/products/%s"

# OS string -> (endoflife.date product, version). The version is whatever the
# collector reported; matching it to a release cycle is done separately, since
# the two are spelled differently on nearly every platform.
_RULES = [
    # Raspbian IS Debian, and reports a Debian version. Must precede the Debian
    # rule only because its own name comes first in the string.
    (re.compile(r"^Raspbian\b.*?(\d[\d.]*)", re.I), "debian"),
    (re.compile(r"^Debian\b.*?(\d[\d.]*)", re.I), "debian"),
    (re.compile(r"^Ubuntu\s+(\d+\.\d+(?:\.\d+)?)", re.I), "ubuntu"),
    (re.compile(r"^Fedora\b.*?(\d+)", re.I), "fedora"),
    # RHEL rebuilds: the cycle is the major ("10"), the reported version a
    # minor ("10.3"). See _MINOR_FOLLOWS_MAJOR for why that difference matters.
    (re.compile(r"^AlmaLinux\s+(\d[\d.]*)", re.I), "almalinux"),
    (re.compile(r"^Rocky\s+Linux\s+(\d[\d.]*)", re.I), "rocky-linux"),
    (re.compile(r"^Alpine\s+Linux\s+v?(\d[\d.]*)", re.I), "alpine-linux"),
    (re.compile(r"^FreeBSD\s+(\d[\d.]*)", re.I), "freebsd"),
    (re.compile(r"^OpenBSD\s+(\d[\d.]*)", re.I), "openbsd"),
    (re.compile(r"^NetBSD\s+(\d[\d.]*)", re.I), "netbsd"),
    (re.compile(r"^macOS\s+(\d[\d.]*)", re.I), "macos"),
    (re.compile(r"^openSUSE\s+Leap\s+(\d[\d.]*)", re.I), "opensuse"),
    (re.compile(r"^Slackware\s+(\d[\d.]*)", re.I), "slackware"),
]

# Rolling releases have no cycle to go end-of-life. Saying "unknown" for them
# would be a permanent unanswerable question on the card; "rolling" is the
# actual answer.
_ROLLING = [re.compile(p, re.I) for p in (r"^Arch\s+Linux", r"^openSUSE\s+Tumbleweed",
                                          r"^openSUSE\s+Slowroll")]

# endoflife.date's "eoes" (extended) phase is, for every product netdash
# matches, something bought: Ubuntu Pro ESM, Freexian's Debian ELTS. A stock
# install gets none of it, so it never counts unless server.json lists the
# product in eol.extended_support -- a statement that this fleet has paid for
# it. Debian used to be allowlisted here, back when its eolFrom marked the
# Security Team's handover to the free LTS Team; upstream now puts the end of
# that free LTS in eolFrom and commercial ELTS in eoesFrom, and trusting the
# latter silently added five years (issue #42).

# Products where a major release is supported as a line, but only its newest
# minor gets fixes: AlmaLinux 9.4 stops receiving updates the day 9.5 ships,
# and `dnf upgrade` is what moves a host along. The cycle date therefore holds
# only for a host that keeps up, which the result says rather than implies.
_MINOR_FOLLOWS_MAJOR = {"almalinux", "rocky-linux"}

# product -> {"ts": fetched_at, "releases": [...]}
_CACHE = {}
_ERRORS = {}


def parse_os(os_string):
    """'Ubuntu 24.04.4 LTS (x86_64)' -> ('ubuntu', '24.04.4')."""
    s = (os_string or "").strip()
    for pat in _ROLLING:
        if pat.search(s):
            return ("rolling", None)
    for pat, product in _RULES:
        m = pat.search(s)
        if m:
            return (product, m.group(1))
    return (None, None)


def match_release(releases, version):
    """Find the cycle a reported version belongs to.

    Platforms spell the same thing differently, so the reported version is
    trimmed component by component until a cycle matches -- longest first:
      Ubuntu  24.04.4 -> 24.04     (cycles are two components)
      NetBSD  11.0    -> 11        (cycles are one)
      macOS   26.6.2  -> 26
      FreeBSD 15.1    -> 15.1      (both "15.1" and "15" exist; the exact one wins)
    """
    by_name = {r.get("name"): r for r in releases or []}
    parts = str(version or "").split(".")
    for n in range(len(parts), 0, -1):
        cand = ".".join(parts[:n])
        if cand in by_name:
            return by_name[cand]
    return None


def _fetch(product, timeout=20):
    ctx = ssl.create_default_context()
    req = urllib.request.Request(API % product, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout, context=ctx) as r:
        return json.loads(r.read())["result"]["releases"]


def refresh(os_strings, cfg):
    """Fetch the products this fleet actually needs. Called off the request path."""
    wanted = set()
    for s in os_strings:
        product, _ = parse_os(s)
        if product and product != "rolling":
            wanted.add(product)
    ttl = int(cfg.get("refresh_hours") or 24) * 3600
    now = time.time()
    for product in sorted(wanted):
        hit = _CACHE.get(product)
        if hit and now - hit["ts"] < ttl:
            continue
        try:
            _CACHE[product] = {"ts": now, "releases": _fetch(product)}
            _ERRORS.pop(product, None)
        except Exception as e:
            # Said once per product, and again only when the error changes: this
            # runs forever on a timer into a journal nothing rotates. A stale
            # cache entry is kept and keeps being used -- release dates change
            # on the scale of months, so yesterday's copy is still right.
            msg = "%s: %s" % (type(e).__name__, str(e)[:150])
            if _ERRORS.get(product) != msg:
                sys.stderr.write("eol: cannot refresh %s: %s\n" % (product, msg))
                _ERRORS[product] = msg


def _override(os_string, overrides):
    """Longest matching prefix from the config wins."""
    best = None
    for prefix, value in (overrides or {}).items():
        if os_string and os_string.startswith(prefix):
            if best is None or len(prefix) > len(best[0]):
                best = (prefix, value)
    return best


def lookup(os_string, cfg, today=None):
    """Cache-only. Returns the shape the UI consumes; never performs I/O."""
    today = today or date.today()
    warn_days = int(cfg.get("warn_days") or 90)

    # An admin's explicit statement beats the database, and is the only way to
    # answer for a product endoflife.date does not track. TrueNAS CORE is the
    # case in point: the `truenas` product covers SCALE only (23.10 onward), so
    # CORE 13.0 has no cycle to match and would otherwise read "unknown"
    # forever -- on the very box whose abandonment prompted all this.
    ov = _override(os_string, cfg.get("overrides"))
    if ov:
        prefix, value = ov
        eol_date = None if value is True else str(value)
        is_eol = True if value is True else str(value) <= today.isoformat()
        return {"status": "eol" if is_eol else "supported", "source": "config",
                "product": prefix, "cycle": None, "eol_date": eol_date,
                "days_left": None}

    product, version = parse_os(os_string)
    if product == "rolling":
        return {"status": "rolling", "source": "rolling", "product": None,
                "cycle": None, "eol_date": None, "days_left": None}
    if not product:
        return _unknown()

    hit = _CACHE.get(product)
    if not hit:
        return _unknown(product)
    rel = match_release(hit["releases"], version)
    if not rel:
        return _unknown(product)

    # Free support ends at eolFrom. eoesFrom, where a product has one, is a
    # paid phase (see extended_support above) and counts only when this fleet
    # says it has bought it -- and then the result says "extended" so the
    # badge can never pass a paid contract off as the distribution's own.
    extended = set(cfg.get("extended_support") or ())
    if product in extended and rel.get("eoesFrom"):
        is_eol, eol_from, coverage = bool(rel.get("isEoes")), rel.get("eoesFrom"), "extended"
    else:
        is_eol, eol_from, coverage = bool(rel.get("isEol")), rel.get("eolFrom"), "standard"

    # isEol/isEoes are precomputed upstream, so no date arithmetic is needed
    # for the verdict itself -- only for "how long left".
    if is_eol:
        status, days = "eol", None
    elif not eol_from:
        # Known cycle, no announced end date -- macOS and NetBSD are both like
        # this. Supported, with nothing to count down to.
        status, days = "supported", None
    else:
        days = (datetime.strptime(eol_from, "%Y-%m-%d").date() - today).days
        status = "eol_soon" if days <= warn_days else "supported"

    # Which phase of support the release is in today. "security" is past
    # eoasFrom: still patched, no longer maintained otherwise (Debian's LTS
    # Team, AlmaLinux 8). "extended" is running on the paid phase.
    if status == "eol":
        phase = None
    elif coverage == "extended" and rel.get("isEol"):
        phase = "extended"
    elif rel.get("isEoas"):
        phase = "security"
    else:
        phase = "active"

    out = {"status": status, "source": "endoflife.date", "product": product,
           "cycle": rel.get("name"), "eol_date": eol_from, "days_left": days,
           "coverage": coverage, "phase": phase,
           # The paid phase this fleet has not claimed: shown as context, so
           # "EOL" on a box that could buy five more years says so.
           "extended_until": (rel.get("eoesFrom") if coverage == "standard"
                              else None)}
    if product in _MINOR_FOLLOWS_MAJOR:
        latest = (rel.get("latest") or {}).get("name")
        out["scope"] = "major"
        out["superseded_by"] = (latest if latest and _ver_lt(version, latest)
                                else None)
    return out


def _ver_lt(a, b):
    """'9.4' < '9.10', numerically. Anything unparsable compares as not-less."""
    try:
        return [int(x) for x in str(a).split(".")] < [int(x) for x in str(b).split(".")]
    except ValueError:
        return False


def _unknown(product=None):
    return {"status": "unknown", "source": None, "product": product,
            "cycle": None, "eol_date": None, "days_left": None}
