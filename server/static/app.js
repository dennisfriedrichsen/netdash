/* netdash dashboard. No libraries -- plain DOM + inline SVG sparklines. */
'use strict';

var REFRESH_MS = 30000;
var root = document.getElementById('root');
var metaEl = document.getElementById('meta');
var titleEl = document.getElementById('title');
var tipEl = document.getElementById('tip');
var timer = null;

/* Status is never colour alone: every chip carries a glyph and a word too. */
var STATUS = {
  ok:       { css: 'var(--st-ok)',   glyph: '✓', label: 'OK' },
  warning:  { css: 'var(--st-warn)', glyph: '▲', label: 'Warn' },
  critical: { css: 'var(--st-crit)', glyph: '✕', label: 'Crit' },
  /* Not answering. Ranked above Crit and coloured with it: a host at 99% disk
     is a problem you can still log in and fix. */
  down:     { css: 'var(--st-crit)', glyph: '!', label: 'DOWN' },
  /* Amber, not grey. This used to share the muted grey with 'n/a', which meant
     a hard-locked VM and a metric a collector cannot read looked identical --
     and grey is the colour you scan past. Silence from a host that is supposed
     to be reporting is not an absence of information, it IS information. */
  stale:    { css: 'var(--st-warn)', glyph: '⋯', label: 'Stale' },
  /* The one silence that is genuinely uninteresting: a host configured with
     expect_up:false -- a laptop that is closed for the night. Keeps the grey
     that 'stale' just gave up. */
  away:     { css: 'var(--st-none)', glyph: '⋯', label: 'Away' },
  /* A jail its host reports as stopped. Grey for the same reason as 'away':
     it is a decision, not a fault -- mercury keeps three jails stopped on
     purpose, and three red rows would teach you to ignore red. */
  stopped:  { css: 'var(--st-none)', glyph: '■', label: 'Stopped' },
  unknown:  { css: 'var(--st-none)', glyph: '–', label: 'n/a' }
};
function st(k) { return STATUS[k] || STATUS.unknown; }

/* The compact row's version: a fragment, not a sentence. Forty hosts on one
   screen means this shares a line with a name and a status dot, and the full
   explanation is one hover or one click away on the card. */
function reachShort(h) {
  var r = h.reachability || {};
  if (h.status === 'stopped') return stoppedText(h, true);
  if (h.down_reason === 'unreachable') {
    /* A failed service check is a different diagnosis from silence, and a
       far more actionable one: the machine is there, its kernel is answering,
       and nothing on it is being scheduled. Read off `via` rather than
       sniffing the detail string for words. */
    if ((r.via || '').indexOf('banner:') === 0) {
      /* Down on a banner check means every service check was silent while
         the kernel answered. Whether that is all of userspace is in the
         detail, and depends on how many services were asked. */
      return 'services silent — kernel up';
    }
    return 'no reply' + (r.address ? ' from ' + r.address : '');
  }
  if (h.down_reason === 'absent') {
    return 'silent ' + fmtDur(h.age_seconds) + ', unconfirmed';
  }
  if (h.stale && r.state === 'up') return 'answering, not reporting';
  return null;
}

/* Host-level status needs one thing the metric-level statuses do not: whether
   this host was ever expected to be reporting. Same 'stale' from the server,
   two different meanings on the wall. */
function hostStyle(h) {
  if (h.status === 'stale' && !h.expect_up) return STATUS.away;
  return st(h.status);
}

/* Why this host reads the way it does, in one line -- the sentence you want
   under a red card at 03:00 rather than a colour you have to interpret. */
/* Whose word it is, and how it knows. "absent" is a jail its host listed
   before and has stopped listing: on a plain FreeBSD host jls shows running
   jails only, so that is what stopping one looks like from outside. */
function stoppedText(h, brief) {
  var g = h.guest || {}, on = h.parent ? ' on ' + h.parent : '';
  if (brief) return 'stopped' + on;
  return (g.state === 'absent'
    ? 'not running' + on + ' — no longer in its jail list'
    : 'stopped' + on) +
    (g.boot === true ? ', though set to start at boot' : '');
}

function reachText(h) {
  var r = h.reachability || {};
  if (h.status === 'stopped') return stoppedText(h, false);
  if (h.down_reason === 'unreachable') {
    return 'unreachable — ' + (r.detail || 'no answer') +
           (r.address ? ' (' + r.address + ')' : '');
  }
  if (h.down_reason === 'absent') {
    /* The clock got here, not a probe. Say so: "nothing has confirmed this"
       is a materially weaker claim than "it did not answer", and the
       difference changes what you go and check. */
    return 'no sample for ' + fmtDur(h.age_seconds) + ' and nothing could ' +
           'confirm it — ' + (r.detail || 'not probed');
  }
  if (h.stale && r.state === 'up') {
    /* The genuinely useful case the dashboard could not express before: the
       machine is fine, its collector is not. */
    return 'host answers (' + (r.via || 'probe') + ') but is not reporting — ' +
           'check the collector';
  }
  if (h.stale && !h.expect_up) return 'not expected to be reporting';
  if (h.stale) return 'no sample — ' + (r.detail || 'not probed yet');
  return null;
}

/* Patch status is its own axis, never folded into the host status above:
   resource pressure is live and self-clearing, pending patches sit amber for a
   week. Same rule about colour though -- the word carries the meaning, and the
   four words are all different, so the palette is decoration. */
var PATCH = {
  security: { css: 'var(--st-crit)', glyph: '✕' },
  /* Installed but not running yet. Distinct from 'updates' because the work is
     done and only a reboot is outstanding, and emphatically distinct from
     'ok' -- the package database is clean while the old code still runs. */
  reboot:   { css: 'var(--st-crit)', glyph: '⭮' },
  updates:  { css: 'var(--st-warn)', glyph: '▲' },
  ok:       { css: 'var(--st-ok)',   glyph: '✓' },
  unknown:  { css: 'var(--st-none)', glyph: '–' }
};

/* The state the badge shows, which is patch_summary's status with one
   exception: a fully acknowledged security list on a host that still needs a
   reboot reads 'reboot'. The ack silenced the packages, never the reboot, and
   muting the whole badge hid it -- cerium sat at a grey "9 security" on
   p6 with p7 installed. Display only: the status itself stays 'security', so
   the ack rows keyed on it still render and un-acknowledging still works. A
   partly reviewed list, or one with unnamed items, is not acknowledged and so
   stays security-first. */
function patchShown(p) {
  if (!p) return 'unknown';
  if (p.status === 'security' && p.acknowledged && p.reboot_required) return 'reboot';
  return p.status || 'unknown';
}

/* Nothing here needs the eye: up to date, or a security list every item of
   which has been reviewed. */
function patchQuiet(p) {
  var shown = patchShown(p);
  return shown === 'ok' || (shown === 'security' && p.acknowledged);
}

/* An acknowledged security state keeps its glyph -- it is still that many
   issues in those packages, an ack does not make that untrue -- but drops to
   the same muted colour as 'unknown', since it no longer needs the eye. Only
   'security' is ever acknowledged (see patch_summary in app.py), so nothing
   else is affected. */
function patchStyle(p) {
  var shown = patchShown(p);
  var s = PATCH[shown] || PATCH.unknown;
  if (shown === 'security' && p.acknowledged) return { css: 'var(--st-none)', glyph: s.glyph };
  return s;
}

/* Package names in reading order: case-insensitive, for Array.sort. */
function byName(a, b) {
  return String(a).localeCompare(String(b), undefined, { sensitivity: 'base' });
}

function patchText(p) {
  if (!p) return 'not checked';
  var shown = patchShown(p);
  /* A staged freebsd-update rides in the security count so the card still asks
     for attention, but it is not a vulnerable package: plexserver's "17
     security" was 16 packages and one stage (issue #63). */
  if (shown === 'security' && p.staged) {
    var vp = p.staged.vulnerable_packages;
    return vp ? vp + ' security + base stage' : 'base update staged';
  }
  if (shown === 'security') return p.security + ' security';
  if (shown === 'reboot') return 'reboot required';
  var plan = p.plan || {};
  if (p.status === 'updates') {
    var n = p.other || 0;
    var t = n + ' update' + (n === 1 ? '' : 's');
    /* The catalogue count beside the solver's, when they differ: 24 older
       packages of which the solver would upgrade 23 (issue #59). */
    var sv = plan.solver;
    if (sv && sv.status === 'ok' && sv.upgrades !== null && sv.upgrades !== undefined &&
        sv.upgrades !== n) t += ' (' + sv.upgrades + ' installable)';
    return t;
  }
  if (p.status === 'ok') {
    /* Same-version rebuilds pkgin would reinstall: not upgrades, not
       vulnerabilities, but work the plan holds (issue #60). */
    if (plan.refreshes) return 'no upgrades · ' + plan.refreshes + ' refresh' + (plan.refreshes === 1 ? '' : 'es');
    return 'up to date';
  }
  /* Very different unknowns, and the difference is the whole point: one host
     has never been checked, one was checked so long ago that the answer is no
     longer worth believing, one was checked before it last rebooted -- the
     common case of patching a box, where the old answer describes a machine
     that is gone -- and one was checked a minute ago and could not audit.
     Read off the server's reason, never inferred from a timestamp being
     there: a fresh failed audit once read "check stale" (issue #54). None of
     them is "up to date". */
  var r = p.unknown_reason ||
    (p.predates_boot ? 'predates_boot' : p.checked_at ? 'stale' : 'never');
  var lk = p.last_known;
  /* A reading that is no longer current still says what it last found, as
     history: "stale · last 2 security", never "2 security". */
  var last = lk && lk.security ? ' · last ' + lk.security + ' security' : '';
  if (r === 'predates_boot') return 'checked before reboot' + last;
  /* Packages or indexes changed after the check: the old answer is history
     until a new one arrives (issues #55, #56). */
  if (r === 'invalidated') {
    /* Whether a new answer is on its way, or why not. */
    var rs = reassessState(p);
    return 'changed since check' +
      (rs === 'running' ? ' · re-checking'
       : rs === 'failed' || rs === 'unfinished' || rs === 'launch_failed' ? ' · re-check failed'
       : '') + last;
  }
  /* Stale because nothing runs the check is its own, fixable, cause. */
  if (r === 'stale' && p.checker && p.checker.scheduled === false) {
    return 'check not scheduled' + last;
  }
  if (r === 'stale') return 'check stale' + last;
  if (r === 'audit_failed') return 'audit failed';
  if (r === 'unaudited') return 'security unaudited';
  if (r === 'uncounted') return 'nothing counted';
  return 'not checked';
}

/* What the security audit covered, for the tooltip. Only "unsupported" is a
   platform without a classification; a null count alone never says so. */
function auditText(p) {
  switch (p.audit) {
    case 'unsupported': return 'no security classification on this platform';
    case 'failed':      return 'security audit did not run this time — not a clean result';
    case 'partial':     return 'package audit failed; the count is base-system patches only';
    case 'ok':          return null;
    default:
      /* A server older than the audit field: a count is an audit's answer. */
      if (p.security !== null && p.security !== undefined) return null;
      return 'whether security was audited is not reported (older patch check)';
  }
}

function patchTitle(p) {
  if (!p || !p.checked_at) {
    return 'No patch check has run on this host yet — run netdash-patchcheck.';
  }
  var bits = [];
  var lk = p.last_known;
  if (lk) {
    /* Dated and in the past tense: old findings are not proof those packages
       are still vulnerable, nor that they were fixed. */
    bits.push('scan ' + (p.freshness === 'predates_boot' ? 'predates the last boot'
                         : p.freshness === 'invalidated'
                           ? 'outdated by ' + invalidatedBy(p) + ' changed since it ran'
                           : 'stale') +
              ' — last scan, ' + fmtAge(lk.age_seconds) + ', found ' +
              (lk.security === null || lk.security === undefined
                ? 'no security count' : lk.security + ' security') +
              (lk.packages && lk.packages.length ? ' (' + lk.packages.join(', ') + ')' : '') +
              '; not current, and not cleared');
  } else if (p.security !== null && p.security !== undefined) {
    bits.push(p.security + ' security');
  }
  var rt = p.freshness === 'invalidated' ? reassessText(p) : null;
  if (rt) bits.push(rt);
  var at = auditText(p);
  if (at) bits.push(at);
  if (p.other !== null && p.other !== undefined && !lk) bits.push(p.other + ' other');
  /* Worth saying even when something else is already pending: updates that are
     installed but not running are invisible to the package database. */
  if (p.packages && !lk) bits.push(p.packages);
  if (p.reboot_required) bits.push('reboot required for installed updates');
  bits.push('checked ' + fmtAge(p.age_seconds));
  if (p.predates_boot) {
    bits.push('which was before this host last booted, so it describes the ' +
              'machine as it was beforehand — the next check will say');
  }
  if (p.source) bits.push('via ' + p.source);
  if (p.detail) bits.push(p.detail);
  patchMoreBits(p).forEach(function (b) { bits.push(b); });
  if (p.acknowledged) {
    bits.push('acknowledged ' + fmtAge(Math.floor(Date.now() / 1000) - p.acked_at));
  } else if (p.acked_count) {
    /* A partly reviewed list still reads as red, so this is where the work
       already done gets its credit -- and where "why is that still red when I
       acknowledged it" is answered without opening the host. */
    bits.push(p.acked_count + ' of ' + (p.entries ? p.entries.length : p.security) +
              ' acknowledged');
  }
  if (p.unnamed_count) {
    bits.push(p.unnamed_count + ' not named by the check');
  }
  var ck = p.checker || {};
  if (ck.scheduled === false) {
    bits.push('the patch check is installed but nothing schedules it — re-run install.sh');
  }
  if (ck.build === 'other') {
    bits.push('this host\'s patch check is not the build this server ships, whatever ' +
              'its version says — re-run install.sh to update it');
  } else if (ck.build === 'unreported') {
    bits.push('this host\'s patch check predates build reporting — re-run install.sh to verify it');
  }
  return bits.join(' · ');
}

function reassessState(p) {
  var ra = p.assessment && p.assessment.reassessment;
  return ra ? ra.state : null;
}

/* The collector's re-check of an invalidated answer, for the tooltip. */
function reassessText(p) {
  var ra = p.assessment && p.assessment.reassessment;
  if (!ra) return null;
  var at = ra.started_at ? ' ' + fmtAge(Math.floor(Date.now() / 1000) - ra.started_at) : '';
  switch (ra.state) {
    case 'running':       return 're-check started' + at + ', not finished yet';
    case 'ok':            return 're-check' + at + ' finished, and the packages changed again since';
    case 'failed':        return 're-check' + at + ' failed (exit ' + ra.exit + ') — run netdash-patchcheck by hand to see why';
    case 'unfinished':    return 're-check' + at + ' never finished — it was killed or hung; the daily check will still run';
    case 'launch_failed': return 'the re-check could not be started' + at + ' — the daily check will still run';
    case 'unavailable':   return 'no patch check found to re-run — the answer waits for the daily check';
    case 'off':           return 're-checking is off (NETDASH_PATCH_REASSESS=no) — the answer waits for the daily check';
    default:              return null;
  }
}

function invalidatedBy(p) {
  var by = (p.assessment && p.assessment.invalidated_by) || [];
  var words = by.map(function (w) {
    return w === 'installed' ? 'installed packages' : w === 'index' ? 'package indexes' : w;
  });
  return words.length ? words.join(' and ') : 'packages';
}

/* What the answer rests on, for the tooltip: the solver beside the catalogue,
   pkgin's refreshes, a staged base update's contents, when each input was last
   confirmed current, and which parts of the system the check covers at all.
   Every one is absent from an older check and then says nothing. */
function patchMoreBits(p) {
  var out = [];
  var plan = p.plan;
  if (plan) {
    if (plan.basis === 'catalog') {
      out.push('update count: installed packages older than the repository\u2019s ' +
               'version (installability not assessed by that count)');
    }
    var sv = plan.solver;
    if (sv) {
      if (sv.status === 'ok') {
        out.push('the dependency solver would upgrade ' + sv.upgrades +
                 (sv.held_back && sv.held_back.length
                   ? ', holding back ' + sv.held_back.join(', ') : '') +
                 (sv.installs ? ', install ' + sv.installs + ' new' : '') +
                 (sv.reinstalls ? ', reinstall ' + sv.reinstalls : '') +
                 (sv.removals ? ', remove ' + sv.removals : ''));
      } else {
        out.push('the dependency solver could not be asked — installable count unknown');
      }
    }
    if (plan.refreshes !== undefined && plan.refreshes !== null) {
      if (plan.refreshes) {
        out.push(plan.refreshes + ' same-version refresh' + (plan.refreshes === 1 ? '' : 'es') +
                 ' (' + (plan.refresh_names || []).join(', ') + ') — rebuilds, not ' +
                 'upgrades or vulnerabilities');
      }
      if (plan.installs) out.push('the plan also installs ' + plan.installs + ' new package' + (plan.installs === 1 ? '' : 's'));
      if (plan.removals) out.push('the plan also removes ' + plan.removals);
    }
  }
  var sg = p.staged;
  if (sg) {
    if (sg.status === 'ok') {
      var bc = sg.by_component || {};
      out.push('staged freebsd-update: ' + sg.paths + ' paths (' + bc.src + ' source, ' +
               bc.config + ' config, ' + bc.runtime + ' runtime) — not a vulnerable ' +
               'package; whether it is still needed has not been reconciled');
    } else {
      out.push('staged freebsd-update whose index could not be read or verified — reconcile by hand');
    }
  }
  var inp = p.inputs || {};
  [['index', 'package index'], ['security_feed', 'vulnerability feed']].forEach(function (kv) {
    var i = inp[kv[0]];
    if (!i) return;
    var when = i.confirmed_at ? 'last confirmed current ' + fmtAge(i.age_seconds) + ' ago'
                              : 'never confirmed current by this check';
    var how = i.refresh === 'failed' ? 'refresh failed this run; ' + when
            : i.refresh === 'off' ? 'refresh turned off; ' + when
            : i.refresh === 'none' ? 'not refreshed by the check; ' + when : when;
    out.push(kv[1] + ': ' + how);
  });
  var cov = p.coverage && p.coverage.domains;
  if (cov) {
    var not = [], avail = [];
    ['packages', 'base', 'kernel', 'firmware'].forEach(function (d) {
      var c = cov[d];
      if (!c) return;
      if (c.capability === 'unsupported' || c.capability === 'unknown') not.push(d);
      else if (c.capability === 'availability') avail.push(d);
    });
    if (avail.length) out.push('availability only, no security classification: ' + avail.join(', '));
    if (not.length) out.push('not assessed by this check: ' + not.join(', '));
  }
  return out;
}

function patchRow(p) {
  var s = patchStyle(p);
  var row = el('div', 'patch');
  row.style.setProperty('--st', s.css);
  row.appendChild(el('span', 'pdot'));
  row.appendChild(el('span', null, 'Patches'));
  row.appendChild(el('span', 'pglyph', s.glyph));
  row.appendChild(el('span', 'pval', patchText(p)));
  row.title = patchTitle(p);
  return row;
}

/* ---------- adopted fleet ----------

   Devices a console reports rather than hosts netdash knows: a UniFi gateway's
   switches and access points. Deliberately a badge and not a status, for the
   reason spelled out in fleet_summary() on the server -- the card's dot answers
   "is this console healthy", and a gateway running perfectly while two APs are
   offline is a true statement a red dot would turn into a lie.

   Built from .patch so it sits under the patch badge as an obvious sibling
   rather than as a second thing that happens to look similar. */
function fleetStyle(f) {
  if (!f || !f.total) return STATUS.unknown;
  return f.offline ? STATUS.down : STATUS.ok;
}

function fleetText(f) {
  if (!f || !f.total) return '–';
  if (!f.offline) return f.total + ' online';
  /* Named while there is room. "1 of 6 offline" makes you open the detail page
     to learn which one, and on a small fleet the answer fits right here. */
  if (f.offline_names.length <= 2) return f.offline_names.join(', ') + ' offline';
  return f.offline + ' of ' + f.total + ' offline';
}

function fleetRow(f) {
  var s = fleetStyle(f);
  var row = el('div', 'patch');
  row.style.setProperty('--st', s.css);
  row.appendChild(el('span', 'pdot'));
  row.appendChild(el('span', null, 'Fleet'));
  row.appendChild(el('span', 'pglyph', s.glyph));
  row.appendChild(el('span', 'pval', fleetText(f)));
  row.title = f.total + ' adopted device' + (f.total === 1 ? '' : 's') + ': ' +
    f.online + ' online' + (f.offline ? ', ' + f.offline_names.join(', ') +
    ' offline' : '') +
    (f.updatable ? ' · ' + f.updatable + ' with firmware updates' : '') +
    '. State is the controller’s, not a netdash probe.';
  return row;
}

/* ---------- ZFS pool health ----------

   Pool state, scrubs and SMART, for any host that reports them: a TrueNAS
   box over its API, a ZFS host through its collector. Unlike Fleet, this
   counts toward the card's dot (see storage_summary on the server) -- a pool
   that has lost redundancy is the machine failing -- so the row is here to
   say which pool or disk turned it, not to carry a second verdict. */
function storageText(sg) {
  if (!sg) return '–';
  var bad = sg.pools.filter(function (p) { return p.severity !== 'ok'; });
  if (bad.length) return bad.map(function (p) { return p.name + ' ' + p.state; }).join(', ');
  if (sg.failing.length) {
    return sg.failing.length <= 2 ? sg.failing.join(', ') + ' SMART failed'
                                  : sg.failing.length + ' disks failed SMART';
  }
  var old = sg.pools.filter(function (p) { return p.scrub.severity === 'warning'; });
  if (old.length) return old.map(function (p) { return p.name; }).join(', ') + ': ' + old[0].scrub.reason;
  var n = sg.pools.length;
  return n + ' pool' + (n === 1 ? '' : 's') + ' healthy';
}

function storageRow(sg) {
  var s = st(sg.status);
  var row = el('div', 'patch');
  row.style.setProperty('--st', s.css);
  row.appendChild(el('span', 'pdot'));
  row.appendChild(el('span', null, 'Pools'));
  row.appendChild(el('span', 'pglyph', s.glyph));
  row.appendChild(el('span', 'pval', storageText(sg)));
  row.title = sg.pools.map(function (p) {
    return p.name + ' ' + p.state + (p.reason && p.severity !== 'ok' ? ' (' + p.reason + ')' : '');
  }).join(' · ');
  return row;
}

function scrubText(p) {
  var sc = p.scan;
  if (!sc) return 'never scrubbed';
  var verb = sc.function === 'RESILVER' ? 'resilver' : 'scrub';
  if (sc.state === 'SCANNING') return verb + ' in progress';
  if (sc.state === 'PAUSED') return verb + ' paused';
  var now = Math.floor(Date.now() / 1000);
  var when = sc.end ? fmtAge(Math.max(0, now - sc.end)) + ' ago' : 'at an unknown time';
  return (sc.state === 'CANCELED' ? verb + ' canceled ' : 'last ' + verb + ' ') + when +
    (sc.errors !== null && sc.errors !== undefined
      ? ' · ' + sc.errors + ' error' + (sc.errors === 1 ? '' : 's') : '');
}

function storagePanel(c) {
  var sg = c.storage;
  var p = el('div', 'panel');
  p.appendChild(el('h2', null, 'Pool health'));
  var b = el('div', 'big', storageText(sg));
  b.style.color = st(sg.status).css;
  p.appendChild(b);

  /* SMART only where something reports it -- TrueNAS, for now. The whole
     box's count comes first, ahead of the pools, so it is not read as the
     last pool's; each pool then counts its own disks. Failing disks are
     named by serial, which is what is printed on the drive you are about
     to pull. */
  if (sg.smart) {
    var ages = sg.smart.map(function (d) { return d.age_hours; })
      .filter(function (h) { return h !== null && h !== undefined; });
    var sum = 'SMART: ' + smartCount(sg.smart);
    if (ages.length) sum += ' · newest test ' + fmtAge(Math.min.apply(null, ages) * 3600) + ' ago';
    p.appendChild(el('div', 'sub', sum));
  }

  /* Data pools first, the boot pool last, each in the order reported. */
  sg.pools.slice().sort(function (x, y) { return (x.boot ? 1 : 0) - (y.boot ? 1 : 0); })
    .forEach(function (pl) {
      var worst = _sevRank(pl.scrub.severity) > _sevRank(pl.severity) ? pl.scrub.severity : pl.severity;
      var head = el('div', 'proj svchead');
      head.style.setProperty('--st', st(worst).css);
      head.appendChild(el('span', 'pdot'));
      head.appendChild(el('span', 'fname', pl.name + (pl.boot ? ' (boot)' : '')));
      head.appendChild(el('span', 'pval', st(pl.severity).glyph + ' ' + pl.state));
      if (pl.detail) head.title = pl.detail;
      p.appendChild(head);
      var line = [scrubText(pl)];
      if (pl.scrub.severity === 'warning' && pl.scrub.reason) line.push(pl.scrub.reason);
      line.push('errors ' + [pl.read_errors, pl.write_errors, pl.checksum_errors]
        .map(function (n) { return n === null || n === undefined ? '?' : n; }).join('/') +
        ' read/write/cksum');
      if (pl.data_errors) line.push(pl.data_errors + ' permanent data error' + (pl.data_errors === 1 ? '' : 's'));
      p.appendChild(el('div', 'sub', line.join(' · ')));
      (pl.bad_devices || []).forEach(function (d) {
        var r = el('div', 'proj');
        r.style.setProperty('--st', d.state === 'DEGRADED' || d.state === 'OFFLINE'
          ? 'var(--st-warn)' : 'var(--st-crit)');
        r.appendChild(el('span', 'pdot'));
        r.appendChild(el('span', 'fname', d.name + (d.serial ? ' · ' + d.serial : '')));
        r.appendChild(el('span', 'pval', d.state));
        p.appendChild(r);
      });
      if (sg.smart) {
        var mine = sg.smart.filter(function (d) { return d.pool === pl.name; });
        if (mine.length) p.appendChild(el('div', 'sub', 'SMART: ' + smartCount(mine)));
        smartRows(p, mine);
      }
    });

  /* Disks in no pool -- a spare, one not yet assigned -- after the pools. */
  if (sg.smart) {
    var loose = sg.smart.filter(function (d) { return !d.pool; });
    if (loose.length && loose.length < sg.smart.length) {
      p.appendChild(el('div', 'sub', 'Not in a pool: ' + smartCount(loose)));
    }
    smartRows(p, loose);
  }
  return p;
}

/* "5 disks · no failed tests", or "· 1 failed". */
function smartCount(ds) {
  var failed = ds.filter(function (d) { return d.severity === 'critical'; });
  return ds.length + ' disk' + (ds.length === 1 ? '' : 's') +
    (failed.length ? ' · ' + failed.length + ' failed' : ' · no failed tests');
}

/* A row for each failed disk, then each with a note, of those given. */
function smartRows(p, ds) {
  var failed = ds.filter(function (d) { return d.severity === 'critical'; });
  var noted = ds.filter(function (d) { return d.severity !== 'critical' && d.note; });
  failed.concat(noted).forEach(function (d) {
    var r = el('div', 'proj');
    r.style.setProperty('--st', d.severity === 'critical' ? 'var(--st-crit)' : 'var(--st-none)');
    r.appendChild(el('span', 'pdot'));
    r.appendChild(el('span', 'fname', (d.serial || d.disk) + ' (' + d.disk +
      (d.pool ? ', ' + d.pool : '') + ')'));
    r.appendChild(el('span', 'pval', d.severity === 'critical'
      ? (d.status_verbose || 'failed') : d.note));
    r.title = [d.model, d.test, d.status_verbose].filter(Boolean).join(' · ');
    p.appendChild(r);
  });
}

function _sevRank(s) { return { ok: 1, warning: 2, critical: 3 }[s] || 0; }

/* ---------- service checks ----------

   What runs on a host, checked by the server: an application answering, a
   management controller reachable. Another badge beside Patches and Fleet,
   never the host's own dot -- see services.py for why -- so a green host with
   a red Plex says exactly that.

   Every state has its own word, because they send you to different places:
   failing is the service, auth and misconfigured are server.json or a
   credential file, cannot check is this server's network, stale is the
   checker itself. Only failing is red. */
var SVC = {
  ok:       { css: 'var(--st-ok)',   glyph: '✓', word: 'answering' },
  fail:     { css: 'var(--st-crit)', glyph: '✕', word: 'failing' },
  auth:     { css: 'var(--st-warn)', glyph: '▲', word: 'auth refused' },
  config:   { css: 'var(--st-warn)', glyph: '▲', word: 'misconfigured' },
  error:    { css: 'var(--st-warn)', glyph: '▲', word: 'cannot check' },
  stale:    { css: 'var(--st-warn)', glyph: '⋯', word: 'stale' },
  /* One failure, held until it repeats -- a dropped packet is not an outage. */
  unknown:  { css: 'var(--st-none)', glyph: '–', word: 'rechecking' },
  pending:  { css: 'var(--st-none)', glyph: '–', word: 'not checked yet' },
  disabled: { css: 'var(--st-none)', glyph: '–', word: 'disabled' }
};

var SVC_RANK = { unknown: 0, ok: 1, warning: 2, critical: 3 };

function svcStyle(s) {
  var b = SVC[s && s.state] || SVC.unknown;
  /* A reachable BMC reporting a failed fan is not a healthy machine: the
     server raises severity for that, and the colour follows it. */
  if (s && s.state === 'ok' && s.severity === 'critical') return { css: 'var(--st-crit)', glyph: '✕', word: b.word };
  if (s && s.state === 'ok' && s.severity === 'warning') return { css: 'var(--st-warn)', glyph: '▲', word: b.word };
  return b;
}

/* Sensors, in a phrase. Unknown says unknown -- a BMC with no credentials has
   told us nothing about its fans, and "sensors ok" would be a lie. */
var HW_ERROR = { auth: 'login refused', config: 'misconfigured',
                 error: 'cannot read', fail: 'not answering' };

function hwText(hw) {
  if (hw && hw.status === 'unknown' && hw.error) {
    return 'sensors ' + (HW_ERROR[hw.error] || 'unreadable');
  }
  if (!hw || hw.status === 'unknown') return 'sensors unknown';
  if (hw.status === 'ok') {
    return 'sensors ok' + (hw.max_temp_c !== null && hw.max_temp_c !== undefined
      ? ', max ' + Math.round(hw.max_temp_c) + '°C' : '');
  }
  var p = hw.problems || [];
  return p.length <= 2 ? p.map(function (x) { return x.name; }).join(', ') + ' ' +
                         (hw.status === 'critical' ? 'critical' : 'warning')
                       : p.length + ' sensors out of range';
}

function svcText(s) {
  if (s.state === 'stale') return 'stale ' + fmtDur(s.age_seconds);
  if (s.role === 'bmc' && s.state === 'ok') return 'reachable · ' + hwText(s.hardware);
  if (s.state === 'ok' && s.facts && s.facts.version) return 'answering · ' + s.facts.version;
  return svcStyle(s).word;
}

function svcTitle(s) {
  var bits = [s.name + (s.role === 'bmc' ? ' (management controller)' : '') +
              ' — ' + svcText(s)];
  bits.push('Checks: ' + s.checks + '.');
  if (s.detail) bits.push(s.detail);
  if (s.target) bits.push('at ' + s.target);
  if (s.checked_at) {
    bits.push('checked ' + fmtAge(s.age_seconds) +
              (s.latency_ms !== null && s.latency_ms !== undefined ? ' in ' + s.latency_ms + ' ms' : ''));
  }
  if (s.hardware && s.hardware.reason) bits.push('sensors: ' + s.hardware.reason);
  return bits.join('\n');
}

function serviceRow(s) {
  var st2 = svcStyle(s);
  var row = el('div', 'patch svc');
  row.style.setProperty('--st', st2.css);
  row.appendChild(el('span', 'pdot'));
  row.appendChild(el('span', null, s.name));
  row.appendChild(el('span', 'pglyph', st2.glyph));
  row.appendChild(el('span', 'pval', svcText(s)));
  row.title = svcTitle(s);
  return row;
}

/* The checks that are switched on. A disabled one is listed on the detail
   page, where its absence would be confusing, and nowhere else. */
function liveServices(h) {
  return (h.services || []).filter(function (s) { return s.state !== 'disabled'; });
}

/* What a host's management controller says while the host itself is down --
   the whole reason to watch it separately. "Power on" under a host that does
   not answer is a hung OS; "power off" is a different trip to the rack. */
function bmcNote(h) {
  var b = liveServices(h).filter(function (s) { return s.role === 'bmc'; })[0];
  if (!b) return null;
  if (b.state === 'ok') {
    var pw = b.hardware && b.hardware.power;
    return 'BMC answers' + (pw ? ', power ' + pw : '');
  }
  if (b.state === 'fail') return 'BMC not answering either';
  return 'BMC ' + svcStyle(b).word;
}

/* POSTs to /api/host/<name>/ack or /unack, then re-fetches so the button's
   own click is what makes the state it reads back consistent -- no separate
   client-side toggle to keep in sync with what the server actually stored. */
function postAck(host, kind, acknowledge, btn, pkg) {
  btn.disabled = true;
  fetch('/api/host/' + encodeURIComponent(host) + '/' + kind + '/' +
        (acknowledge ? 'ack' : 'unack') +
        (pkg ? '?package=' + encodeURIComponent(pkg) : ''), { method: 'POST' })
    .then(function (res) {
      if (!res.ok) return res.json().then(function (b) { throw new Error(b.error || res.status); });
      return tick();
    })
    .catch(function (e) { btn.disabled = false; alert('Could not update: ' + e.message); });
}

var ACK_TITLE = {
  patches: 'Silence this one package until it changes or is fixed. Anything' +
           ' else pending, now or later, is unaffected.',
  patches_all: 'Silence every package pending right now, each on its own terms' +
               ' — one turning up later still shows.',
  /* Spelled out because the phase is the surprising half: acknowledging the
     warning does not acknowledge the thing it was warning about. */
  eol: 'Silence this warning until the release, the date or the phase changes' +
       ' — going properly past EOL will show again on its own.'
};

function ackButton(host, kind, label, acknowledge, pkg) {
  var b = el('button', 'link', label);
  b.type = 'button';
  b.title = acknowledge ? ACK_TITLE[kind === 'patches' && !pkg ? 'patches_all' : kind]
                        : 'Show this as pending again.';
  b.onclick = function () { postAck(host, kind, acknowledge, b, pkg); };
  return b;
}

/* "acknowledged 3h ago — un-acknowledge", or an "acknowledge" button.

   With an item -- one entry of the pending package list, which is also the
   state being asked about -- the same line prefixed by what it is about, so
   each package is acknowledged on its own and reads that way. */
function ackRow(host, kind, state, item) {
  var row = el('div', 'sub ackrow');
  var pkg = item ? item.package : null;
  if (item) {
    row.appendChild(el('span', 'pkg', item.package));
    row.appendChild(document.createTextNode(' — '));
  }
  if (state.acknowledged) {
    row.appendChild(document.createTextNode(
      'acknowledged ' + fmtAge(Math.floor(Date.now() / 1000) - state.acked_at) + ' — '));
    row.appendChild(ackButton(host, kind, 'un-acknowledge', false, pkg));
  } else {
    row.appendChild(ackButton(host, kind, 'acknowledge', true, pkg));
  }
  return row;
}

function fmtBytes(b) {
  if (b === null || b === undefined) return '–';
  var u = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'], i = 0, v = b;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return (v >= 100 || i === 0 ? Math.round(v) : v.toFixed(1)) + ' ' + u[i];
}
/* Disk in powers of 1000, the way Finder and every drive label count it, so a
   Mac reading "45 GB free" here reads the same in its own Get Info window.
   Memory stays in powers of 1024: that is how RAM is sold and reported. */
function fmtDiskBytes(b) {
  if (b === null || b === undefined) return '–';
  var u = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'], i = 0, v = b;
  while (v >= 1000 && i < u.length - 1) { v /= 1000; i++; }
  return (v >= 100 || i === 0 ? Math.round(v) : v.toFixed(1)) + ' ' + u[i];
}
/* What a disk card is for: how much can still be written. */
function fmtDiskFree(d) {
  if (d.used_bytes === null || d.used_bytes === undefined) return 'of ' + fmtDiskBytes(d.total_bytes);
  return fmtDiskBytes(d.total_bytes - d.used_bytes) + ' free of ' + fmtDiskBytes(d.total_bytes);
}
function fmtPct(p) { return (p === null || p === undefined) ? '–' : p.toFixed(0) + '%'; }
function fmtAge(s) {
  if (s === null || s === undefined) return '';
  if (s < 90) return s + 's ago';
  if (s < 5400) return Math.round(s / 60) + 'm ago';
  /* Days past two of them. A host that has gone down no longer leaves the
     dashboard when its samples age out, so these numbers now run to weeks,
     and "408h ago" is a number you have to stop and divide. */
  if (s < 172800) return Math.round(s / 3600) + 'h ago';
  return Math.round(s / 86400) + 'd ago';
}
/* A length of time, not a moment in the past -- "silent for 3h", where
   fmtAge's trailing " ago" would read as "silent for 3h ago". */
function fmtDur(s) {
  if (s === null || s === undefined) return '';
  if (s < 90) return s + 's';
  if (s < 5400) return Math.round(s / 60) + 'm';
  if (s < 172800) return Math.round(s / 3600) + 'h';
  return Math.round(s / 86400) + 'd';
}
function fmtUptime(s) {
  if (!s) return '';
  var d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600);
  return d > 0 ? ('up ' + d + 'd ' + h + 'h') : ('up ' + h + 'h');
}
function el(tag, cls, txt) {
  var e = document.createElement(tag);
  if (cls) e.className = cls;
  if (txt !== undefined) e.textContent = txt;
  return e;
}

/* Why a metric polled over an API has no current reading, in a few words for
   under its meter. A fresh report with an empty CPU bar used to say nothing
   about whether the box had no samples, stale ones, or failed to answer.
   Null when the reading is fine, or the host pushes its own samples. */
var TELEMETRY_SHORT = {
  no_samples:  'no usable samples',
  stale:       'samples stale',
  error:       'reporting request failed',
  unsupported: 'not reported by this box'
};
function telemetryNote(h, metric) {
  var t = h.telemetry && h.telemetry[metric];
  if (!t || t.state === 'ok') return '';
  var s = TELEMETRY_SHORT[t.state] || t.state;
  if (t.state === 'stale' && t.observed_at) {
    s += ', newest ' + fmtAge(Math.max(0, Math.floor(Date.now() / 1000) - t.observed_at));
  }
  if (t.last_success) {
    s += ' · last good poll ' + fmtAge(Math.max(0, Math.floor(Date.now() / 1000) - t.last_success));
  }
  return s;
}

/* The detail page's version: the server's reason in full, and when the
   reading was measured -- which, for a box polled over an API, is not when
   the report arrived. */
function telemetryLines(panel, c, metric) {
  var t = c.telemetry && c.telemetry[metric];
  if (!t) return;
  var now = Math.floor(Date.now() / 1000);
  if (t.state !== 'ok') {
    panel.appendChild(el('div', 'sub', 'Partial telemetry: ' +
      (TELEMETRY_SHORT[t.state] || t.state) + (t.reason ? ' — ' + t.reason : '') + '.'));
    panel.appendChild(el('div', 'sub', t.last_success
      ? 'Last good poll ' + fmtAge(Math.max(0, now - t.last_success)) + '.'
      : 'No good poll since the server started.'));
  } else if (t.observed_at) {
    panel.appendChild(el('div', 'sub', 'Measured ' + fmtAge(Math.max(0, now - t.observed_at)) +
                                       ' (TrueNAS reporting).'));
  }
}

/* What a reading is a measurement of, when its collector said: a Hubitat's
   "CPU" is a load average per core, a jail's memory is its processes' RSS
   against the parent's RAM, a Mac's "/" is a whole APFS container (issues
   #49, #65, #66). Null when nothing was declared -- an older collector, or a
   host whose numbers are the kernel's own. */
function metricBasisText(h, which) {
  var b = h && h.metric_basis && h.metric_basis[which];
  if (!b) return null;
  var meta = (h.metric_basis && h.metric_basis.meta) || {};
  var t = b.label + (b.measured === false ? ' (not a measured ' + which + ' figure)' : '');
  if (which === 'cpu' && b.code === 'load5_per_core' && meta.cpu_unclamped_pct > 100) {
    t += ' · load is ' + meta.cpu_unclamped_pct + '% of capacity, shown as 100';
  }
  if (which === 'cpu' && meta.sample_label) t += ' · hub sample ' + meta.sample_label + ' (hub-local time)';
  return t;
}

function diskBasisText(h, mount) {
  var d = h && h.metric_basis && h.metric_basis.disk;
  var b = d && d[mount];
  return b ? b.label : null;
}

function basisTitle(h, which, mount) {
  var b = h && h.metric_basis &&
    (which === 'disk' ? (h.metric_basis.disk || {})[mount] : h.metric_basis[which]);
  return b && b.detail ? b.detail : null;
}

/* A labelled meter: name on the left, value on the right, bar below. */
function meter(name, pct, status, subtext) {
  var m = el('div', 'meter');
  var lbl = el('div', 'lbl');
  lbl.appendChild(el('span', null, name));
  lbl.appendChild(el('span', 'val', fmtPct(pct)));
  m.appendChild(lbl);
  var track = el('div', 'track');
  var fill = el('div', 'fill');
  fill.style.width = Math.max(0, Math.min(100, pct || 0)) + '%';
  fill.style.background = st(status).css;
  track.appendChild(fill);
  m.appendChild(track);
  if (subtext) m.appendChild(el('div', 'sub', subtext));
  return m;
}


/* ---------- OS icons ----------
   Inline SVG only: the dashboard must not fetch anything off the LAN.
   Drawn in muted ink rather than brand colours -- green/amber/red are reserved
   for status here, and a red BSD mark beside a green status dot reads as an
   alert. Shape carries identity, colour stays meaningful. The icon is a
   redundant cue (the OS string is printed underneath), so it is aria-hidden. */
var NS_SVG = 'http://www.w3.org/2000/svg';

var OS_ICONS = {
  apple: [['path', { d: 'M12.9 4.2c.6-.8 1-1.8.9-2.9-.9.05-2 .6-2.6 1.4-.6.7-1.1 1.7-.9 2.7 1 .08 2-.5 2.6-1.2zM16.5 12.6c-.02-2.3 1.9-3.4 2-3.5-1.1-1.6-2.8-1.8-3.4-1.85-1.45-.15-2.8.85-3.5.85-.72 0-1.85-.83-3.05-.8-1.56.02-3 .9-3.8 2.3-1.62 2.8-.42 7 1.15 9.3.77 1.13 1.68 2.4 2.88 2.35 1.15-.05 1.6-.75 3-.75s1.8.75 3.05.72c1.26-.02 2.05-1.15 2.8-2.28.88-1.3 1.25-2.56 1.27-2.63-.03-.01-2.4-.93-2.4-3.7z' }]],
  ubuntu: [['circle', { cx: 12, cy: 12, r: 6.6, fill: 'none', 'stroke-width': 1.7 }],
           ['circle', { cx: 12, cy: 4.6, r: 2.1 }],
           ['circle', { cx: 5.5, cy: 15.7, r: 2.1 }],
           ['circle', { cx: 18.5, cy: 15.7, r: 2.1 }]],
  debian: [['path', { d: 'M14.6 6.9a6 6 0 1 0 3.1 8.6A7.2 7.2 0 1 1 14.6 6.9z' }],
           ['circle', { cx: 12.4, cy: 12.2, r: 3.4, fill: 'none', 'stroke-width': 1.5 }]],
  raspberry: [['circle', { cx: 8.6, cy: 14.4, r: 2.5 }],
              ['circle', { cx: 15.4, cy: 14.4, r: 2.5 }],
              ['circle', { cx: 12, cy: 17.6, r: 2.5 }],
              ['circle', { cx: 12, cy: 11.2, r: 2.5 }],
              ['path', { d: 'M9.6 7.2c.9-1.6 2.6-2.5 4.6-2.4', fill: 'none', 'stroke-width': 1.7 }]],
  bsd: [['path', { d: 'M6.3 4.6l3.3 2.6M17.7 4.6l-3.3 2.6', fill: 'none', 'stroke-width': 1.8 }],
        ['circle', { cx: 12, cy: 13.6, r: 6.2, fill: 'none', 'stroke-width': 1.8 }],
        ['circle', { cx: 9.7, cy: 12.6, r: 1.1 }],
        ['circle', { cx: 14.3, cy: 12.6, r: 1.1 }]],
  /* Puffy, drawn as a plain spiky fish: at 19px a literal pufferfish turns to
     mush, so it is body + four spines + tail + eye and nothing else. */
  openbsd: [['circle', { cx: 10.8, cy: 12.6, r: 5.2, fill: 'none', 'stroke-width': 1.7 }],
            ['path', { d: 'M10.8 7.4V5.4M14.5 8.9l1.8-1.8M7.1 8.9L5.3 7.1M10.8 17.8v2', fill: 'none', 'stroke-width': 1.5 }],
            ['path', { d: 'M16.4 12.6l4.1-2.7v5.4z' }],
            ['circle', { cx: 8.7, cy: 11.5, r: 1.05 }]],
  /* NetBSD's flag. The swallowtail notch is what separates it from a plain
     rectangle at icon size. */
  netbsd: [['path', { d: 'M6.2 3.4v17.2', fill: 'none', 'stroke-width': 1.8 }],
           ['path', { d: 'M7.3 4.7h12.4l-3.1 3.5 3.1 3.5H7.3z' }]],
  /* MidnightBSD: a crescent moon and a star. The star is not decoration --
     Debian's glyph is also crescent-shaped, and the star is what keeps the
     two apart at 19px. */
  midnightbsd: [['path', { d: 'M13.6 3.4A8.6 8.6 0 1 0 20.6 15.9 7 7 0 0 1 13.6 3.4z' }],
                ['path', { d: 'M18.2 4.2l.75 1.85 1.85.75-1.85.75-.75 1.85-.75-1.85-1.85-.75 1.85-.75z' }]],
  /* DragonFly's dragonfly, seen from above: head, a long abdomen, and two
     pairs of wings swept the way a resting one holds them. The forewings
     sweep forward and the hindwings back, which is what keeps it from reading
     as a cross or a plane at 19px. */
  dragonfly: [['circle', { cx: 12, cy: 4.9, r: 1.7 }],
              ['path', { d: 'M12 7.2v13.6', fill: 'none', 'stroke-width': 1.8 }],
              ['path', { d: 'M12.9 8.6C15.4 5.9 19.4 5 21.3 6.3 20.7 8.5 16.6 9.6 12.9 8.6z' }],
              ['path', { d: 'M11.1 8.6C8.6 5.9 4.6 5 2.7 6.3 3.3 8.5 7.4 9.6 11.1 8.6z' }],
              ['path', { d: 'M12.9 10.7C15.9 10.1 19.6 11 20.7 12.9 18.9 14.2 15.3 13.3 12.9 10.7z' }],
              ['path', { d: 'M11.1 10.7C8.1 10.1 4.4 11 3.3 12.9 5.1 14.2 8.7 13.3 11.1 10.7z' }]],
  /* OmniOS, an illumos distribution: a sun, for the SunOS that uname -s
     still answers and the light illumos is named for. Eight short rays round
     a solid disc -- solid so it is not the Ubuntu ring or the question mark's
     circle at 19px. */
  omnios: [['circle', { cx: 12, cy: 12, r: 4.4 }],
           ['path', { d: 'M12 2.6v2.6M12 18.8v2.6M2.6 12h2.6M18.8 12h2.6' +
                         'M5.35 5.35l1.85 1.85M16.8 16.8l1.85 1.85M5.35 18.65l1.85-1.85M16.8 7.2l1.85-1.85',
                      fill: 'none', 'stroke-width': 1.7 }]],
  /* A rack gateway seen head on: body, two link LEDs, and the uplink arcs
     above it. The arcs are what separate it from the NAS glyph below, which is
     otherwise also a stack of boxes with lights on. */
  gateway: [['rect', { x: 3, y: 12.2, width: 18, height: 7.6, rx: 1.8, fill: 'none', 'stroke-width': 1.6 }],
            ['circle', { cx: 7, cy: 16, r: 1.15 }],
            ['circle', { cx: 11, cy: 16, r: 1.15 }],
            ['path', { d: 'M14.6 16h3.4', fill: 'none', 'stroke-width': 1.5 }],
            ['path', { d: 'M6.4 8.6a7.9 7.9 0 0 1 11.2 0', fill: 'none', 'stroke-width': 1.7 }],
            ['path', { d: 'M9.2 10.9a4.1 4.1 0 0 1 5.6 0', fill: 'none', 'stroke-width': 1.7 }]],
  /* A home automation hub: the house says which building, the dot and its arc
     say the thing inside it is talking to something. Radiating from a point
     rather than a cluster of circles, so it cannot be mistaken for the
     Raspberry Pi glyph. */
  hub: [['path', { d: 'M3.9 11.4L12 4.7l8.1 6.7', fill: 'none', 'stroke-width': 1.7 }],
        ['path', { d: 'M6.3 10.7v8.6h11.4v-8.6', fill: 'none', 'stroke-width': 1.6 }],
        ['circle', { cx: 12, cy: 16.6, r: 1.5 }],
        ['path', { d: 'M9.2 13.6a3.9 3.9 0 0 1 5.6 0', fill: 'none', 'stroke-width': 1.6 }]],
  nas: [['rect', { x: 3.6, y: 4.8, width: 16.8, height: 4.4, rx: 1.3, fill: 'none', 'stroke-width': 1.6 }],
        ['rect', { x: 3.6, y: 14.8, width: 16.8, height: 4.4, rx: 1.3, fill: 'none', 'stroke-width': 1.6 }],
        ['circle', { cx: 7, cy: 7, r: 1 }],
        ['circle', { cx: 7, cy: 17, r: 1 }],
        ['path', { d: 'M12 10.2v3.6M10.3 12.4L12 14.1l1.7-1.7', fill: 'none', 'stroke-width': 1.5 }]],
  /* Tux. The previous version was a filled ellipse under a filled circle with
     two dots on it, which is a snowman -- nothing in that silhouette says
     bird. Three things fix it, and all three survive being drawn at 19px:
     paddle feet splayed at the bottom, a white front large enough to break up
     the body, and a pear-shaped bottom rather than a plain oval. The bill is
     mostly lost at card size, so it is not carrying any of the weight.
     Feet come first so the body paints over where they join. */
  linux: [['ellipse', { cx: 8.5, cy: 20.7, rx: 3, ry: 1.35 }],
          ['ellipse', { cx: 15.5, cy: 20.7, rx: 3, ry: 1.35 }],
          ['ellipse', { cx: 12, cy: 14.6, rx: 5.1, ry: 6 }],
          ['ellipse', { cx: 12, cy: 17.3, rx: 5.5, ry: 3.6 }],
          ['circle', { cx: 12, cy: 7.7, r: 4.1 }],
          ['ellipse', { cx: 12, cy: 16.4, rx: 3.5, ry: 4.1, fill: 'var(--surface-1)' }],
          ['circle', { cx: 10.5, cy: 7.15, r: 0.8, fill: 'var(--surface-1)' }],
          ['circle', { cx: 13.5, cy: 7.15, r: 0.8, fill: 'var(--surface-1)' }],
          ['ellipse', { cx: 12, cy: 9.4, rx: 1.55, ry: 0.95, fill: 'var(--surface-1)' }]],
  unknown: [['circle', { cx: 12, cy: 12, r: 7.6, fill: 'none', 'stroke-width': 1.7 }],
            ['path', { d: 'M9.8 9.8a2.3 2.3 0 1 1 2.7 2.9v1.2', fill: 'none', 'stroke-width': 1.7 }],
            ['circle', { cx: 12.4, cy: 16.4, r: 1 }]]
};

function osFamily(os) {
  var s = String(os || '').toLowerCase();
  /* TrueNAS is FreeBSD underneath, so it has to be tested before bsd. FreeCORE
     is CORE carried on under another name, and the 'free' in it would
     otherwise be one careless test away from FreeBSD. */
  if (s.indexOf('truenas') > -1 || s.indexOf('freecore') > -1) return 'nas';
  /* The polled appliances. Neither string carries a kernel name, so without
     these they fall all the way through to the question mark -- which is the
     right answer for a host that could not say what it runs, and the wrong one
     for a device that told us exactly what it is. */
  if (s.indexOf('unifi') > -1) return 'gateway';
  if (s.indexOf('hubitat') > -1) return 'hub';
  if (s.indexOf('macos') > -1 || s.indexOf('mac os') > -1 || s.indexOf('darwin') > -1) return 'apple';
  if (s.indexOf('raspbian') > -1 || s.indexOf('raspberry') > -1) return 'raspberry';
  if (s.indexOf('ubuntu') > -1) return 'ubuntu';
  if (s.indexOf('debian') > -1) return 'debian';
  /* These must precede the generic 'bsd' test below, which would otherwise claim
     them and render every BSD as the FreeBSD daemon. */
  if (s.indexOf('openbsd') > -1) return 'openbsd';
  if (s.indexOf('netbsd') > -1) return 'netbsd';
  if (s.indexOf('midnightbsd') > -1) return 'midnightbsd';
  /* uname -s says "DragonFly", with no "BSD" in it, so it has to be named. */
  if (s.indexOf('dragonfly') > -1) return 'dragonfly';
  if (s.indexOf('bsd') > -1) return 'bsd';
  /* The collector reports the distribution, "OmniOS v11 r151054r", not
     uname -s's SunOS. */
  if (s.indexOf('omnios') > -1) return 'omnios';
  /* 'suse' and 'slackware' are here because their PRETTY_NAMEs carry no
     'Linux' -- "openSUSE Tumbleweed", "Slackware 15.0 x86_64" -- so each fell
     through to the question mark. */
  if (s.indexOf('linux') > -1 || s.indexOf('alpine') > -1 || s.indexOf('suse') > -1 ||
      s.indexOf('slackware') > -1) return 'linux';
  return 'unknown';
}

function osIcon(os) {
  var fam = osFamily(os);
  var svg = document.createElementNS(NS_SVG, 'svg');
  svg.setAttribute('class', 'osicon');
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('aria-hidden', 'true');
  svg.setAttribute('focusable', 'false');
  (OS_ICONS[fam] || OS_ICONS.unknown).forEach(function (spec) {
    /* Built with createElementNS rather than innerHTML: assigning innerHTML on
       an SVG element is not reliable in older iPad Safari. */
    var el2 = document.createElementNS(NS_SVG, spec[0]);
    var a = spec[1];
    for (var k in a) { if (Object.prototype.hasOwnProperty.call(a, k)) el2.setAttribute(k, a[k]); }
    if (!a.fill) el2.setAttribute('fill', 'currentColor');
    if (a['stroke-width']) {
      el2.setAttribute('stroke', 'currentColor');
      el2.setAttribute('stroke-linecap', 'round');
      el2.setAttribute('stroke-linejoin', 'round');
    }
    svg.appendChild(el2);
  });
  svg.appendChild(document.createComment(fam));
  return svg;
}

/* End-of-life is shown ONLY when it is bad news. A badge on every card reading
   "supported" is noise at fleet scale; the whole value is spotting the one box
   nobody ships fixes for any more. */
var EOL = {
  eol:      { label: 'EOL', css: 'var(--st-crit)' },
  eol_soon: { label: 'EOL soon', css: 'var(--st-warn)' }
};

function eolBadge(e) {
  if (!e || !EOL[e.status]) return null;
  var spec = EOL[e.status];
  var b = el('span', 'eolbadge', spec.label);
  /* Acknowledged drops the colour but keeps the words, exactly as an
     acknowledged security count does: an ack is a statement that you know,
     not a claim that the release is supported after all. */
  var css = e.acknowledged ? 'var(--st-none)' : spec.css;
  b.style.color = css;
  b.style.borderColor = css;
  b.title = e.status === 'eol'
    ? ('This release is past end of life' + (e.eol_date ? ' (' + e.eol_date + ')' : '') +
       ' \u2014 upstream ships no further fixes' +
       (e.source === 'config' ? ', per server.json' : ', per endoflife.date') + '.')
    : ('End of life in ' + e.days_left + ' days, on ' + e.eol_date + ' (endoflife.date).');
  var cov = eolCoverageText(e);
  if (cov) b.title += ' ' + cov;
  if (e.acknowledged) b.title += ' Acknowledged.';
  return b;
}

/* What the end-of-life date does and does not cover. The date is free
   upstream support unless server.json claims a paid extended phase for the
   product, and then it says so; a paid phase the fleet has not claimed is
   mentioned, never counted. For a RHEL rebuild the date is the major line's,
   and holds only for a host that keeps taking minor releases. */
function eolCoverageText(e) {
  if (!e) return '';
  var out = [];
  if (e.coverage === 'extended') {
    out.push('Date is the paid extended-support phase listed in eol.extended_support,' +
             ' not the distribution\'s free support.');
  } else if (e.extended_until) {
    out.push('Free support only; paid extended support runs to ' + e.extended_until +
             ' and is not counted.');
  }
  if (e.phase === 'security') out.push('Security fixes only from here on.');
  if (e.superseded_by) {
    out.push(e.cycle + '.x fixes ship only in its newest minor release, ' +
             e.superseded_by + '; this host is behind it until it upgrades.');
  }
  return out.join(' ');
}

/* How a host's virtualisation reads in prose, including where the answer came
   from. A value set in server.json is not the same claim as one the machine
   made about itself, and the difference should be visible rather than buried. */
function virtLabel(h) {
  if (h.source === 'services') return 'no collector';
  if (!h.virt) return 'virtualisation not reported';
  var base = h.virt === 'none' ? 'bare metal'
           : h.is_container ? h.virt + (h.parent ? ' on ' + h.parent : '')
           : 'guest on ' + h.virt;
  return base + (h.virt_source === 'config' ? ' (set in server.json)' : '');
}

/* ---------- compact row ----------
   Built for density: forty hosts on one screen means roughly 30px each, so
   everything here is a glyph, a short number or nothing. No bars -- a meter
   track needs vertical space to read, and at this size the number IS the
   signal. Colour carries urgency, the number carries the value, and the title
   attribute carries the detail you would otherwise scroll for. */
function compactRow(h) {
  var s = hostStyle(h);
  var a = el('a', 'crow' + (h.status === 'down' ? ' isdown'
                            : h.status === 'stopped' ? ' isstop' : ''));
  a.href = '#/host/' + encodeURIComponent(h.host);
  a.style.setProperty('--st', s.css);

  a.appendChild(el('span', 'cdot'));
  var ic = osIcon(h.os); ic.classList.add('cicon');
  a.appendChild(ic);

  var name = el('span', 'cname', h.host);
  name.title = [h.os || 'unknown os', fmtUptime(h.uptime_seconds),
                virtLabel(h)].filter(Boolean).join(' · ');
  a.appendChild(name);

  /* A down host loses its numbers -- they are from before it stopped
     answering, and showing a stale 12% CPU beside a red dot invites you to
     read it as current. The row says what is wrong instead. */
  var why = reachText(h);
  if (h.status === 'down' || h.status === 'stopped') {
    /* The management controller's word rides in the reason rather than as a
       flag: this row's grid has exactly one track per child, and "the BMC
       answers, power on" is part of why it is down, not a separate fact. */
    var bn = bmcNote(h);
    if (bn) why += ' — ' + bn;
    var w = el('span', h.status === 'down' ? 'cdown' : 'cdown cstop',
               s.label + ' · ' + reachShort(h) + (bn ? ' · ' + bn : ''));
    w.title = why;
    name.title += '\n' + why;
    a.appendChild(w);
    return a;
  }
  if (why) name.title += '\n' + why;

  /* Three numbers, each coloured by its own status. Tabular figures so the
     columns line up down the whole grid rather than jittering per row. */
  ['cpu', 'mem', 'disk'].forEach(function (k) {
    var m = k === 'disk' ? { pct: h.disk.worst_pct, status: h.disk.status } : h[k];
    var v = el('span', 'cnum', fmtPct(m.pct));
    v.style.color = m.status === 'ok' ? 'var(--text-2)' : st(m.status).css;
    v.title = k === 'disk' && h.disk.mounts.length
      ? 'Fullest filesystem: ' + fmtPct(m.pct)
      : k.toUpperCase() + ' ' + fmtPct(m.pct);
    a.appendChild(v);
  });

  var flags = el('span', 'cflags');
  /* No collector, no patch check, and nothing to nag about running one. */
  if (h.source !== 'services') {
    var p = h.patches || {};
    var ps = patchStyle(p);
    var pg = el('span', 'cflag', ps.glyph);
    pg.style.color = patchQuiet(p) ? 'var(--muted)' : ps.css;
    pg.title = 'Patches: ' + patchText(p) + '\n' + patchTitle(p);
    flags.appendChild(pg);
  }

  /* One flag for every check on the host, coloured by the worst of them and
     muted while they all answer. The title names each, so the row says which
     service without growing a column per service. */
  var svcs = liveServices(h);
  if (svcs.length) {
    var worst = svcs.reduce(function (a, b) {
      return SVC_RANK[b.severity] > SVC_RANK[a.severity] ? b : a;
    });
    var sf = el('span', 'cflag', svcStyle(worst).glyph);
    sf.style.color = worst.severity === 'ok' ? 'var(--muted)' : svcStyle(worst).css;
    sf.title = svcs.map(function (x) { return x.name + ': ' + svcText(x); }).join('\n');
    flags.appendChild(sf);
  }

  /* An acknowledged warning leaves no flag here at all. This row is a scan
     target -- forty of them, read from across a room -- and the whole job of a
     triangle in it is to pull the eye. A muted triangle would still do that,
     just less well, which is the worst of both. The badge stays on the card
     and the detail view, where there is room to say it is acknowledged; this
     view is where you asked for it to be quiet. */
  if (h.eol && EOL[h.eol.status] && !h.eol.acknowledged) {
    var e = el('span', 'cflag', '\u26A0');
    e.style.color = h.eol.status === 'eol' ? 'var(--st-crit)' : 'var(--st-warn)';
    e.title = h.eol.status === 'eol' ? 'Past end of life' : 'EOL ' + h.eol.eol_date;
    flags.appendChild(e);
  }
  if (h.collector_outdated) {
    var c = el('span', 'cflag', 'v');
    c.style.color = 'var(--st-warn)';
    c.title = 'Collector v' + h.collector_version + ', older than v' + '';
    flags.appendChild(c);
  }
  a.appendChild(flags);
  return a;
}

/* ---------- grouping the All tab by OS ----------
   The icon families, named, except that the two catch-alls -- generic Linux
   and FreeBSD-or-other-BSD -- take the OS string's own first word. Fedora,
   Arch and openSUSE share a penguin, but lumping them under "Linux" would
   hide exactly the split you group by OS to see. */
var OS_GROUPS = {
  apple: 'macOS', nas: 'TrueNAS', debian: 'Debian', ubuntu: 'Ubuntu',
  raspberry: 'Raspberry Pi OS', openbsd: 'OpenBSD', netbsd: 'NetBSD',
  dragonfly: 'DragonFly BSD', midnightbsd: 'MidnightBSD', omnios: 'OmniOS',
  gateway: 'UniFi', hub: 'Hubitat', unknown: 'Unknown OS'
};

function osGroupLabel(os) {
  var fam = osFamily(os);
  if (OS_GROUPS[fam]) return OS_GROUPS[fam];
  var w = String(os || '').trim().split(/[\s\/]+/)[0];
  return w && !/^\d/.test(w) && w.toLowerCase() !== 'linux' ? w
       : fam === 'bsd' ? 'BSD' : 'Linux';
}

/* Groups alphabetically, case-folded so openSUSE does not sort after Ubuntu,
   with the unknowns last: they are the group you want to shrink, not read
   first. Hosts keep the order the server sent them in. */
function osGroups(hosts) {
  var by = {}, out = [];
  hosts.forEach(function (h) {
    var k = osGroupLabel(h.os);
    if (!by[k]) out.push(by[k] = { label: k, hosts: [] });
    by[k].hosts.push(h);
  });
  return out.sort(function (a, b) {
    return (a.label === OS_GROUPS.unknown) - (b.label === OS_GROUPS.unknown) ||
           a.label.toLowerCase().localeCompare(b.label.toLowerCase());
  });
}

/* Per browser, like the theme: the wall panel and the laptop can want
   different things, and nobody needs to link to a sort order. */
function allGrouping() {
  try { return localStorage.getItem('netdash-group') === 'os' ? 'os' : ''; }
  catch (e) { return ''; }
}

function groupToggle() {
  var cur = allGrouping();
  var wrap = el('span', 'tabnote grouping');
  [['', 'A–Z'], ['os', 'By OS']].forEach(function (o) {
    var b = el('button', 'link' + (o[0] === cur ? ' on' : ''), o[1]);
    b.onclick = function () {
      try { localStorage.setItem('netdash-group', o[0]); } catch (e) {}
      restart();
    };
    wrap.appendChild(b);
  });
  return wrap;
}

/* ---------- overview ---------- */

function renderOverview(data, tab) {
  titleEl.textContent = 'Home network';
  var frag = document.createDocumentFragment();

  var upsList = data.ups || [];
  if (!data.hosts.length && !upsList.length) {
    frag.appendChild(el('div', 'empty', 'No hosts have reported yet.'));
    root.replaceChildren(frag);
    return;
  }

  var downCount = data.hosts.filter(function (h) { return h.status === 'down'; }).length;
  var bad = data.hosts.filter(function (h) {
    return h.status === 'critical' || h.status === 'warning' ||
           (h.status === 'stale' && h.expect_up);
  }).length;
  var eolCount = data.hosts.filter(function (h) {
    return h.eol && h.eol.status === 'eol' && !h.eol.acknowledged;
  }).length;
  var behind = data.hosts.filter(function (h) { return h.collector_outdated; }).length;
  /* Patch work, counted on its own axis and never folded into "need
     attention", which stays about resources (see patch_summary). But a
     headline reading "all clear" beside nine red security badges claimed
     more than its count supported (issue #46), so the patch axis gets its
     own words. The same policies as the badges: an acknowledged security
     list is not news, and a pending reboot is, even over an acknowledged
     list (patchShown). Ordinary updates stay out, as on the badge. */
  var secHosts = data.hosts.filter(function (h) {
    return h.source !== 'services' && patchShown(h.patches) === 'security' &&
           !h.patches.acknowledged;
  }).length;
  var rebootHosts = data.hosts.filter(function (h) {
    return h.source !== 'services' && patchShown(h.patches) === 'reboot';
  }).length;
  /* Services are counted, not hosts: two dead applications on one box are two
     things to fix. Failing (red) and cannot-check (amber) are separate words
     because one is the service and the other is our own setup. */
  var svcFail = 0, svcWarn = 0;
  data.hosts.forEach(function (h) {
    liveServices(h).forEach(function (s) {
      if (s.severity === 'critical') svcFail++;
      else if (s.severity === 'warning') svcWarn++;
    });
  });
  /* Down leads. On a wall panel the headline is the only thing read from
     across the room, and "1 DOWN" is not the same news as "1 needs attention". */
  var news = [];
  if (downCount) news.push(downCount + ' DOWN');
  if (bad) news.push(bad + ' need attention');
  if (svcFail) news.push(svcFail + ' service' + (svcFail === 1 ? '' : 's') + ' failing');
  if (svcWarn) news.push(svcWarn + ' service check' + (svcWarn === 1 ? ' needs' : 's need') + ' attention');
  /* A UPS on battery leads: it is the news that every host behind it is now
     on a clock. */
  news = upsNews(upsList).concat(news);
  var patchNews = [];
  if (secHosts) patchNews.push(secHosts + ' with security updates');
  if (rebootHosts) patchNews.push(rebootHosts + ' awaiting reboot');
  /* "All clear" and "nothing else wrong" only when they are true of
     everything shown; otherwise the resource verdict says what it covers. */
  if (downCount && news.length === 1) {
    news.push(patchNews.length ? 'resources otherwise ok' : 'nothing else wrong');
  }
  var n = data.hosts.length;
  metaEl.textContent = n + (n === 1 ? ' host · ' : ' hosts · ') +
    (news.length ? news.join(' · ')
                 : patchNews.length ? 'resources ok' : 'all clear') +
    (patchNews.length ? ' · ' + patchNews.join(' · ') : '') +
    (eolCount ? ' · ' + eolCount + ' past EOL' : '') +
    (behind ? ' · ' + behind + ' on an old collector' : '') + ' · ' +
    new Date(data.now * 1000).toLocaleTimeString();

  frag.appendChild(renderTabs(data, tab));

  if (tab === 'services') {
    frag.appendChild(renderServices(data));
    root.replaceChildren(frag);
    return;
  }
  if (tab === 'ups') {
    frag.appendChild(renderUpsTab(data));
    root.replaceChildren(frag);
    return;
  }

  var hosts = tabHosts(data.hosts, tab);
  if (!hosts.length) {
    frag.appendChild(el('div', 'empty',
      'No hosts here yet — virtualisation is only reported by collector 0.4.0 and later.'));
    root.replaceChildren(frag);
    return;
  }

  /* All hosts get the dense one-line view; the filtered tabs are small enough
     to afford the full cards, and that is where you go to actually look at a
     machine rather than scan for the one that is wrong. */
  if (tab === '') {
    var list = el('div', 'compact');
    if (allGrouping() === 'os') {
      osGroups(hosts).forEach(function (g) {
        var gh = el('div', 'cgroup');
        var gi = osIcon(g.hosts[0].os); gi.classList.add('cicon');
        gh.appendChild(gi);
        gh.appendChild(el('span', null, g.label));
        gh.appendChild(el('span', 'tabn', String(g.hosts.length)));
        list.appendChild(gh);
        g.hosts.forEach(function (h) { list.appendChild(compactRow(h)); });
      });
    } else {
      hosts.forEach(function (h) { list.appendChild(compactRow(h)); });
    }
    frag.appendChild(list);
    root.replaceChildren(frag);
    return;
  }

  var grid = el('div', 'grid');
  hosts.forEach(function (h) {
    var s = hostStyle(h);
    var a = el('a', 'card' + (h.status === 'down' ? ' isdown' : ''));
    a.href = '#/host/' + encodeURIComponent(h.host);
    a.style.setProperty('--st', s.css);

    var row = el('div', 'row1');
    row.appendChild(osIcon(h.os));
    row.appendChild(el('span', 'name', h.host));
    var eb = eolBadge(h.eol);
    if (eb) row.appendChild(eb);
    var chip = el('span', 'chip');
    var dot = el('span', 'dot'); chip.appendChild(dot);
    chip.appendChild(el('span', 'glyph', s.glyph));
    chip.appendChild(el('span', null, s.label));
    row.appendChild(chip);
    a.appendChild(row);

    var os = [h.os || 'unknown os', fmtUptime(h.uptime_seconds),
              h.virt && h.virt !== 'none' ? h.virt : null].filter(Boolean).join(' · ');
    var osEl = el('div', 'os', os);
    osEl.title = os + ' · ' + virtLabel(h);
    a.appendChild(osEl);

    var cpuB = h.metric_basis && h.metric_basis.cpu;
    var mc = meter(cpuB && cpuB.quantity === 'load' ? 'CPU load' : 'CPU', h.cpu.pct, h.cpu.status,
                   telemetryNote(h, 'cpu'));
    if (basisTitle(h, 'cpu')) mc.title = basisTitle(h, 'cpu');
    a.appendChild(mc);
    var mm = meter('Memory', h.mem.pct, h.mem.status,
      telemetryNote(h, 'mem') ||
      (h.mem.total_bytes ? fmtBytes(h.mem.used_bytes) + ' of ' + fmtBytes(h.mem.total_bytes) : ''));
    if (basisTitle(h, 'mem')) mm.title = basisTitle(h, 'mem');
    a.appendChild(mm);

    var worst = null;
    h.disk.mounts.forEach(function (d) {
      if (d.pct !== null && (!worst || d.pct > worst.pct)) worst = d;
    });
    var md = meter('Disk' + (worst ? ' · ' + worst.mount : ''),
      h.disk.worst_pct, h.disk.status,
      worst && worst.total_bytes ? fmtDiskFree(worst) +
              (h.disk.mounts.length > 1 ? '  (+' + (h.disk.mounts.length - 1) + ' more)' : '') : '');
    if (worst && basisTitle(h, 'disk', worst.mount)) md.title = basisTitle(h, 'disk', worst.mount);
    a.appendChild(md);

    if (h.source !== 'services') a.appendChild(patchRow(h.patches));
    if (h.fleet) a.appendChild(fleetRow(h.fleet));
    if (h.storage) a.appendChild(storageRow(h.storage));
    liveServices(h).forEach(function (sv) { a.appendChild(serviceRow(sv)); });

    var why = reachText(h);
    // A host with no collector has never reported, so there is no "updated"
    // to give: only the service checks it is on the dashboard for.
    var sub = el('div', 'sub', h.source === 'services' ? 'no collector · service checks only' :
      (h.stale ? 'last seen ' : 'updated ') + fmtAge(h.age_seconds) +
      // Any source but 'push' is an appliance this server polled, rather than
      // a host that installed a collector and reported in.
      (h.source === 'guest' ? ' · via ' + (h.parent || 'its host')
        : h.source && h.source !== 'push' ? ' · via API' : '') +
      // Down for longer than the retention window: the meters above are empty
      // because the data is gone, not because the host reported zeroes.
      (h.no_samples ? ' · no readings left' : ''));
    if (why) {
      var wl = el('div', 'sub why', why);
      wl.style.color = h.status === 'down' ? s.css : 'var(--muted)';
      a.appendChild(wl);
    }
    if (h.collector_version) {
      var v = el('span', h.collector_outdated ? 'ver old' : 'ver', ' · v' + h.collector_version);
      if (h.collector_outdated) {
        v.title = 'Older than v' + data.collector_newest +
                  ', which other hosts are running. Re-run install.sh here.';
      }
      sub.appendChild(v);
    }
    a.appendChild(sub);
    grid.appendChild(a);
  });
  frag.appendChild(grid);
  root.replaceChildren(frag);
}

/* ---------- sparkline ---------- */

var NS = 'http://www.w3.org/2000/svg';

function sparkline(points, colorVar, th, opts) {
  /* points: [{ts, v}] with v possibly null. `opts` is optional:
       gap  seconds; two neighbouring points further apart than this are
            drawn as a break, not a line across time nobody reported
       tip  function(point) -> tooltip text, in place of "v% · date"
     `th` is this host's effective
     {warn, crit} for the metric, which is what turns a floating line into a
     line with a position: 14% means nothing on its own, and everything once
     you can see it is nowhere near the 85 that would matter.

     The scale is fixed 0-100 rather than fitted to the data. Auto-scaling would
     make two percentage points of idle CPU jitter fill the panel and look
     like an event. */
  var W = 600, H = 84, PAD = 3;
  var svg = document.createElementNS(NS, 'svg');
  svg.setAttribute('class', 'spark');
  svg.setAttribute('viewBox', '0 0 ' + W + ' ' + H);
  svg.setAttribute('preserveAspectRatio', 'none');

  var real = points.filter(function (p) { return p.v !== null && p.v !== undefined; });
  if (real.length < 2) {
    var t = document.createElementNS(NS, 'text');
    t.setAttribute('x', 0); t.setAttribute('y', H / 2);
    t.setAttribute('fill', 'var(--muted)');
    t.setAttribute('font-size', '13');
    t.textContent = 'not enough history yet';
    svg.appendChild(t);
    return svg;
  }

  var t0 = points[0].ts, t1 = points[points.length - 1].ts;
  var span = Math.max(1, t1 - t0);
  /* opts.max rescales a series that is not a percentage (a runtime in
     seconds, a voltage). Still fixed rather than fitted, for the same reason. */
  opts = opts || {};
  var top = opts.max || 100;
  var x = function (p) { return ((p.ts - t0) / span) * W; };
  var y = function (v) { return H - PAD - (Math.max(0, Math.min(top, v)) / top) * (H - PAD * 2); };

  function rule(v, colour, dash) {
    var l = document.createElementNS(NS, 'line');
    l.setAttribute('x1', 0); l.setAttribute('x2', W);
    l.setAttribute('y1', y(v)); l.setAttribute('y2', y(v));
    l.setAttribute('stroke', colour);
    l.setAttribute('stroke-width', '1');
    l.setAttribute('vector-effect', 'non-scaling-stroke');
    if (dash) l.setAttribute('stroke-dasharray', dash);
    svg.appendChild(l);
    return l;
  }

  /* Bound the plot top and bottom so it reads as an area with a known extent
     rather than open space with a line in it. */
  rule(top, 'var(--grid)');
  rule(0, 'var(--baseline)');

  /* The thresholds, where the host has them. Dashed and drawn under the series
     so they read as guides rather than data. This is the whole point of the
     redesign: the question is never "what is the number", which is printed
     above in 34px -- it is "how much room is left". */
  if (th && th.warn != null) rule(th.warn, 'var(--st-warn)', '4 4');
  if (th && th.crit != null) rule(th.crit, 'var(--st-crit)', '4 4');

  /* break the line across gaps rather than drawing through missing samples */
  opts = opts || {};
  var prev = null;
  function broken(p) {
    var b = !prev || (opts.gap && p.ts - prev.ts > opts.gap);
    prev = p;
    return b;
  }
  var d = '', pen = false;
  points.forEach(function (p) {
    if (p.v === null || p.v === undefined) { pen = false; prev = null; return; }
    if (broken(p)) pen = false;
    d += (pen ? 'L' : 'M') + x(p).toFixed(1) + ' ' + y(p.v).toFixed(1) + ' ';
    pen = true;
  });
  /* Fill under the line, drawn first so the stroke sits on top. Mass beneath
     the trace is what stops it floating: the eye reads the filled area against
     the 0 and 100 rules and gets the proportion without reading a number. */
  /* One closed subpath per contiguous run, matching how the stroke breaks:
     filling straight across a gap would draw an area over minutes the host
     never reported. */
  var area = '', run = [];
  function flushRun() {
    if (run.length > 1) {
      area += 'M' + x(run[0]).toFixed(1) + ' ' + y(0);
      run.forEach(function (p) { area += 'L' + x(p).toFixed(1) + ' ' + y(p.v).toFixed(1); });
      area += 'L' + x(run[run.length - 1]).toFixed(1) + ' ' + y(0) + 'Z';
    }
    run = [];
  }
  prev = null;
  points.forEach(function (p) {
    if (p.v === null || p.v === undefined) { flushRun(); prev = null; return; }
    if (broken(p)) flushRun();
    run.push(p);
  });
  flushRun();
  /* A reading with no neighbour inside the gap draws no line at all, so it
     gets a dot: an isolated sample is still a sample. */
  points.forEach(function (p, i) {
    if (!opts.gap || p.v === null || p.v === undefined) return;
    var a = points[i - 1], b = points[i + 1];
    var near = function (q) {
      return q && q.v !== null && q.v !== undefined && Math.abs(q.ts - p.ts) <= opts.gap;
    };
    if (near(a) || near(b)) return;
    var c = document.createElementNS(NS, 'circle');
    c.setAttribute('class', 'lone');
    c.setAttribute('cx', x(p).toFixed(1)); c.setAttribute('cy', y(p.v).toFixed(1));
    c.setAttribute('r', '2.5');
    c.setAttribute('fill', colorVar);
    svg.appendChild(c);
  });
  if (area) {
    var fill = document.createElementNS(NS, 'path');
    fill.setAttribute('d', area);
    fill.setAttribute('fill', colorVar);
    fill.setAttribute('opacity', '0.16');
    fill.setAttribute('stroke', 'none');
    svg.appendChild(fill);
  }

  var path = document.createElementNS(NS, 'path');
  path.setAttribute('d', d.trim());
  path.setAttribute('fill', 'none');
  path.setAttribute('stroke', colorVar);
  path.setAttribute('stroke-width', '2');
  path.setAttribute('vector-effect', 'non-scaling-stroke');
  path.setAttribute('stroke-linejoin', 'round');
  path.setAttribute('stroke-linecap', 'round');
  svg.appendChild(path);

  /* hover crosshair + tooltip */
  var vline = document.createElementNS(NS, 'line');
  vline.setAttribute('stroke', 'var(--baseline)');
  vline.setAttribute('stroke-width', '1');
  vline.setAttribute('vector-effect', 'non-scaling-stroke');
  vline.setAttribute('y1', 0); vline.setAttribute('y2', H);
  vline.style.display = 'none';
  svg.appendChild(vline);

  var dotm = document.createElementNS(NS, 'circle');
  dotm.setAttribute('r', '4');
  dotm.setAttribute('fill', colorVar);
  dotm.setAttribute('stroke', 'var(--surface-1)');
  dotm.setAttribute('stroke-width', '2');
  dotm.style.display = 'none';
  svg.appendChild(dotm);

  function move(ev) {
    var r = svg.getBoundingClientRect();
    if (!r.width) return;
    var cx = ((ev.touches ? ev.touches[0].clientX : ev.clientX) - r.left) / r.width * W;
    var best = null, bd = Infinity;
    real.forEach(function (p) {
      var dd = Math.abs(x(p) - cx);
      if (dd < bd) { bd = dd; best = p; }
    });
    if (!best) return;
    vline.setAttribute('x1', x(best)); vline.setAttribute('x2', x(best));
    vline.style.display = '';
    dotm.setAttribute('cx', x(best)); dotm.setAttribute('cy', y(best.v));
    dotm.style.display = '';
    /* Date and time at every range, not just the time: on a 1y chart the
       time of day is the one part that tells you nothing. */
    tipEl.textContent = opts.tip ? opts.tip(best) : best.v.toFixed(1) + '% · ' +
      new Date(best.ts * 1000).toLocaleString([], {
        year: 'numeric', month: 'short', day: 'numeric',
        hour: '2-digit', minute: '2-digit' });
    tipEl.style.display = 'block';
    var tw = tipEl.offsetWidth;
    var px = (ev.touches ? ev.touches[0].clientX : ev.clientX);
    tipEl.style.left = Math.max(6, Math.min(window.innerWidth - tw - 6, px - tw / 2)) + 'px';
    tipEl.style.top = (r.top - tipEl.offsetHeight - 8) + 'px';
  }
  function leave() {
    vline.style.display = 'none'; dotm.style.display = 'none'; tipEl.style.display = 'none';
  }
  svg.addEventListener('mousemove', move);
  svg.addEventListener('mouseleave', leave);
  svg.addEventListener('touchstart', move, { passive: true });
  svg.addEventListener('touchmove', move, { passive: true });
  svg.addEventListener('touchend', leave);
  return svg;
}

/* Axis labels live in HTML, not in the SVG: the chart uses
   preserveAspectRatio="none" so the plot stretches to the panel width, which
   would stretch any text inside it too. */
function spanLabel(minutes) {
  if (minutes < 120) return minutes + ' min ago';
  if (minutes < 2880) return Math.round(minutes / 60) + ' h ago';
  if (minutes < 43200) return Math.round(minutes / 1440) + ' d ago';
  return Math.round(minutes / 43200) + ' mo ago';
}

/* What one point on a disk chart is. Every bucketed tier is the fullest single
   reading in its bucket, never an average, and the caption says so. */
var DISK_RES = {
  raw:       { cap: ' · each reading', tip: 'reading' },
  '5min':    { cap: ' · 5-min max',    tip: '5-min max' },
  '15min':   { cap: ' · 15-min max',   tip: '15-min max' },
  hourly:    { cap: ' · hourly max',   tip: 'hourly max' },
  '3hourly': { cap: ' · 3-hour max',   tip: '3-hour max' },
  '6hourly': { cap: ' · 6-hour max',   tip: '6-hour max' },
  daily:     { cap: ' · daily max',    tip: 'daily max' }
};

function chartCaption(th, minutes, resolution, label) {
  var c = el('div', 'cap');
  c.appendChild(el('span', null, spanLabel(minutes) + (label !== undefined ? label :
    (resolution === 'hourly' ? ' · hourly' : resolution === 'daily' ? ' · daily' : ''))));
  var mid = el('span', null);
  if (th && th.warn != null) {
    mid.appendChild(el('span', 'capw', 'warn ' + th.warn + '%'));
    if (th.crit != null) {
      mid.appendChild(document.createTextNode('  '));
      mid.appendChild(el('span', 'capc', 'crit ' + th.crit + '%'));
    }
  }
  c.appendChild(mid);
  c.appendChild(el('span', null, 'now'));
  return c;
}

/* ---------- detail ---------- */

function renderDetailWhy(c) {
  var text = reachText(c);
  if (!text) return null;
  var s = hostStyle(c);
  var b = el('div', 'why-banner', s.label + ' — ' + text);
  b.style.setProperty('--st', s.css);
  if (c.stale) {
    var r = c.reachability || {};
    /* Two different sentences, because "these numbers are old" and "there are
       no numbers" send you to look at different things. A host down for longer
       than the retention window keeps its place here with nothing left to
       show, and that empty page is the register doing its job -- not a panel
       that failed to load. */
    var probe = r.checked_at
      ? ' Last probe ' + fmtAge(Math.max(0, (c.ts + c.age_seconds) - r.checked_at)) +
        ' ago via ' + (r.via || '?') +
        (r.address_source ? ', address from ' + r.address_source : '') + '.'
      : '';
    b.appendChild(el('div', 'why-sub',
      (c.no_samples
        ? 'No readings left: everything this host reported has aged out. It ' +
          'last reported ' + fmtAge(c.age_seconds) + '.'
        : 'Readings below are from ' + fmtAge(c.age_seconds) + '.') + probe));
  }
  var bn = c.status === 'down' ? bmcNote(c) : null;
  if (bn) b.appendChild(el('div', 'why-sub', 'Management controller: ' + bn + '.'));
  return b;
}

/* Removing a host from the dashboard -- the counterpart to a fleet list that
   no longer forgets anyone on its own.

   Offered only while a host is silent. One that is still reporting would
   re-register itself on its next push, within the minute, so the button would
   be a lie; and "is this machine still ours?" is a question only ever asked
   about a card that has gone quiet. */
function forgetRow(host, c) {
  if (!c.stale) return null;
  var row = el('div', 'forget');
  var b = el('button', 'link', 'Forget this host');
  b.type = 'button';
  b.title = 'Remove ' + host + ' from netdash, with its samples, history and ' +
            'acknowledgements. The event log keeps what happened.';
  b.onclick = function () {
    if (!window.confirm('Forget ' + host + '?\n\nIt leaves the dashboard along ' +
        'with its samples, history and acknowledgements. What happened to it ' +
        'stays in the event log, and if it ever reports again it comes back.')) {
      return;
    }
    b.disabled = true;
    fetch('/api/host/' + encodeURIComponent(host) + '/forget', { method: 'POST' })
      .then(function (res) {
        if (!res.ok) {
          return res.json().then(function (body) {
            throw new Error(body.error || res.status);
          });
        }
        window.location.hash = '#/';
      })
      .catch(function (e) {
        b.disabled = false;
        alert('Could not forget ' + host + ': ' + e.message);
      });
  };
  row.appendChild(b);
  row.appendChild(el('span', null, c.no_samples
    ? ' — silent for ' + fmtDur(c.age_seconds) + ', and nothing it reported is left'
    : ' — silent for ' + fmtDur(c.age_seconds)));
  return row;
}

var CATEGORY_LABEL = { temperature: 'temperature', fan: 'fans', power: 'power supplies',
                       voltage: 'voltages', other: 'other' };

function servicesPanel(c) {
  var p = el('div', 'panel');
  p.appendChild(el('h2', null, 'Services'));
  c.services.forEach(function (s) {
    var st2 = svcStyle(s);
    var head = el('div', 'proj svchead');
    head.style.setProperty('--st', st2.css);
    head.appendChild(el('span', 'pdot'));
    head.appendChild(el('span', 'fname', s.name));
    head.appendChild(el('span', 'pval', st2.glyph + ' ' + svcText(s)));
    head.title = svcTitle(s);
    p.appendChild(head);

    if (s.role === 'bmc') {
      /* Said in words, because a BMC row under a host reads as part of that
         host otherwise -- and the point of it is that it is not. */
      p.appendChild(el('div', 'sub', 'Management controller of ' + c.host +
        (s.target ? ' at ' + s.target : '') + ' — separate hardware, checked ' +
        'whether or not ' + c.host + ' itself is up.'));
    }
    p.appendChild(el('div', 'sub', 'Checks: ' + s.checks));
    if (s.state === 'disabled') return;
    if (s.detail) p.appendChild(el('div', 'sub', s.detail));
    var when = [];
    if (s.role !== 'bmc' && s.target) when.push(s.target);
    if (s.checked_at) {
      when.push('checked ' + fmtAge(s.age_seconds) +
                (s.latency_ms !== null && s.latency_ms !== undefined ? ' in ' + s.latency_ms + ' ms' : ''));
    }
    when.push('every ' + fmtDur(s.interval_seconds));
    if (s.auth) when.push(s.auth === 'token' ? 'with a token' : 'with a password');
    p.appendChild(el('div', 'sub', when.join(' · ')));

    var f = s.facts || {};
    var fx = [];
    if (f.version) fx.push('version ' + f.version);
    if (f.torrentCount !== undefined) {
      fx.push(f.torrentCount + ' torrent' + (f.torrentCount === 1 ? '' : 's') + ', ' +
              (f.activeTorrentCount || 0) + ' active, ' + (f.pausedTorrentCount || 0) + ' paused');
    }
    if (f.addresses && f.addresses.length) fx.push('resolves to ' + f.addresses.join(', '));
    if (f.reach) {
      Object.keys(f.reach).forEach(function (k) { fx.push(k.toUpperCase() + ': ' + f.reach[k]); });
    }
    if (fx.length) p.appendChild(el('div', 'sub', fx.join(' · ')));

    var hw = s.hardware;
    if (hw) {
      if (hw.status === 'unknown') {
        p.appendChild(el('div', 'sub', 'Hardware sensors: unknown — ' + (hw.reason || 'not read')));
      } else {
        var counts = hw.counts || {};
        var line = Object.keys(counts).sort().map(function (k) {
          var n = counts[k], tot = n.ok + n.warning + n.critical + n.unknown;
          return (CATEGORY_LABEL[k] || k) + ' ' + n.ok + '/' + tot + ' ok';
        });
        if (hw.max_temp_c !== null && hw.max_temp_c !== undefined) {
          line.push('max ' + Math.round(hw.max_temp_c) + '°C');
        }
        if (hw.power) line.push('chassis power ' + hw.power);
        p.appendChild(el('div', 'sub', 'Hardware sensors: ' + line.join(' · ') +
          (hw.checked_at ? ' · read ' + fmtAge(Math.max(0, Math.floor(Date.now() / 1000) - hw.checked_at)) : '')));
        (hw.problems || []).forEach(function (x) {
          var r = el('div', 'proj');
          r.style.setProperty('--st', x.severity === 'critical' ? 'var(--st-crit)' : 'var(--st-warn)');
          r.appendChild(el('span', 'pdot'));
          r.appendChild(el('span', 'fname', x.name));
          r.appendChild(el('span', 'pval', x.reading));
          p.appendChild(r);
        });
      }
    }
  });
  return p;
}

/* A disk point's tooltip. A raw reading is a moment, and says when it was
   taken. A bucket is an interval: its start is not when anything was
   measured, so it is shown as start-end, with when the peak was read where
   that is known, how many readings stand behind it, and whether it is whole. */
function diskTip(x, res, bucket, now) {
  var day = { year: 'numeric', month: 'short', day: 'numeric' };
  var hm = { hour: '2-digit', minute: '2-digit' };
  var at = function (t, o) { return new Date(t * 1000).toLocaleString([], o); };
  var full = { year: 'numeric', month: 'short', day: 'numeric',
               hour: '2-digit', minute: '2-digit' };
  var parts = [x.pct.toFixed(1) + '%'];
  if (x.used_bytes != null && x.total_bytes) {
    parts.push(fmtBytes(x.used_bytes) + ' / ' + fmtBytes(x.total_bytes));
  }
  if (res === 'raw') {
    parts.push('reading at ' + at(x.ts, merge2(full, { second: '2-digit' })));
    return parts.join(' · ');
  }
  parts.push((DISK_RES[res] || DISK_RES.hourly).tip);
  var end = bucket ? x.ts + bucket : null;
  if (res === 'daily') {
    parts.push(at(x.ts, day));
  } else if (end) {
    /* The end is exclusive; show it as the minute the bucket ran up to. */
    parts.push(at(x.ts, full) + '–' + at(end, hm));
  } else {
    parts.push('from ' + at(x.ts, full));
  }
  if (x.peak_ts) parts.push('peak at ' + at(x.peak_ts, hm));
  if (x.samples != null) parts.push(x.samples + (x.samples === 1 ? ' reading' : ' readings'));
  if (x.capacity_changed) {
    parts.push('capacity changed ' + fmtBytes(x.total_min) + ' → ' + fmtBytes(x.total_max));
  }
  if (x.coverage === 'partial') {
    /* The server's clock, not this browser's: a wall panel a few minutes
       out would otherwise call the current bucket expired. */
    parts.push(end && end > (now || Date.now() / 1000) ? 'so far, still in progress'
                                              : 'partial: some readings already expired');
  }
  else if (res === 'daily' && x.coverage == null) parts.push('older summary, may be incomplete');
  return parts.join(' · ');
}
function merge2(a, b) { var o = {}, k; for (k in a) o[k] = a[k]; for (k in b) o[k] = b[k]; return o; }

function renderDetail(host, data, range) {
  var c = data.current, s = hostStyle(c);
  range = range || '24h';
  titleEl.textContent = host;
  metaEl.textContent = c.source === 'services'
    ? 'no collector · known from its service checks' +
      (c.reachability && c.reachability.address ? ' · ' + c.reachability.address : '')
    : (c.os || 'unknown os') + ' · ' + fmtUptime(c.uptime_seconds) +
      ' · ' + (c.stale ? 'last seen ' : 'updated ') + fmtAge(c.age_seconds) +
      (c.collector_version ? ' · collector v' + c.collector_version : '');

  var frag = document.createDocumentFragment();

  /* Every number below this point predates whatever went wrong. Say so once,
     at the top, rather than leaving the reader to notice the timestamp. */
  var why = renderDetailWhy(c);
  if (why) frag.appendChild(why);

  var back = el('div', 'banner');
  var hi = osIcon(c.os); hi.classList.add('osicon-lg');
  back.appendChild(hi);
  var a = el('a', null, '← All hosts');
  a.href = '#/'; a.style.color = 'inherit';
  back.appendChild(a);
  var chip = el('span', 'chip');
  chip.style.setProperty('--st', s.css);
  chip.style.marginLeft = '14px';
  var dot = el('span', 'dot'); dot.style.background = s.css; chip.appendChild(dot);
  var g = el('span', 'glyph', s.glyph); g.style.color = s.css; chip.appendChild(g);
  chip.appendChild(el('span', null, s.label));
  back.appendChild(chip);
  /* The same badge the overview card carries, beside the status chip. As
     muted text at the end of the header line "EOL 2026-09-30" was easy to
     miss (issue #3); the date is in the badge's tooltip. */
  var eb = eolBadge(c.eol);
  if (eb) back.appendChild(eb);
  /* A jail or container lives and dies with the machine under it, so that
     machine is one click away. Only when config names it: nothing inside a
     jail can see its host's name. */
  if (c.parent) {
    var pa = el('a', 'parent', (c.is_container ? c.virt : 'runs') + ' on ' + c.parent);
    pa.href = '#/host/' + encodeURIComponent(c.parent);
    back.appendChild(pa);
  }
  back.appendChild(rangePicker(host, range));
  frag.appendChild(back);

  var panels = el('div', 'panels');

  /* CPU */
  var p1 = el('div', 'panel');
  var cb = c.metric_basis && c.metric_basis.cpu;
  p1.appendChild(el('h2', null, cb && cb.quantity === 'load' ? 'CPU load' : 'CPU utilisation'));
  var b1 = el('div', 'big');
  b1.appendChild(document.createTextNode(fmtPct(c.cpu.pct)));
  p1.appendChild(b1);
  if (metricBasisText(c, 'cpu')) {
    var cbl = el('div', 'sub', metricBasisText(c, 'cpu'));
    cbl.title = basisTitle(c, 'cpu') || '';
    p1.appendChild(cbl);
  }
  telemetryLines(p1, c, 'cpu');
  var th = c.thresholds || data.thresholds || {};
  p1.appendChild(sparkline(data.history.map(function (h) {
    return { ts: h.ts, v: h.cpu_pct };
  }), st(c.cpu.status).css, th.cpu));
  p1.appendChild(chartCaption(th.cpu, data.minutes || 60, data.resolution));
  panels.appendChild(p1);

  /* Memory */
  var p2 = el('div', 'panel');
  p2.appendChild(el('h2', null, 'Memory'));
  var b2 = el('div', 'big');
  b2.appendChild(document.createTextNode(fmtPct(c.mem.pct)));
  var u2 = el('span', 'unit', c.mem.total_bytes
    ? '  ' + fmtBytes(c.mem.used_bytes) + ' / ' + fmtBytes(c.mem.total_bytes) : '');
  b2.appendChild(u2);
  p2.appendChild(b2);
  if (metricBasisText(c, 'mem')) {
    var mbl = el('div', 'sub', metricBasisText(c, 'mem'));
    mbl.title = basisTitle(c, 'mem') || '';
    p2.appendChild(mbl);
  }
  telemetryLines(p2, c, 'mem');
  p2.appendChild(sparkline(data.history.map(function (h) {
    return { ts: h.ts, v: h.mem_pct };
  }), st(c.mem.status).css, th.mem));
  p2.appendChild(chartCaption(th.mem, data.minutes || 60, data.resolution));
  panels.appendChild(p2);

  /* Disk -- every real mount, worst first */
  /* One panel per mount, built exactly like the CPU and memory panels above:
     a number, a full-height trace against this host's own thresholds, and a
     caption saying what the axis means. Disk used to be the odd one out here
     -- a stack of bars with no history at all -- which made the one metric
     whose whole story is "which way is it going" the only one you could not
     see going anywhere.

     Per mount rather than one chart for the fullest: the fullest mount and the
     one that is actually filling are routinely different, and a single trace
     would hide exactly the case worth catching. */
  var dh = data.disk_history || {};
  var dmeta = data.disk_meta || {};
  /* A server from before disk_meta existed answered hourly or daily. */
  var dres = DISK_RES[data.disk_resolution] ? data.disk_resolution
           : data.disk_resolution === 'daily' ? 'daily' : 'hourly';
  var sorted = c.disk.mounts.slice().sort(function (a2, b4) {
    return (b4.pct || 0) - (a2.pct || 0);
  });

  if (!sorted.length) {
    /* An appliance with no filesystem it will report still gets the panel, so
       the blank is visibly a blank rather than a missing section. */
    var p3 = el('div', 'panel');
    p3.appendChild(el('h2', null, 'Disk space'));
    p3.appendChild(el('div', 'big', '–'));
    p3.appendChild(el('div', 'sub', 'no mounts reported'));
    panels.appendChild(p3);
  }

  sorted.forEach(function (d) {
    var pd = el('div', 'panel');
    var diskTitle = el('h2', 'disk-title', 'Disk · ' + d.mount);
    diskTitle.title = d.mount;
    pd.appendChild(diskTitle);

    var bd = el('div', 'big');
    bd.appendChild(document.createTextNode(fmtPct(d.pct)));
    if (d.total_bytes) {
      bd.appendChild(el('span', 'unit',
        '  ' + fmtDiskFree(d)));
    }
    bd.style.color = st(d.status).css;
    pd.appendChild(bd);
    if (diskBasisText(c, d.mount)) {
      var dbl = el('div', 'sub', diskBasisText(c, d.mount));
      dbl.title = basisTitle(c, 'disk', d.mount) || '';
      pd.appendChild(dbl);
    }

    /* Null stays null: a reading the server could not turn into a percentage
       is a break in the line, never an empty disk. */
    var pts = (dh[d.mount] || []).map(function (x) {
      return { ts: x.ts, v: typeof x.pct === 'number' ? x.pct : null, src: x };
    });
    /* st().css, not a bare token: sparkline() drops this straight into a
       stroke/fill attribute, so it has to be a colour value and not the name
       of a custom property. Passing the mount's own status also makes the
       trace change colour at warn and crit exactly as CPU and memory do. */
    pd.appendChild(sparkline(pts, st(d.status).css, th.disk, {
      gap: dmeta.gap_seconds || null,
      tip: function (p) { return diskTip(p.src, dres, dmeta.bucket_seconds, data.now); }
    }));
    pd.appendChild(chartCaption(th.disk, data.minutes || 60, dres, DISK_RES[dres].cap));

    /* The reason to keep history at all, and it belongs next to the trace it
       was fitted from. A percentage is a fact already on the card; a slope is
       the one that says whether to act this week or this quarter. Drawn only
       where the server was willing to fit one -- it returns nothing for a flat
       mount, for too few days, or for an answer years out. */
    if (d.projection) {
      var pj = d.projection, days = pj.days_to_full;
      var line = el('div', 'proj');
      line.style.setProperty('--st', days <= 30 ? 'var(--st-crit)'
                                   : days <= 90 ? 'var(--st-warn)' : 'var(--st-none)');
      line.appendChild(el('span', 'pdot'));
      line.appendChild(el('span', 'fname', 'trend'));
      line.appendChild(el('span', null, '+' + pj.slope_per_day.toFixed(2) + ' pts/day'));
      line.appendChild(el('span', 'pval',
        days === 0 ? 'full' : 'full in ~' + days + ' d'));
      line.title = 'Least-squares fit over ' + pj.days_observed +
        ' days of daily averages. A projection, not a promise.';
      pd.appendChild(line);
    }
    panels.appendChild(pd);
  });

  /* Patches -- no sparkline: this moves once a day, and a flat line for 23 of
     every 24 hours would say nothing a number does not. */
  var pp = c.patches || {};
  var ps = patchStyle(pp);
  var p4 = el('div', 'panel');
  p4.appendChild(el('h2', null, 'Patch status'));
  var b4 = el('div', 'big');
  b4.appendChild(document.createTextNode(patchText(pp)));
  b4.style.color = ps.css;
  p4.appendChild(b4);

  if (pp.checked_at) {
    if (pp.security === null || pp.security === undefined) {
      /* Only a declared-unsupported audit is a platform without one; a null
         from a failed or unreported audit is not (issue #64). */
      p4.appendChild(el('div', 'sub', pp.audit === 'unsupported'
        ? 'no security classification available on this platform'
        : 'security not classified by this check — not a clean result'));
    } else if (pp.other !== null && pp.other !== undefined) {
      p4.appendChild(el('div', 'sub', pp.security + ' security · ' + pp.other + ' other'));
    }
    p4.appendChild(el('div', 'sub',
      (pp.source || 'unknown source') + ' · checked ' + fmtAge(pp.age_seconds)));
    /* One row per pending package, each acknowledged on its own. The list and
       the controls are the same thing here, because "which of these have I
       already looked at" is the question this panel exists to answer, and the
       old single button forced the whole list to be re-acknowledged every time
       any part of it moved. Only 'security' is offered: 'reboot' clears itself
       the moment the host reboots, and nothing else is the thing this was
       asked for. */
    if (pp.status === 'security' && pp.entries && pp.entries.length) {
      /* Alphabetical, so a long list can be scanned. Only the display is
         sorted: the API and the acknowledgements keep the check's order. */
      pp.entries.slice().sort(function (a, b) {
        return byName(a.package, b.package);
      }).forEach(function (it) {
        p4.appendChild(ackRow(host, 'patches', it, it));
      });
      var pending = pp.entries.filter(function (it) { return !it.acknowledged; });
      /* Only worth a row when it saves more than one click: with a single
         package left, its own link is already right there. */
      if (pending.length > 1) {
        var all = el('div', 'sub ackrow');
        all.appendChild(ackButton(host, 'patches',
                                  'acknowledge all ' + pending.length, true));
        p4.appendChild(all);
      } else if (pp.entries.length > 1 && !pending.length) {
        var none = el('div', 'sub ackrow');
        none.appendChild(ackButton(host, 'patches', 'un-acknowledge all', false));
        p4.appendChild(none);
      }
    } else if (pp.packages) {
      /* The same order as the rows above. patch_summary joins with ', '. */
      p4.appendChild(el('div', 'sub',
                        pp.packages.split(', ').sort(byName).join(', ')));
    }
    /* The check counted more than it named, so this host stays loud however
       much of the list is acknowledged. Said plainly, because otherwise it
       reads as a bug: every package on the page is ticked and the badge is
       still red. No acknowledge link -- an unnamed package is one nobody can
       review, which is the whole reason the "(+N more)" group is gone.
       Outside the branch above because the count can be the *whole* story:
       openSUSE Leap's patch-check names nothing at all, so there are no
       entries to hang this off. */
    if (pp.status === 'security' && pp.unnamed_count) {
      p4.appendChild(el('div', 'sub',
        pp.unnamed_count + ' further security ' +
        (pp.unnamed_count === 1 ? 'update was' : 'updates were') +
        ' counted but not named by ' + (pp.source || 'the check') +
        ' — this host cannot be fully acknowledged until it names them'));
    }
    if (pp.reboot_required) {
      p4.appendChild(el('div', 'sub',
        'updates are installed but not running until this host reboots'));
    }
    if (pp.detail) p4.appendChild(el('div', 'sub', pp.detail));
    patchMoreBits(pp).forEach(function (b) { p4.appendChild(el('div', 'sub', b)); });
  } else {
    p4.appendChild(el('div', 'sub',
      'No patch check has run on this host yet — run netdash-patchcheck.'));
  }
  if (c.source !== 'services') panels.appendChild(p4);

  /* The adopted fleet, in full. The overview card carries only a count; this
     is where you come to find out which device and how it is doing. Offline
     first, then by name -- the ordering answers the question that brought you
     here, and everything after the first group is a stable list you can scan
     rather than one that reshuffles as load moves around. */
  if (c.fleet && c.fleet.total) {
    var pf = el('div', 'panel');
    pf.appendChild(el('h2', null, 'Adopted devices'));
    var fs = fleetStyle(c.fleet);
    var bf = el('div', 'big');
    bf.appendChild(document.createTextNode(String(c.fleet.online)));
    bf.appendChild(el('span', 'unit', '  of ' + c.fleet.total + ' online'));
    bf.style.color = fs.css;
    pf.appendChild(bf);

    var list = el('div', 'mounts');
    c.fleet.members.slice().sort(function (x, y) {
      if (x.online !== y.online) return x.online ? 1 : -1;
      return String(x.name).localeCompare(String(y.name));
    }).forEach(function (m) {
      var sub = [m.model, m.online ? fmtUptime(m.uptime_seconds) : null,
                 m.firmware ? 'fw ' + m.firmware : null,
                 m.firmware_updatable ? 'update available' : null]
                .filter(Boolean).join(' · ');
      if (!m.online) {
        /* An offline device reports no statistics at all, so a meter would draw
           an empty bar next to a name and read as "0%, fine". Say the state. */
        var d = el('div', 'fleet-off');
        d.appendChild(el('span', 'pdot'));
        d.appendChild(el('span', 'fname', m.name));
        d.appendChild(el('span', 'fstate', (m.state || 'OFFLINE').toLowerCase()));
        d.title = sub;
        list.appendChild(d);
        list.appendChild(el('div', 'sub', sub));
        return;
      }
      /* Memory rather than CPU: on switches and APs CPU is near-idle noise,
         and memory is the number that actually creeps. */
      list.appendChild(meter(m.name, m.mem_pct, m.mem_status,
        sub + (m.cpu_pct !== null ? '  ·  cpu ' + fmtPct(m.cpu_pct) : '')));
    });
    pf.appendChild(list);
    pf.appendChild(el('div', 'sub',
      'Online state is reported by the controller, not probed by netdash.'));
    panels.appendChild(pf);
  }

  /* Service checks, in full: what each one actually proves, what it found,
     and when. The card says "answering"; this is where "answering what,
     asked how" lives -- because a web page that loads is not automations
     running, and the panel should never let one be read as the other. */
  if (c.services && c.services.length) panels.appendChild(servicesPanel(c));
  if (c.storage) panels.appendChild(storagePanel(c));

  /* Support status. Shown only when it is bad news and therefore only when
     there is something to acknowledge -- a panel reading "supported" on every
     other host is the noise the EOL badge already avoids. Kept separate from
     the patch panel on purpose: pending updates are work you can do, and a
     release nobody ships fixes for is not. */
  var ee = c.eol;
  /* A superseded minor release (AlmaLinux 9.4 once 9.6 is out) is shown too,
     as information: the major line is supported, this exact release is not
     getting fixes, and the patch panel is where the upgrade shows up. */
  if (ee && (EOL[ee.status] || ee.superseded_by)) {
    var spec5 = EOL[ee.status] || { label: 'Minor release behind', css: 'var(--st-warn)' };
    var p5 = el('div', 'panel');
    p5.appendChild(el('h2', null, 'Support status'));
    var eb = el('div', 'big', spec5.label);
    eb.style.color = ee.acknowledged ? 'var(--st-none)' : spec5.css;
    eb.style.fontSize = '26px';
    p5.appendChild(eb);
    p5.appendChild(el('div', 'sub',
      (ee.product || 'unknown product') + (ee.cycle ? ' ' + ee.cycle : '') +
      (ee.eol_date ? ' · end of life ' + ee.eol_date : '') +
      (ee.status === 'eol_soon' && ee.days_left !== null
        ? ' · ' + ee.days_left + ' days left' : '')));
    p5.appendChild(el('div', 'sub', ee.status === 'eol'
      ? 'Upstream ships no further fixes for this release.'
      : ee.status === 'eol_soon' ? 'Still supported, but not for much longer.'
      : 'The ' + ee.cycle + ' line is supported; this minor release is not.'));
    var cov = eolCoverageText(ee);
    if (cov) p5.appendChild(el('div', 'sub', cov));
    p5.appendChild(el('div', 'sub',
      ee.source === 'config' ? 'per server.json' : 'per endoflife.date'));
    if (ee.acknowledged && ee.status === 'eol_soon') {
      /* The one thing worth promising in writing, since it is the whole
         reason acknowledging this is safe to do. */
      p5.appendChild(el('div', 'sub',
        'Will show again by itself when this release goes properly past EOL.'));
    }
    if (ee.ackable) p5.appendChild(ackRow(host, 'eol', ee));
    panels.appendChild(p5);
  }

  /* What actually happened, as opposed to what is happening. Everything else
     on this page is a photograph of now; with 24 hours of samples and the
     reachability verdict living in memory, a four-minute outage at 03:00 used
     to leave no trace anywhere at all. */
  if (data.events && data.events.length) {
    var pe = el('div', 'panel');
    pe.appendChild(el('h2', null, 'Recent changes'));
    var log = el('div', 'events');
    data.events.slice(0, 12).forEach(function (ev) {
      /* A service's states are its own words (failing, auth refused...), not
         a host's, so they take the service palette. The detail names it. */
      var isSvc = String(ev.kind || '').indexOf('service:') === 0;
      var to = isSvc ? svcStyle({ state: ev.to_state }) : st(ev.to_state);
      var row = el('div', 'ev');
      row.style.setProperty('--st', to.css);
      row.appendChild(el('span', 'pdot'));
      row.appendChild(el('span', 'evwhen', fmtAge(data.now - ev.ts)));
      row.appendChild(el('span', 'evwhat',
        (ev.from_state || '?') + ' → ' + ev.to_state));
      if (ev.detail) {
        var dt = el('span', 'evwhy', ev.detail);
        dt.title = ev.detail;
        row.appendChild(dt);
      }
      log.appendChild(row);
    });
    pe.appendChild(log);
    panels.appendChild(pe);
  }

  frag.appendChild(panels);
  var fg = forgetRow(host, c);
  if (fg) frag.appendChild(fg);
  root.replaceChildren(frag);
}

/* ---------- UPS ----------

   A UPS is not a host, and nothing here draws it as one: no CPU, memory,
   disk, OS or patch rows, because it has none and a card with them would be
   inventing them. Two axes, kept apart as the server keeps them: what the UPS
   says about power, and whether we could ask it. A UPS we cannot read is
   neither on battery nor fine -- its last reading is shown greyed, with its
   age, as the last thing known.

   Every string here that came from the UPS (model, firmware, flags, alarm
   text, raw variables) is set as textContent via el(), never as markup. */

var UPS_POWER = {
  utility: { status: 'ok',       word: 'On utility power' },
  battery: { status: 'warning',  word: 'On battery' },
  bypass:  { status: 'warning',  word: 'On bypass — load not protected' },
  off:     { status: 'critical', word: 'Output off' },
  unknown: { status: 'unknown',  word: 'Power state unknown' }
};
var UPS_COMM = {
  ok: 'reading normally', failing: 'poll failing', lost: 'not answering',
  stale: 'no recent reading', pending: 'not read yet', disabled: 'disabled',
  config: 'misconfigured'
};

function upsPower(p) { return UPS_POWER[p] || UPS_POWER.unknown; }

function fmtRuntime(s) {
  if (s === null || s === undefined) return null;
  if (s < 120) return '≈ ' + s + ' s';
  if (s < 7200) return '≈ ' + Math.round(s / 60) + ' min';
  return '≈ ' + (s / 3600).toFixed(1) + ' h';
}
function fmtNum(v, unit, digits) {
  return (v === null || v === undefined) ? null : v.toFixed(digits || 0) + unit;
}

/* The headline: what is feeding the load right now, or that we do not know. */
function upsHeadline(u) {
  if (u.fresh) return upsPower(u.power).word;
  if (!u.enabled) return 'Disabled';
  if (u.config_error) return 'Cannot be read';
  if (!u.reading) return (u.comm && u.comm.state === 'pending') ? 'Not read yet' : 'No reading';
  return 'No current reading';
}

/* Why, in one line: communication first when it is the problem, because then
   every number on the card is old; otherwise the active alarms. */
function upsWhy(u) {
  var c = u.comm || {};
  if (!u.enabled) return 'disabled in server.json';
  if (u.config_error) return u.config_error;
  if (!u.fresh) {
    var r = u.reading;
    return (c.detail || UPS_COMM[c.state] || 'no reading') +
      (r ? ' — last reading ' + fmtAge(r.age_seconds) + ': ' +
           upsPower(r.power).word.toLowerCase() : '');
  }
  var al = upsAlarms(u.reading);
  var txt = al.map(function (a) { return a.text; }).join(' · ');
  if (c.state === 'failing') txt = (txt ? txt + ' · ' : '') + c.detail;
  return txt || null;
}

function upsAlarms(r) {
  return ((r && r.alarms) || []).filter(function (a) {
    return a.severity === 'warning' || a.severity === 'critical' || a.source === 'device';
  });
}

function upsFlagChips(r, fresh) {
  var box = el('div', 'upsflags');
  ((r && r.flags) || []).forEach(function (f) {
    var c = el('span', 'upsflag' + (f.known ? '' : ' unknownflag'), f.flag);
    c.title = f.flag + ': ' + f.meaning;
    if (fresh && (f.severity === 'warning' || f.severity === 'critical')) {
      c.style.setProperty('--st', st(f.severity).css);
      c.classList.add('bad');
    }
    box.appendChild(c);
  });
  return box;
}

/* A meter that shows nothing at all for a missing value -- an empty bar would
   read as 0%, which a UPS that did not report charge has not said. */
function upsMeter(name, pct, status, sub, fresh) {
  if (pct === null || pct === undefined) {
    var m = el('div', 'meter');
    var lbl = el('div', 'lbl');
    lbl.appendChild(el('span', null, name));
    lbl.appendChild(el('span', 'val', 'not reported'));
    m.appendChild(lbl);
    return m;
  }
  var mm = meter(name, pct, fresh ? status : 'unknown', sub);
  if (!fresh) mm.classList.add('old');
  return mm;
}

function upsLevel(v, th, below) {
  if (v === null || v === undefined || !th) return 'unknown';
  if (below) return v < th.crit ? 'critical' : v < th.warn ? 'warning' : 'ok';
  return v >= th.crit ? 'critical' : v >= th.warn ? 'warning' : 'ok';
}

function upsCard(u, now) {
  var s = st(u.status);
  var a = el('a', 'card upscard' + (u.fresh && u.power === 'battery' ? ' onbatt' : ''));
  a.href = '#/ups/' + encodeURIComponent(u.id);
  a.style.setProperty('--st', s.css);
  var r = u.reading || {}, th = u.thresholds || {};

  var row = el('div', 'row1');
  row.appendChild(el('span', 'name', u.name));
  var chip = el('span', 'chip');
  chip.appendChild(el('span', 'dot'));
  chip.appendChild(el('span', 'glyph', s.glyph));
  chip.appendChild(el('span', null, u.status === 'stale' ? 'Stale' : s.label));
  row.appendChild(chip);
  a.appendChild(row);

  var ident = [r.manufacturer, r.model].filter(Boolean).join(' ') || 'UPS';
  var os = el('div', 'os', ident + (u.attached_to ? ' · powers ' + u.attached_to : ''));
  os.title = ident + ' · ' + u.endpoint;
  a.appendChild(os);

  var pw = el('div', 'upspower' + (u.fresh ? '' : ' old'), upsHeadline(u));
  pw.style.setProperty('--st', u.fresh ? st(upsPower(u.power).status).css : 'var(--st-none)');
  if (u.fresh && u.power_since) pw.title = 'since ' + new Date(u.power_since * 1000).toLocaleString();
  a.appendChild(pw);

  if (u.reading) {
    a.appendChild(upsMeter('Battery', r.charge_pct, upsLevel(r.charge_pct, th.charge, true),
      r.runtime_seconds !== null && r.runtime_seconds !== undefined
        ? 'runtime ' + fmtRuntime(r.runtime_seconds) + ' (UPS estimate)' : 'runtime not reported',
      u.fresh));
    a.appendChild(upsMeter('Load', r.load_pct, upsLevel(r.load_pct, th.load, false),
      r.realpower_w !== null && r.realpower_w !== undefined ? fmtNum(r.realpower_w, ' W measured')
        : (r.realpower_nominal_w ? 'rated ' + fmtNum(r.realpower_nominal_w, ' W') : ''),
      u.fresh));
    var bits = [fmtNum(r.input_voltage, ' V in', 1), fmtNum(r.output_voltage, ' V out', 1),
                fmtNum(r.temperature_c, ' °C', 1)].filter(Boolean);
    if (bits.length) a.appendChild(el('div', 'sub upsline', bits.join(' · ')));
    a.appendChild(upsFlagChips(r, u.fresh));
  }

  var why = upsWhy(u);
  if (why) {
    var wl = el('div', 'sub why', why);
    wl.style.color = u.status === 'ok' ? 'var(--muted)' : s.css;
    a.appendChild(wl);
  }
  var c = u.comm || {};
  a.appendChild(el('div', 'sub', (c.last_success ? 'read ' + fmtAge(c.age_seconds)
    : 'never read') + ' · NUT ' + u.endpoint));
  return a;
}

function renderUpsTab(data) {
  var list = data.ups || [];
  if (!list.length) {
    return el('div', 'empty', 'No UPS configured — add a ups block to server.json ' +
      '(see "UPS" in the README).');
  }
  var grid = el('div', 'grid');
  list.forEach(function (u) { grid.appendChild(upsCard(u, data.now)); });
  return grid;
}

/* The header's words for UPSes. Power trouble and lost contact are different
   news, and both are news. */
function upsNews(list) {
  var out = [];
  var batt = list.filter(function (u) { return u.fresh && u.power === 'battery'; }).length;
  var off = list.filter(function (u) { return u.fresh && (u.power === 'off' || u.power === 'bypass'); }).length;
  var alarm = list.filter(function (u) {
    return u.fresh && u.power === 'utility' && (u.status === 'warning' || u.status === 'critical');
  }).length;
  var lost = list.filter(function (u) { return u.enabled && !u.fresh; }).length;
  if (batt) out.push(batt === 1 && list.length === 1 ? 'UPS ON BATTERY' : batt + ' UPS ON BATTERY');
  if (off) out.push(off + ' UPS not protecting its load');
  if (alarm) out.push(alarm + ' UPS alarm' + (alarm === 1 ? '' : 's'));
  if (lost) out.push(lost + ' UPS not reporting');
  return out;
}

function kvRow(tbl, k, v, title) {
  if (v === null || v === undefined || v === '') return;
  var r = el('div', 'kvrow');
  r.appendChild(el('span', 'k', k));
  var vv = el('span', 'v', String(v));
  if (title) vv.title = title;
  r.appendChild(vv);
  tbl.appendChild(r);
}

/* Event colours for the UPS kinds: their states are power sources and
   communication words, not host states. */
function upsEventStyle(ev) {
  var k = String(ev.kind || '');
  if (k === 'ups:power') return st(upsPower(ev.to_state).status);
  if (k === 'ups:comm') return ev.to_state === 'lost' ? STATUS.stale : STATUS.ok;
  return st(ev.to_state);
}

function upsRangePicker(id, active) {
  var nav = el('div', 'ranges');
  RANGES.forEach(function (r) {
    var a = el('a', 'range' + (r.id === active ? ' on' : ''), r.label);
    a.href = '#/ups/' + encodeURIComponent(id) + '/' + r.id;
    nav.appendChild(a);
  });
  return nav;
}

function upsChart(title, hist, key, big, opts, caption, gap) {
  var p = el('div', 'panel');
  p.appendChild(el('h2', null, title));
  var b = el('div', 'big');
  b.appendChild(document.createTextNode(big === null || big === undefined ? '–' : big));
  p.appendChild(b);
  var o = { gap: gap };
  for (var k in opts) o[k] = opts[k];
  p.appendChild(sparkline(hist.map(function (h) { return { ts: h.ts, v: h[key] }; }),
    o.colour || 'var(--st-ok)', o.th, o));
  p.appendChild(caption);
  return p;
}

function renderUpsDetail(id, data, range) {
  var u = data.current, s = st(u.status), r = u.reading || {}, c = u.comm || {};
  var th = u.thresholds || {};
  range = range || '24h';
  titleEl.textContent = u.name;
  metaEl.textContent = 'UPS · NUT ' + u.endpoint + ' · ' +
    (c.last_success ? 'read ' + fmtAge(c.age_seconds) : 'never read');

  var frag = document.createDocumentFragment();
  if (!u.fresh && u.enabled) {
    var wb = el('div', 'why-banner', u.reading
      ? 'No current reading — every value below is from ' + fmtAge(r.age_seconds) +
        ' and is not the state now.'
      : upsHeadline(u) + '.');
    wb.style.setProperty('--st', s.css);
    wb.appendChild(el('div', 'why-sub', c.detail || ''));
    frag.appendChild(wb);
  }

  var back = el('div', 'banner');
  var a = el('a', null, '← UPS');
  a.href = '#/ups'; a.style.color = 'inherit';
  back.appendChild(a);
  var chip = el('span', 'chip');
  chip.style.setProperty('--st', s.css);
  chip.style.marginLeft = '14px';
  var dot = el('span', 'dot'); dot.style.background = s.css; chip.appendChild(dot);
  var g = el('span', 'glyph', s.glyph); g.style.color = s.css; chip.appendChild(g);
  chip.appendChild(el('span', null, u.status === 'stale' ? 'Stale' : s.label));
  back.appendChild(chip);
  if (u.attached_to) {
    var pa = el('a', 'parent', 'powers ' + u.attached_to);
    pa.href = '#/host/' + encodeURIComponent(u.attached_to);
    back.appendChild(pa);
  }
  back.appendChild(upsRangePicker(id, range));
  frag.appendChild(back);

  var panels = el('div', 'panels');

  /* Power and alarms */
  var p0 = el('div', 'panel');
  p0.appendChild(el('h2', null, 'Power'));
  var b0 = el('div', 'big upspower' + (u.fresh ? '' : ' old'), upsHeadline(u));
  b0.style.setProperty('--st', u.fresh ? st(upsPower(u.power).status).css : 'var(--st-none)');
  p0.appendChild(b0);
  if (u.fresh && u.power_since) {
    p0.appendChild(el('div', 'sub', 'seen this way since ' +
      new Date(u.power_since * 1000).toLocaleString() + ' (as observed by netdash)'));
  }
  p0.appendChild(upsFlagChips(r, u.fresh));
  var al = upsAlarms(u.reading);
  if (al.length) {
    var alog = el('div', 'events');
    al.forEach(function (x) {
      var row = el('div', 'ev');
      row.style.setProperty('--st', st(x.severity).css);
      row.appendChild(el('span', 'pdot'));
      row.appendChild(el('span', 'evwhat', x.code));
      row.appendChild(el('span', 'evwhy', x.text +
        (x.source === 'threshold' ? ' (netdash threshold)' : '')));
      alog.appendChild(row);
    });
    p0.appendChild(alog);
  } else if (u.reading) {
    p0.appendChild(el('div', 'sub', 'no alarms reported'));
  }
  panels.appendChild(p0);

  /* Communication: the other axis */
  var pc = el('div', 'panel');
  pc.appendChild(el('h2', null, 'Communication'));
  var bc = el('div', 'big', UPS_COMM[c.state] || c.state || '–');
  bc.style.fontSize = '22px';
  pc.appendChild(bc);
  var kc = el('div', 'kv');
  kvRow(kc, 'Endpoint', u.endpoint);
  kvRow(kc, 'Last good reading', c.last_success
    ? new Date(c.last_success * 1000).toLocaleString() + ' (' + fmtAge(c.age_seconds) + ')' : 'never');
  kvRow(kc, 'Last attempt', c.last_attempt ? new Date(c.last_attempt * 1000).toLocaleString() : null);
  kvRow(kc, 'Failed polls in a row', c.failures ? String(c.failures) : null);
  kvRow(kc, 'Last error', c.error);
  kvRow(kc, 'Polled every', u.poll_seconds + ' s; stale after ' + u.stale_after_seconds + ' s');
  pc.appendChild(kc);
  panels.appendChild(pc);

  var hist = data.history || [];
  var gap = Math.max(3 * (u.poll_seconds || 30), 120);
  if (data.resolution === 'hourly') gap = 3 * 3600;
  var col = function (v, t, below) {
    return st(u.fresh ? upsLevel(v, t, below) : 'unknown').css;
  };

  panels.appendChild(upsChart('Battery charge', hist, 'charge',
    fmtPct(r.charge_pct), { th: th.charge ? { warn: th.charge.warn, crit: th.charge.crit } : null,
      colour: col(r.charge_pct, th.charge, true),
      tip: function (p) { return p.v.toFixed(0) + '% · ' + new Date(p.ts * 1000).toLocaleString(); } },
    chartCaption(th.charge, data.minutes || 60, data.resolution), gap));

  var rtMax = 0;
  hist.forEach(function (h) { if (h.runtime > rtMax) rtMax = h.runtime; });
  rtMax = Math.max(rtMax, th.runtime_seconds ? th.runtime_seconds.warn * 1.2 : 600, 60);
  var rcap = el('div', 'cap');
  rcap.appendChild(el('span', null, spanLabel(data.minutes || 60) +
    (data.resolution === 'hourly' ? ' · hourly avg' : '')));
  rcap.appendChild(el('span', null, 'UPS estimate · scale 0–' + fmtRuntime(Math.round(rtMax)).replace('≈ ', '')));
  rcap.appendChild(el('span', null, 'now'));
  panels.appendChild(upsChart('Runtime (estimate)', hist, 'runtime',
    fmtRuntime(r.runtime_seconds), { max: rtMax,
      th: th.runtime_seconds ? { warn: th.runtime_seconds.warn, crit: th.runtime_seconds.crit } : null,
      colour: col(r.runtime_seconds, th.runtime_seconds, true),
      tip: function (p) { return fmtRuntime(Math.round(p.v)) + ' · ' + new Date(p.ts * 1000).toLocaleString(); } },
    rcap, gap));

  panels.appendChild(upsChart('Load', hist, 'load', fmtPct(r.load_pct),
    { th: th.load, colour: col(r.load_pct, th.load, false),
      tip: function (p) { return p.v.toFixed(0) + '% · ' + new Date(p.ts * 1000).toLocaleString(); } },
    chartCaption(th.load, data.minutes || 60, data.resolution), gap));

  var hasV = hist.some(function (h) { return h.input_v !== null && h.input_v !== undefined; });
  if (hasV || r.input_voltage !== null && r.input_voltage !== undefined) {
    var vcap = el('div', 'cap');
    vcap.appendChild(el('span', null, spanLabel(data.minutes || 60)));
    vcap.appendChild(el('span', null, 'scale 0–300 V'));
    vcap.appendChild(el('span', null, 'now'));
    panels.appendChild(upsChart('Input voltage', hist, 'input_v',
      fmtNum(r.input_voltage, ' V', 1), { max: 300, colour: 'var(--text-2)',
        tip: function (p) { return p.v.toFixed(1) + ' V · ' + new Date(p.ts * 1000).toLocaleString(); } },
      vcap, gap));
  }

  /* Readings that only appear when the UPS supplies them */
  var pr = el('div', 'panel');
  pr.appendChild(el('h2', null, 'Readings'));
  var kr = el('div', 'kv');
  kvRow(kr, 'Input voltage', fmtNum(r.input_voltage, ' V', 1));
  kvRow(kr, 'Input frequency', fmtNum(r.input_frequency, ' Hz', 1));
  kvRow(kr, 'Output voltage', fmtNum(r.output_voltage, ' V', 1));
  kvRow(kr, 'Battery voltage', r.battery_voltage !== null && r.battery_voltage !== undefined
    ? fmtNum(r.battery_voltage, ' V', 1) +
      (r.battery_voltage_nominal ? ' (nominal ' + fmtNum(r.battery_voltage_nominal, ' V', 1) + ')' : '')
    : null);
  kvRow(kr, 'Temperature', fmtNum(r.temperature_c, ' °C', 1));
  kvRow(kr, 'Battery temperature', fmtNum(r.battery_temperature_c, ' °C', 1));
  kvRow(kr, 'Output power (measured)', fmtNum(r.realpower_w, ' W'));
  kvRow(kr, 'Apparent power (measured)', fmtNum(r.apparent_power_va, ' VA'));
  kvRow(kr, 'Rated power', fmtNum(r.realpower_nominal_w, ' W'),
        'the UPS\'s rating, not what it is drawing now');
  kvRow(kr, 'Rated apparent power', fmtNum(r.power_nominal_va, ' VA'));
  kvRow(kr, 'Low-battery thresholds (UPS)',
    [fmtNum(r.charge_low_pct, '%'), r.runtime_low_seconds !== null && r.runtime_low_seconds !== undefined
      ? fmtRuntime(r.runtime_low_seconds) : null].filter(Boolean).join(' · ') || null);
  if (r.invalid && r.invalid.length) kvRow(kr, 'Implausible values ignored', r.invalid.join(', '));
  if (!u.reading) kr.appendChild(el('div', 'sub', 'no reading yet'));
  pr.appendChild(kr);
  panels.appendChild(pr);

  /* Identity and battery health, in the device's own words */
  var pi = el('div', 'panel');
  pi.appendChild(el('h2', null, 'Device and battery'));
  var ki = el('div', 'kv');
  kvRow(ki, 'Model', r.model);
  kvRow(ki, 'Manufacturer', r.manufacturer);
  kvRow(ki, 'Serial', r.serial);
  kvRow(ki, 'Firmware', [r.firmware, r.firmware_aux].filter(Boolean).join(' / ') || null);
  kvRow(ki, 'Driver', [r.driver, r.driver_version].filter(Boolean).join(' ') || null);
  kvRow(ki, 'Beeper', r.beeper);
  var bat = r.battery || {};
  kvRow(ki, 'Replace battery', u.reading ? (bat.replace_flag ? 'YES — UPS reports RB' : 'not flagged') : null);
  kvRow(ki, 'Last self-test', bat.test_result);
  kvRow(ki, 'Battery type', bat.type);
  kvRow(ki, 'Battery date (device-reported)', bat.reported_date ? bat.reported_date + ' — unverified' : null,
        'battery.date as the UPS reports it. Often a factory default rather than when the battery was fitted; not checked by netdash.');
  kvRow(ki, 'Battery mfr date (device-reported)', bat.reported_mfr_date ? bat.reported_mfr_date + ' — unverified' : null);
  pi.appendChild(ki);
  panels.appendChild(pi);

  /* Events */
  if (data.events && data.events.length) {
    var pe = el('div', 'panel');
    pe.appendChild(el('h2', null, 'Recent changes'));
    var log = el('div', 'events');
    data.events.slice(0, 15).forEach(function (ev) {
      var to = upsEventStyle(ev);
      var row = el('div', 'ev');
      row.style.setProperty('--st', to.css);
      row.appendChild(el('span', 'pdot'));
      row.appendChild(el('span', 'evwhen', fmtAge(data.now - ev.ts)));
      row.appendChild(el('span', 'evwhat', String(ev.kind).replace(/^ups:/, '') + ': ' +
        (ev.from_state || '?') + ' → ' + ev.to_state));
      if (ev.detail) {
        var dt = el('span', 'evwhy', ev.detail);
        dt.title = ev.detail;
        row.appendChild(dt);
      }
      log.appendChild(row);
    });
    pe.appendChild(log);
    panels.appendChild(pe);
  }

  /* Every variable upsd sent, for whatever the panels above do not name. */
  var vars = u.vars || {};
  var names = Object.keys(vars).sort();
  if (names.length) {
    var pv = el('div', 'panel');
    pv.appendChild(el('h2', null, 'All variables (' + names.length + ')'));
    var det = el('details', 'upsvars');
    det.appendChild(el('summary', null, 'show raw NUT variables' + (u.fresh ? '' : ' (last reading)')));
    var kv = el('div', 'kv');
    names.forEach(function (n) { kvRow(kv, n, vars[n]); });
    det.appendChild(kv);
    pv.appendChild(det);
    panels.appendChild(pv);
  }

  frag.appendChild(panels);
  frag.appendChild(el('div', 'sub snote upsnote',
    'Monitoring only: netdash reads this UPS with LIST VAR and sends it no commands. ' +
    'Runtime is the UPS\'s own estimate.'));
  root.replaceChildren(frag);
}

/* ---------- routing + polling ---------- */

var TABS = [
  { id: '',      label: 'All',        title: 'Every host, one line each' },
  { id: 'bare',  label: 'Bare metal', title: 'Hosts reporting no hypervisor' },
  { id: 'vms',   label: 'VMs',        title: 'Hosts reporting a hypervisor' },
  { id: 'containers', label: 'Containers',
    title: 'FreeBSD jails and Linux containers, sharing a host\'s kernel' },
  /* Not a filter over hosts like the others: one row per service check,
     whichever host it is attached to. Its count is checks, not hosts. */
  { id: 'services', label: 'Services',
    title: 'Every service check, one line each, worst first' },
  /* Not hosts either: one card per UPS read over NUT. Shown only when one is
     configured. */
  { id: 'ups', label: 'UPS', title: 'Uninterruptible power supplies, read over NUT' }
];

/* How far back the detail page is looking. Kept in the hash rather than in a
   variable so a range survives a reload and can be linked to -- "here is the
   week that mount started filling" is a URL worth sending someone.

   The server decides resolution from the span, so these are spans and not
   resolutions: past the raw retention window it answers with hourly rollups
   and says so, and the caption below the chart reports what actually came
   back rather than what was asked for. */
var RANGES = [
  { id: '1h',  label: '1h',  minutes: 60 },
  { id: '24h', label: '24h', minutes: 1440 },
  { id: '7d',  label: '7d',  minutes: 10080 },
  { id: '30d', label: '30d', minutes: 43200 },
  { id: '1y',  label: '1y',  minutes: 525600 }
];
function rangeById(id) {
  for (var i = 0; i < RANGES.length; i++) if (RANGES[i].id === id) return RANGES[i];
  return RANGES[1];
}

function rangePicker(host, active) {
  var nav = el('div', 'ranges');
  RANGES.forEach(function (r) {
    var a = el('a', 'range' + (r.id === active ? ' on' : ''), r.label);
    a.href = '#/host/' + encodeURIComponent(host) + '/' + r.id;
    nav.appendChild(a);
  });
  return nav;
}

function currentRoute() {
  var h = location.hash || '#/';
  var m = h.match(/^#\/host\/(.+?)\/([0-9]+[hdy])$/);
  if (m) return { view: 'host', host: decodeURIComponent(m[1]), range: rangeById(m[2]).id };
  m = h.match(/^#\/host\/(.+)$/);
  if (m) return { view: 'host', host: decodeURIComponent(m[1]), range: '24h' };
  m = h.match(/^#\/ups\/(.+?)\/([0-9]+[hdy])$/);
  if (m) return { view: 'ups', id: decodeURIComponent(m[1]), range: rangeById(m[2]).id };
  m = h.match(/^#\/ups\/(.+)$/);
  if (m) return { view: 'ups', id: decodeURIComponent(m[1]), range: '24h' };
  m = h.match(/^#\/(bare|vms|containers|services|ups)$/);
  return { view: 'overview', tab: m ? m[1] : '' };
}

/* Hosts that cannot tell whether they are virtualised appear in no filtered
   tab. Guessing would put them in the wrong one, and a host missing
   from a list is easier to notice than one silently misfiled -- the All tab
   shows everything and says "?" for them. Being down is not "cannot tell":
   the server remembers the last answer, so an outage keeps its tab. */
/* ---------- services table ----------

   Every check on one screen, read across: which service, on which host, at
   what address and port, asked how, and with what answer since when. Worst
   first, because the job of this view is finding the one that is wrong;
   within a severity, by name, so the list holds still between refreshes.

   The host's own status rides along as a small dot beside its name, and is
   never merged into the service's: "Plex failing on a host that is DOWN" and
   "Plex failing on a host that is fine" send you to different places. */
var SVC_ORDER = { critical: 0, warning: 1, unknown: 2, ok: 3 };

function allServices(hosts) {
  var out = [];
  hosts.forEach(function (h) {
    (h.services || []).forEach(function (s) { out.push({ svc: s, host: h }); });
  });
  return out;
}

function svcRank(s) {
  return s.state === 'disabled' ? 9 : (SVC_ORDER[s.severity] !== undefined ? SVC_ORDER[s.severity] : 2);
}

/* The one line that says why a service reads the way it does. When it is
   answering, that is what it answered with; otherwise the failure itself. */
function svcSummary(s) {
  if (s.state === 'disabled') return 'disabled in server.json';
  if (s.state === 'ok' && s.role === 'bmc') {
    var hw = s.hardware || {};
    return hwText(hw) + (hw.reason && !hw.error ? ' — ' + hw.reason : '');
  }
  if (s.state === 'ok') {
    return (s.detail || 'answering') + (s.facts && s.facts.version ? ' · ' + s.facts.version : '');
  }
  return s.detail || svcStyle(s).word;
}

/* The status cell's word. A reachable BMC whose sensors are bad is the one
   place the word and the colour come from different fields, so say both. */
function svcStatusWord(s) {
  if (s.state === 'ok' && s.role === 'bmc') {
    return s.severity === 'ok' ? 'reachable' : 'reachable, ' + hwText(s.hardware);
  }
  return svcStyle(s).word;
}

var SVC_COLS = [
  ['', 'scdot'], ['Service', 'scname'], ['Host', 'schost'], ['Address', 'scaddr'],
  ['Port', 'scports'], ['Probe', 'scprobe'], ['Status', 'scstate'],
  ['Detail', 'scdetail'], ['Since', 'scsince'], ['Checked', 'scchecked'],
  ['Latency', 'sclat']
];

function serviceTableRow(s, h, now) {
  var st2 = svcStyle(s);
  var a = el('a', 'srow' + (s.state === 'disabled' ? ' isoff' : ''));
  a.href = '#/host/' + encodeURIComponent(h.host);
  a.style.setProperty('--st', st2.css);
  a.title = svcTitle(s);

  a.appendChild(el('span', 'scdot'));
  a.appendChild(el('span', 'scname', s.name));

  var hc = el('span', 'schost');
  var hs = hostStyle(h);
  var hd = el('span', 'shdot');
  hd.style.background = hs.css;
  hc.appendChild(hd);
  hc.appendChild(document.createTextNode(h.host));
  hc.title = h.host + ': ' + hs.label + (s.role === 'bmc'
    ? ' — this is the host\'s own status; the BMC is checked separately' : '');
  a.appendChild(hc);

  a.appendChild(el('span', 'scaddr', s.address || '–'));
  a.appendChild(el('span', 'scports', (s.ports || []).join(', ') || '–'));
  a.appendChild(el('span', 'scprobe', s.probe || s.kind));

  var sc = el('span', 'scstate', st2.glyph + ' ' + svcStatusWord(s));
  sc.style.color = st2.css;
  a.appendChild(sc);

  a.appendChild(el('span', 'scdetail', svcSummary(s)));
  a.appendChild(el('span', 'scsince',
    s.since && s.state !== 'disabled' ? fmtDur(Math.max(0, now - s.since)) : '–'));
  a.appendChild(el('span', 'scchecked',
    s.checked_at ? fmtAge(s.age_seconds) : '–'));
  a.appendChild(el('span', 'sclat',
    s.latency_ms !== null && s.latency_ms !== undefined && s.checked_at ? s.latency_ms + ' ms' : '–'));
  return a;
}

function renderServices(data) {
  var rows = allServices(data.hosts);
  if (!rows.length) {
    return el('div', 'empty', 'No service checks configured — add a services ' +
      'block to server.json (see "Service checks" in the README).');
  }
  rows.sort(function (x, y) {
    return svcRank(x.svc) - svcRank(y.svc) ||
           String(x.svc.name).localeCompare(String(y.svc.name)) ||
           String(x.host.host).localeCompare(String(y.host.host));
  });
  var table = el('div', 'stable');
  var head = el('div', 'srow shead');
  SVC_COLS.forEach(function (c) { head.appendChild(el('span', c[1], c[0])); });
  table.appendChild(head);
  rows.forEach(function (r) { table.appendChild(serviceTableRow(r.svc, r.host, data.now)); });
  table.appendChild(el('div', 'sub snote',
    'Each row says what was asked, not that the service is doing its job — ' +
    'hover a row for exactly what its check proves. Click for the host.'));
  return table;
}

function tabHosts(hosts, tab) {
  if (tab === 'bare')
    return hosts.filter(function (h) { return h.is_vm === false && !h.is_container; });
  if (tab === 'vms')  return hosts.filter(function (h) { return h.is_vm === true; });
  if (tab === 'containers')
    return hosts.filter(function (h) { return h.is_container === true; });
  return hosts;
}

function renderTabs(data, active) {
  var nav = el('nav', 'tabs');
  TABS.forEach(function (t) {
    if (t.id === 'ups' && !(data.ups || []).length) return;
    var a = el('a', 'tab' + (t.id === active ? ' on' : ''));
    a.href = '#/' + t.id;
    a.title = t.title;
    a.appendChild(el('span', null, t.label));
    var n = t.id === 'services' ? allServices(data.hosts).length
          : t.id === 'ups' ? data.ups.length
          : tabHosts(data.hosts, t.id).length;
    a.appendChild(el('span', 'tabn', String(n)));
    nav.appendChild(a);
  });
  /* A host with no collector was never going to say: nothing to re-run. */
  var unknown = data.hosts.filter(function (h) {
    return h.is_vm === null && h.source !== 'services';
  }).length;
  if (unknown) {
    var note = el('span', 'tabnote', unknown + ' cannot report virtualisation');
    note.title = 'These appear only under All. Re-run install.sh to collect it.';
    nav.appendChild(note);
  }
  if (active === '') {
    var g = groupToggle();
    if (unknown) g.classList.add('after');
    nav.appendChild(g);
  }
  return nav;
}

function fail(msg, status) {
  root.replaceChildren(el('div', 'empty', msg));
  metaEl.textContent = status || 'disconnected';
}

function tick() {
  var r = currentRoute();
  var url = r.view === 'host'
    ? '/api/host/' + encodeURIComponent(r.host) + '?minutes=' + rangeById(r.range).minutes
    : r.view === 'ups'
    ? '/api/ups/' + encodeURIComponent(r.id) + '?minutes=' + rangeById(r.range).minutes
    : '/api/overview';
  /* Two failures that look nothing alike and used to report identically. A
     single .catch around both the fetch and the render meant a bug in this
     file announced itself as "cannot reach the netdash server" -- sending you
     to go and check a service that was answering perfectly well. The fetch
     result is settled first, and rendering happens in its own try. */
  fetch(url, { cache: 'no-store' })
    .then(function (res) {
      if (!res.ok) throw new Error('HTTP ' + res.status);
      return res.json();
    })
    .catch(function (e) {
      fail('Cannot reach the netdash server (' + e.message + ').');
      return null;
    })
    .then(function (data) {
      if (data === null) return;
      try {
        if (r.view === 'host') renderDetail(r.host, data, r.range);
        else if (r.view === 'ups') renderUpsDetail(r.id, data, r.range);
        else renderOverview(data, r.tab);
      } catch (e) {
        if (window.console) console.error('netdash render failed', e);
        fail('The server answered, but the dashboard could not draw this view: ' +
             e.message + '. Try a hard refresh; the data is fine.', 'display error');
      }
    });
}

function restart() {
  if (timer) clearInterval(timer);
  tick();
  timer = setInterval(tick, REFRESH_MS);
}

window.addEventListener('hashchange', function () { tipEl.style.display = 'none'; restart(); });

/* theme toggle -- dark by default for the wall panel */
var themeBtn = document.getElementById('theme');
function applyTheme(t) {
  if (t) document.documentElement.setAttribute('data-theme', t);
  else document.documentElement.removeAttribute('data-theme');
  var dark = t ? t === 'dark'
    : !window.matchMedia('(prefers-color-scheme: light)').matches;
  themeBtn.textContent = dark ? 'Light' : 'Dark';
}
try { applyTheme(localStorage.getItem('netdash-theme')); } catch (e) { applyTheme(null); }
themeBtn.addEventListener('click', function () {
  var cur = document.documentElement.getAttribute('data-theme');
  var next = cur === 'dark' ? 'light' : cur === 'light' ? 'dark'
    : (window.matchMedia('(prefers-color-scheme: light)').matches ? 'dark' : 'light');
  try { localStorage.setItem('netdash-theme', next); } catch (e) {}
  applyTheme(next);
});

restart();
