#!/bin/sh
# netdash patch check -- FreeBSD, MidnightBSD, DragonFly, OpenBSD and NetBSD.
#
# Runs DAILY and once at every boot, not at collector cadence. Writes a small
# JSON file that netdash-collector reads back and inlines. The boot run matters
# because nothing else updates that file: after a patch-and-reboot the
# dashboard would otherwise keep reporting what was pending beforehand.
# See PATCH-CHECKS.md.
#
#   netdash-patchcheck.sh            # check, write the state file
#   netdash-patchcheck.sh --print    # check, print, write nothing
#   netdash-patchcheck.sh --jails [NAME...]  # FreeBSD: just these jails (all if
#                                    # none named); see "Jails, from the host"
#
# The BSDs answer different questions, and most of them cannot answer at all
# for part of the system:
#   FreeBSD  packages (pkg audit, CVE-based) AND base (freebsd-update)
#   DragonFly packages only (the same pkg audit); base is rebuilt from source
#   MidnightBSD packages only (mport audit, asking an online CVE feed)
#   OpenBSD  base only (syspatch); packages carry no security classification
#   NetBSD   packages only (pkg_admin audit); base has no patch mechanism
set -eu

# Kept in sync with the repository VERSION file by tests/run.sh.
NETDASH_VERSION="0.5.1"

MODE="${1:-}"

# What this script is by content, not by label: every build of a release
# carries the same NETDASH_VERSION, and two hosts on "0.5.1" were found
# running different patch checks, one still with the old pkg version counter
# (issue #53). The server compares this against the builds it ships. A copy
# run where there is no file to hash -- inside a jail, from the host -- is
# handed the host's hash instead. Empty when no hashing tool answers.
self_sha256() {
  [ -r "$1" ] || return 0
  # Every tool prints the digest as its first field (sha256 -q alone); the
  # first that answers with one wins.
  for t in "sha256sum" "sha256 -q" "shasum -a 256" "digest -a sha256" "openssl dgst -sha256 -r"; do
    command -v "${t%% *}" >/dev/null 2>&1 || continue
    h=$($t "$1" 2>/dev/null | awk 'length($1) == 64 && $1 ~ /^[0-9a-f]+$/ { print $1; exit }')
    [ -n "$h" ] && { printf '%s\n' "$h"; return 0; }
  done
  return 0
}
CHECKER_SHA="${NETDASH_CHECKER_SHA:-}"
case "$CHECKER_SHA" in *[!0-9a-f]*) CHECKER_SHA="" ;; esac
[ -n "$CHECKER_SHA" ] || CHECKER_SHA=$(self_sha256 "$0" || true)

PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/pkg/sbin:/usr/pkg/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
export LC_ALL=C

CONF="${NETDASH_CONF:-}"
if [ -z "$CONF" ]; then
  for c in /usr/local/etc/netdash/collector.conf /etc/netdash/collector.conf \
           /usr/pkg/etc/netdash/collector.conf; do
    [ -f "$c" ] && { CONF="$c"; break; }
  done
  CONF="${CONF:-/usr/local/etc/netdash/collector.conf}"
fi
[ -f "$CONF" ] && . "$CONF"

# A directory of the collector's own; see the note in the Linux patch check.
STATE="${NETDASH_PATCH_STATE:-/var/db/netdash-collector/patches.json}"
REFRESH="${NETDASH_PATCH_REFRESH:-yes}"

OSNAME=$(uname -s)
NOW=$(date +%s)
# Inside a FreeBSD jail the running kernel is the host's: uname -r names the
# host's release, not the jail's. See the collector's note on jails.
JAILED=$(sysctl -n security.jail.jailed 2>/dev/null || true)
SEC=null
OTH=null
SRC=unknown
DET=""
CHECKED=""
# Whether the package security audit actually ran, kept apart from the count:
#   ok           it ran and SEC is its answer, zero included
#   failed       it did not run or its answer cannot be read; SEC is null
#   partial      it failed, but a base-system patch was found anyway; SEC
#                counts only that, and is a floor rather than the answer
# A count of zero must only ever mean "audited and found nothing" (issue #50).
AUDST=""
AUDWHY=""

run() { "$@" 2>/dev/null || true; }

# One more security item from a base-system check. On a host whose package
# audit failed this is still a finding, and the only one there is.
add_sec() {
  if [ "$SEC" = null ]; then SEC=1; AUDST=partial; else SEC=$((SEC + 1)); fi
}

# ---- Jails, from the host ----
# The collector lists this host's jails (see its "Jails, from the host"); this
# is their patch status, checked the same way it would be from inside: THIS
# script, run in each running jail with jexec, so the jail-aware base checks
# apply and pkg reads the jail's own packages.
#
# Each result is kept on the host, under a directory only root writes, keyed by
# jail name: never inside the jail's filesystem, where the jail's root could
# plant a symlink for the host's root to write through. The collector hands it
# back into the jail's report.
#
# As in the collector, the script is sh -c's argument and stdin is /dev/null,
# so pkg's bootstrap prompt in a jail without pkg reads end-of-file and
# declines; that jail's check then fails, and it reads unknown.
#
# Two ways in:
#   netdash-patchcheck                 host first, then every running jail
#   netdash-patchcheck --jails NAME..  only those jails, only where needed
# The second is what the collector asks for, in the background, when a running
# jail's result is missing or older than the jail. A single snapshot of jls at
# boot was all there used to be: on Cerium the @reboot run listed the jails at
# 21:36:54, they started at 21:36:57, and their pre-reboot results stood until
# the next daily run. The collector lists jails every minute anyway, so it is
# the one that notices; the work stays here.
#
# A jail is identified by its jid and its start -- when its oldest process
# started, the same moment the server dates a jail's boot by -- read before
# and after its check. A jail that stopped, restarted or gave its jid to
# another jail in between gets nothing published: that result describes a jail
# that is no longer there.
#
# A failed check leaves the previous result and its checked_at alone, to age
# into "unknown" exactly as the host's own check does, and writes a retry note
# beside it: two minutes, doubling to a ceiling of six hours, reset whenever
# the jail restarts. The note is written BEFORE the attempt, so a run that
# dies outright still holds the next one off. One check runs at a time, under
# lockf(1); each jail's is cut off after NETDASH_JAIL_TIMEOUT seconds.
JSTATE=${NETDASH_JAIL_STATE:-/var/db/netdash-collector/jails}
JTIMEOUT=${NETDASH_JAIL_TIMEOUT:-600}
JRETRY_MAX=${NETDASH_JAIL_RETRY_MAX:-21600}

jails_wanted() {
  [ "$OSNAME" = FreeBSD ] && [ "$JAILED" != 1 ] && [ "${NETDASH_JAILS:-yes}" != no ] \
    && command -v jls >/dev/null 2>&1 && command -v jexec >/dev/null 2>&1
}
# jid name -> "jid:start" while that jid is that jail, nothing otherwise. The
# start is empty for a jail with no processes yet. Read from the host's ps,
# never from anything inside the jail. -J alone selects only that jail's
# processes; with -a or -A, ps(1) adds them to every process on the host and in
# every other jail, so neither is given.
jail_gen() {
  jls -h jid name 2>/dev/null | sed 1d \
    | awk -v j="$1" -v n="$2" '$1 == j && $2 == n { f = 1 } END { exit !f }' || return 0
  printf '%s:%s\n' "$1" "$(ps -x -J "$1" -o etimes= 2>/dev/null | awk -v now="$(date +%s)" '
    $1+0 > m { m = $1+0 } END { if (m > 0) printf "%d", now - m }')"
}
# Two readings of one start differ by etimes' rounding, a second or two.
same_gen() {
  [ -n "$1" ] && [ "${1%%:*}" = "${2%%:*}" ] || return 1
  ga=${1#*:}; gb=${2#*:}
  [ -z "$ga$gb" ] && return 0
  [ -n "$ga" ] && [ -n "$gb" ] && [ $((ga - gb)) -le 2 ] && [ $((gb - ga)) -le 2 ]
}
checked_of() { sed -n 's/.*"checked_at":\([0-9][0-9]*\).*/\1/p' "$1" 2>/dev/null | head -1; }
# name gen -> the retry note's "next failures" for this start of the jail, or
# "0 0" when there is none for it.
retry_of() {
  rg=""; rn=""; rf=""
  [ -r "$JSTATE/$1.retry" ] && read -r rg rn rf < "$JSTATE/$1.retry" 2>/dev/null || true
  case "$rn$rf" in *[!0-9]*) rg="" ;; esac
  if [ -n "$rn" ] && [ -n "$rf" ] && same_gen "$rg" "$2"; then echo "$rn $rf"; else echo "0 0"; fi
}
# name gen -> succeeds when the jail's result is missing, or older than this
# start of the jail, and no retry for this start is still pending. The same
# test as the collector's.
jail_due() {
  jc=$(checked_of "$JSTATE/$1.json"); js=${2#*:}
  if [ -n "$jc" ]; then [ -n "$js" ] && [ $((jc + 2)) -lt "$js" ] || return 1; fi
  set -- $(retry_of "$1" "$2")
  [ "$(date +%s)" -ge "$1" ]
}
put() { # file content -> replaces file whole, or leaves it as it was
  pt=$(mktemp "$1.XXXXXX") || return 1
  if printf '%s\n' "$2" > "$pt" && chmod 644 "$pt" && mv -f "$pt" "$1"; then return 0; fi
  rm -f "$pt"; return 1
}
check_jail() { # jid name -> checks that running jail, publishing only a sound result
  G0=$(jail_gen "$1" "$2")
  [ -n "$G0" ] || { echo "netdash-patchcheck: jail $2 is not running; not checked" >&2; return 0; }
  set -- "$1" "$2" $(retry_of "$2" "$G0")
  n=$(($4 + 1)); delay=120; i=1
  while [ $i -lt $n ] && [ $delay -lt "$JRETRY_MAX" ]; do delay=$((delay * 2)); i=$((i + 1)); done
  [ $delay -le "$JRETRY_MAX" ] || delay=$JRETRY_MAX
  put "$JSTATE/$2.retry" "$G0 $(( $(date +%s) + delay )) $n" || return 0
  TO=""
  command -v timeout >/dev/null 2>&1 && TO="timeout -k 10 $JTIMEOUT"
  OUT=$(env -u ASSUME_ALWAYS_YES NETDASH_CONF=/dev/null NETDASH_JAILS=no \
        NETDASH_PATCH_REFRESH="$REFRESH" NETDASH_CHECKER_SHA="$CHECKER_SHA" \
        $TO jexec "$1" /bin/sh -c "$SELF" netdash-patchcheck --print </dev/null 2>/dev/null || true)
  if ! same_gen "$G0" "$(jail_gen "$1" "$2")"; then
    echo "netdash-patchcheck: jail $2 stopped or restarted during its check; keeping the previous result" >&2
    return 0
  fi
  NEWC=""
  case "$OUT" in '{'*'}') NEWC=$(printf '%s' "$OUT" | sed -n 's/.*"checked_at":\([0-9][0-9]*\).*/\1/p' | head -1) ;; esac
  if [ -z "$NEWC" ]; then
    echo "netdash-patchcheck: jail $2: no result; keeping the previous one" >&2
    return 0
  fi
  # A check that could not refresh dates itself by its package database, which
  # may be older than the result already kept. That is no newer reading.
  OLDC=$(checked_of "$JSTATE/$2.json")
  if [ -n "$OLDC" ] && [ "$NEWC" -lt "$OLDC" ]; then
    echo "netdash-patchcheck: jail $2: result no newer than the one kept; keeping that" >&2
    return 0
  fi
  put "$JSTATE/$2.json" "$OUT" || return 0
  # Current only once it postdates this start of the jail; until then the
  # retry note stands, and the collector asks again when it is due.
  js=${G0#*:}
  if [ -z "$js" ] || [ $((NEWC + 2)) -ge "$js" ]; then rm -f "$JSTATE/$2.retry"; fi
}

case "$MODE" in
--jails|--jails-locked)
  jails_wanted || exit 0
  mkdir -p "$JSTATE" && chmod 755 "$JSTATE" || exit 1
  # Named jails are the collector's request: none waits, a busy lock means a
  # check is already running, and that one is left to it. The full pass is the
  # daily and boot run's, and waits its turn for up to an hour.
  if [ "$MODE" = --jails ]; then
    shift
    if [ $# -gt 0 ]; then
      exec lockf -k -s -t 0 "$JSTATE/.lock" /bin/sh "$0" --jails-locked "$@"
    fi
    exec lockf -k -t 3600 "$JSTATE/.lock" /bin/sh "$0" --jails-locked
  fi
  shift
  SELF=$(cat "$0" 2>/dev/null || true)
  [ -n "$SELF" ] || exit 1
  if [ $# -gt 0 ]; then
    for JNAME in "$@"; do
      case "$JNAME" in ""|*[!A-Za-z0-9_.-]*) continue ;; esac
      JID=$(jls -h jid name 2>/dev/null | sed 1d | awk -v n="$JNAME" '$2 == n { print $1; exit }')
      [ -n "$JID" ] || continue
      jail_due "$JNAME" "$(jail_gen "$JID" "$JNAME")" && check_jail "$JID" "$JNAME"
    done
  else
    jls -h jid name 2>/dev/null | sed 1d | while read -r JID JNAME; do
      case "$JNAME" in ""|*[!A-Za-z0-9_.-]*) continue ;; esac
      check_jail "$JID" "$JNAME"
    done
  fi
  exit 0
  ;;
--print) ;;
*)
  # The host's own result is published first and never waits on a jail; the
  # jails follow as the script exits, however the host's check ended -- one
  # that bails out early, with no vulnerability database, still checks them.
  trap 'rc=$?; trap - EXIT; jails_wanted && /bin/sh "$0" --jails || true; exit $rc' EXIT
  ;;
esac

# BSD stat(1), not GNU: -f %m, not -c %Y.
mtime() { [ -e "$1" ] && stat -f %m "$1" 2>/dev/null || true; }

# ---- What the answer was computed from ----
# See the note in the Linux patch check: a fingerprint of the package database
# and of the indexes the answer was read from, "path=mtime.size", taken after
# any refresh and before the assessment, which the collector re-reads every
# minute to tell when the answer stopped describing the host (issue #55).
fingerprint() {
  for f in "$@"; do
    printf '%s=%s\n' "$f" "$(stat -f '%m.%z' "$f" 2>/dev/null || echo -)"
  done | awk 'NF { printf "%s%s", (n++ ? " " : ""), $0 }'
}
INST_PATHS=""; IDX_PATHS=""; B_INST=""; B_IDX=""
snap_basis() { B_INST=$(fingerprint $INST_PATHS); B_IDX=$(fingerprint $IDX_PATHS); }
prev_field() {
  sed -n "s/.*\"$1\":\([0-9][0-9]*\).*/\1/p" "$STATE" 2>/dev/null | head -1
}
# Per input, this run's refresh outcome and the last refresh known to have
# succeeded (issue #61): ok / failed / off (NETDASH_PATCH_REFRESH=no) / none.
# A success is carried forward from the previous state file until a newer
# one; a file's mtime is never recorded as one.
FEED_REFRESH=""; FEED_AT=""; INDEX_REFRESH=""; INDEX_AT=""
refresh_result() { # rc -> ok|failed|off
  if [ "$REFRESH" != yes ]; then echo off; elif [ "$1" -eq 0 ]; then echo ok; else echo failed; fi
}
carry() { # result field -> now when ok, else the previous success
  if [ "$1" = ok ]; then echo "$NOW"; else prev_field "$2"; fi
}
OTHER_BASIS=""
EXTRA_JSON=""

# Names of the security-relevant items -- every one of them, uncapped. An
# acknowledgement in netdash is made against a package by name, so a name that
# never arrives is a package nobody can review: the old six-name cap with its
# "(+N more)" tail did not just hide the rest, it made them acknowledgeable
# only as an anonymous group keyed on how many there were. The cap bought
# nothing worth that -- the server wrote this string into every sample and only
# ever read the newest, and it keeps the list per host now.
#
# Reads names on stdin, one per line, and strips anything that could break out
# of the JSON string: the payload is assembled by printf in shell, so a quote or
# a backslash in a package name would produce malformed JSON that the server
# then rejects, losing the whole sample -- metrics included -- over this field.
join_names() {
  tr -cd 'A-Za-z0-9._+:~,()\- \n' | awk '
    NF { out = out (out ? ", " : "") $0 }
    END { printf "%s", out }'
}
SECPKGS=""

# Counts the upgrades in `pkg_add -u -n` output on stdin. See the OpenBSD
# branch for why only "old->new: ok" lines count, and why a same-version
# quirks line does not.
pkg_add_upgrades() {
  awk '
    { sub(/[ \t\r]+$/, "") }
    !/^[^ ]+->[^ ]+: ok$/ { next }
    {
      line = $0; sub(/: ok$/, "", line)
      i = index(line, "->"); old = substr(line, 1, i - 1); new = substr(line, i + 2)
      if (old ~ /^quirks-/ && (old == new || old == "quirks-" new)) next
      n++
    }
    END { print n + 0 }'
}

# pkg's dry-run solver, beside the catalogue count. REPO_AUTOUPDATE=false so
# it reads the catalogues already on disk and fetches nothing; -n so it
# changes nothing. Its answer is read from the transaction it prints:
#   Installed packages to be UPGRADED:
#   	curl: 8.17.0 -> 8.19.0
#   New packages to be INSTALLED: / to be REINSTALLED: / to be REMOVED:
#   Number of packages to be upgraded: 23
# or "Your packages are up to date." A candidate the solver declined is named
#   libdatachannel-0.25.0 is held back to solve the problem
# Base packages are left out of the upgrade count on a pkgbase host, as they
# are out of `other` there. Anything it cannot read -- a failure, a lock, a
# summary that disagrees with the lines -- leaves the solver "failed", never
# zero, and the catalogue count stands as it was.
pkg_solver() {
  SRC_RC=0
  SOUT=$(pkg -o REPO_AUTOUPDATE=false upgrade -n </dev/null 2>&1) || SRC_RC=$?
  set -- $(printf '%s\n' "$SOUT" | awk '
    /^[A-Za-z].*to be [A-Z]+:$/ { sec = $NF; next }
    /^$/ { sec = ""; next }
    sec == "UPGRADED:"    && /^[ \t]/ { u++; n = $1; sub(/:$/, "", n); if (n !~ /^FreeBSD-/) uo++ }
    sec == "INSTALLED:"   && /^[ \t]/ { i++ }
    sec == "REINSTALLED:" && /^[ \t]/ { r++ }
    sec == "REMOVED:"     && /^[ \t]/ { d++ }
    /^Number of packages to be upgraded: / { su = $NF }
    /Your packages are up to date/ { clean = 1 }
    END { printf "%d %d %d %d %d %s %d\n", u, uo, i, r, d, (su == "" ? "x" : su), clean }')
  if [ "$SRC_RC" -gt 1 ]; then
    EXTRA_JSON="$EXTRA_JSON,\"solver_status\":\"failed\""
  elif [ "$7" -eq 1 ] && [ "$1" -eq 0 ]; then
    EXTRA_JSON="$EXTRA_JSON,\"solver_status\":\"ok\",\"solver_upgrades\":0,\"plan_installs\":0,\"plan_removals\":0,\"refreshes\":0"
  elif [ "$6" != x ] && [ "$6" -eq "$1" ]; then
    EXTRA_JSON="$EXTRA_JSON,\"solver_status\":\"ok\",\"solver_upgrades\":$2,\"plan_installs\":$3,\"plan_removals\":$5,\"refreshes\":$4"
  else
    EXTRA_JSON="$EXTRA_JSON,\"solver_status\":\"failed\""
    return 0
  fi
  case "$EXTRA_JSON" in *'"solver_status":"ok"'*)
    HELD=$(printf '%s\n' "$SOUT" | awk '/ is held back/ { print $1 }' | join_names)
    EXTRA_JSON="$EXTRA_JSON,\"held_back\":\"$HELD\"" ;;
  esac
}

# What a staged freebsd-update would change, by part of the system, and which
# change it is. fetch_create_manifest leaves two indexes in the stage, one line
# per path, eight fields:
#   /usr/src/sys/kern/kern_exec.c|f|0|0|0644|0|<sha256>|
#   path|type|uid|gid|mode|flags|value|hardlink-target
# Type is f, d, L (value the symlink target) or - (not present). INDEX-NEW is
# every path as the stage will leave it; INDEX-OLD is the same paths as they
# were found on this system when it was fetched (it is INDEX-PRESENT, renamed),
# and install deletes whatever INDEX-OLD lists and INDEX-NEW does not.
# fastfetch's 81 paths were all /usr/src; plexserver's 119 were /usr/src and
# two sshd_config copies (issue #63). Neither is a vulnerable package, and
# neither can be called applied or harmless from its index alone -- this says
# what the stage holds, not whether it matters.
#
# STG_ID names the stage by what installing it would do: the first 12 hex of a
# sha256 over both indexes, each sorted, every field kept -- so content, mode,
# owner, flags, link targets, additions and removals all move it -- and over
# install's own progress markers, since a stage with the kernel half done is
# less work than one without. The directory is NOT the stage's identity: it is
# `mktemp -d install.XXXXXX`, and every fetch removes the old one and makes
# another, so a daily check renamed unchanged work every day and an ack never
# outlived it (fastfetch: install.ItdY acked, then install.2Ov7). The
# <bdhash>-install link is a hash of the base directory, not of the stage.
#
# A stage that cannot be found or read is "unreadable"; one whose indexes are
# not what freebsd-update writes -- a short or garbled line, an unknown type, a
# file without a sha256, one path twice, nothing at all -- is "malformed". Both
# are still counted, and STG_ID is left empty so the stage goes unnamed: a name
# shared by every stage nobody could read would carry one ack over to others.
staged_scan() {
  STG_ID=""; STG_WHY=""
  WD=/var/db/freebsd-update
  n=0; d=""
  for l in "$WD"/*-install; do
    [ -L "$l" ] || continue
    n=$((n + 1)); d=$(readlink "$l" 2>/dev/null || true)
  done
  case "$d" in ""|/*) ;; *) d="$WD/$d" ;; esac
  if [ "$n" -ne 1 ]; then
    STG_WHY="$n stages linked"
  elif [ -z "$d" ] || [ ! -d "$d" ]; then
    STG_WHY="its directory is missing"
  else
    for f in INDEX-OLD INDEX-NEW; do
      { [ -f "$d/$f" ] && [ -r "$d/$f" ]; } || { STG_WHY="$f cannot be read"; break; }
    done
  fi
  if [ -n "$STG_WHY" ]; then
    EXTRA_JSON="$EXTRA_JSON,\"staged_status\":\"unreadable\""
    return 0
  fi
  STG_WHY=$(awk -F'|' '
    FNR == 1 { delete seen }
    { lines++; f = FILENAME; sub(/.*\//, "", f); w = "" }
    NF != 8 { w = "a line without 8 fields" }
    !w && $1 !~ /^\// { w = "a relative path" }
    !w && ($1 in seen) { w = "a path listed twice" }
    !w && $2 == "-" && $0 != $1 "|-||||||" { w = "a not-present line with metadata" }
    !w && $2 != "-" && !($2 ~ /^[fdL]$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-7]+$/ && $6 ~ /^[0-9]+$/) {
      w = "an unknown type or bad metadata" }
    !w && $2 == "f" && !(length($7) == 64 && $7 ~ /^[0-9a-f]+$/) { w = "a file without a sha256" }
    !w && $2 == "f" && $8 != "" && $8 !~ /^\// { w = "a relative hard link" }
    !w && $2 == "L" && $7 == "" { w = "a symlink without a target" }
    !w && $2 == "d" && ($7 != "" || $8 != "") { w = "a directory with a value" }
    w { print f " has " w " at line " FNR; exit }
    { seen[$1] = 1 }
    END { if (!w && !lines) print "both indexes are empty" }' "$d/INDEX-OLD" "$d/INDEX-NEW" 2>/dev/null) \
    || STG_WHY="${STG_WHY:-its indexes cannot be read}"
  if [ -z "$STG_WHY" ]; then
    sc=$(mktemp "${TMPDIR:-/tmp}/netdash-stage.XXXXXX") || sc=""
    if [ -n "$sc" ] && (
         for f in INDEX-OLD INDEX-NEW; do
           echo "$f"; sort "$d/$f" || exit 1
         done
         echo progress
         for m in kerneldone worlddone; do [ ! -e "$d/$m" ] || echo "$m"; done
       ) > "$sc"; then
      STG_ID=$(self_sha256 "$sc" | cut -c1-12)
    fi
    [ -z "$sc" ] || rm -f "$sc"
    [ -n "$STG_ID" ] || STG_WHY="its indexes could not be hashed"
  fi
  if [ -z "$STG_ID" ]; then
    EXTRA_JSON="$EXTRA_JSON,\"staged_status\":\"malformed\""
    return 0
  fi
  EXTRA_JSON="$EXTRA_JSON$(awk -F'|' '
    { n++; p = $1
      if (p ~ /^\/usr\/src(\/|$)/) s++
      else if (p ~ /^\/etc(\/|$)/ || p ~ /^\/var\/db\/etcupdate(\/|$)/) c++
      else r++ }
    END { printf ",\"staged_status\":\"ok\",\"staged_paths\":%d,\"staged_src\":%d,\"staged_config\":%d,\"staged_runtime\":%d", n, s, c, r }' "$d/INDEX-NEW")"
}

case "$OSNAME" in
FreeBSD|DragonFly)
  SRC=pkg-audit
  # pkg audit reads /var/db/pkg/vuln.xml and touches the network only with -F.
  # The base system already refreshes it daily through
  # /usr/local/etc/periodic/security/410.pkg-audit when
  # daily_status_security_pkgaudit_enable="YES"; -F here covers hosts where
  # that is switched off.
  #
  # Its exit status is NOT a refresh signal: pkg audit exits 1 both when the
  # fetch failed and when it succeeded and found vulnerable packages. Verified
  # on the test host, which exits 1 with nine vulnerable packages and prints
  # nothing at all to stderr. So the fetch is judged by stderr instead: silence
  # means it worked.
  #
  # This matters because pkg leaves vuln.xml's mtime untouched when the remote
  # copy is unchanged, so dating the reading to that file alone drifts behind
  # the actual check -- the test host read 250 minutes old immediately after
  # one -- and on a quiet VuXML week would cross patch_stale_hours and show
  # "unknown" on a host checking daily. Any output on stderr falls back to the
  # mtime, which is the previous behaviour and errs toward unknown.
  FETCHED=0; URC=1
  if [ "$REFRESH" = yes ]; then
    FERR=$(pkg audit -F -q 2>&1 >/dev/null || true)
    [ -z "$FERR" ] && FETCHED=1
    # The catalogues are a separate input from the vulnerability feed, and
    # their refresh can fail on its own: cerium's feed was two hours old while
    # its base catalogue was 207 (issue #61). Its outcome was swallowed.
    URC=0; pkg update -q >/dev/null 2>&1 || URC=$?
  fi
  FEED_REFRESH=$(refresh_result $((1 - FETCHED))); FEED_AT=$(carry "$FEED_REFRESH" feed_refreshed_at)
  INDEX_REFRESH=$(refresh_result "$URC"); INDEX_AT=$(carry "$INDEX_REFRESH" index_refreshed_at)
  # The catalogues in use, not every file under /var/db/pkg: an old
  # repo-Avalon.sqlite on dragonflybsd6dot4dot0 was 6,600 hours old and read
  # by nothing. A traditional host's staged base update is part of what is
  # installed, so its directory is too.
  INST_PATHS="/var/db/pkg/local.sqlite /var/db/freebsd-update"
  IDX_PATHS="/var/db/pkg/vuln.xml"
  for r in /var/db/pkg/repos/*/db; do [ -e "$r" ] && IDX_PATHS="$IDX_PATHS $r"; done
  snap_basis

  # pkg audit ends with an authoritative summary:
  #   14 problem(s) in 9 package(s) found.
  # Take the PACKAGE count, not the problem count. One chromium carrying 300
  # CVEs is a single upgrade, and counting advisories would let one busy package
  # swamp the badge -- the verified host showed 14 problems across 9 packages.
  #
  # Its exit status is read, not swallowed: 0 is a clean audit and 1 is
  # vulnerabilities found, and anything else -- or a 1 with neither the
  # summary nor a single "is vulnerable" header -- is an audit that did not
  # happen (no vuln.xml, a locked or corrupt database). Swallowing it counted
  # zero headers and published security 0 for a host nobody had audited.
  ARC=0
  AUDIT=$(pkg audit 2>/dev/null) || ARC=$?
  SEC=$(printf '%s\n' "$AUDIT" \
        | sed -n 's/^[0-9][0-9]* problem(s) in \([0-9][0-9]*\) package(s) found\..*/\1/p' | head -1)
  # Fallback for a release that words the summary differently: one
  # "<pkg> is vulnerable:" header is printed per affected package.
  NVULN=$(printf '%s\n' "$AUDIT" | grep -c 'is vulnerable' || true)
  if [ -z "$SEC" ] && [ "$ARC" -eq 1 ] && [ "$NVULN" -gt 0 ]; then SEC=$NVULN; fi
  if [ -z "$SEC" ] && [ "$ARC" -eq 0 ]; then SEC=$NVULN; fi
  if [ -n "$SEC" ]; then
    AUDST=ok
    SECPKGS=$(printf '%s\n' "$AUDIT" | awk '/is vulnerable/ {print $1}' | join_names)
  else
    SEC=null; AUDST=failed; AUDWHY="pkg audit failed (exit $ARC)"
  fi

  # Out-of-date packages, a different question from "vulnerable" -- a package
  # can be behind with no advisory against it.
  #
  # -U, because without it pkg version refreshes the catalogues first and
  # prints "Updating FreeBSD-ports repository catalogue..." and its kin to
  # stdout, which this counts line by line: two lines per repository and one
  # to close. Every FreeBSD and DragonFly host read that many packages behind
  # with nothing pending -- rubidium, with three repositories, sat at 7. `pkg update -q` above has
  # already refreshed them, and with NETDASH_PATCH_REFRESH=no nothing should.
  #
  # -o prints the origin instead of name-version, so a pkgbase package reads
  # base/FreeBSD-runtime and the pkgbase branch below can pick base out from
  # ports by origin, not by guessing at a FreeBSD- name prefix:
  #   base/FreeBSD-runtime   <   needs updating (remote has 15.1p7)
  #
  # fastfetch-core (15.1-RELEASE-p8, pkg 2.9.2) published other=5 with nothing
  # pending, its five refresh lines: counting every line pkg prints left that
  # one flag between the checker and a false count. So only comparison
  # records count -- an origin, then
  # pkg's operator -- and of those only "<", the installed package older than
  # the repository. -L= hides "=" alone; ">" is newer than the repository, "?"
  # (orphaned) is a package the repository does not carry, "!" a comparison
  # that failed, and none of them is an upgrade there is to install.
  #
  # Failure is not zero. pkg version exits 1, printing nothing, when it can
  # compare nothing at all -- rubidium with no repositories configured -- and
  # its exit status does not depend on anything being behind (pkg's
  # src/version.c), so a failure leaves other at null, unknown, as NetBSD's
  # does, rather than an all-clear.
  if PKGVER=$(pkg version -U -ovRL= 2>/dev/null); then
    OTH=$(printf '%s\n' "$PKGVER" \
          | awk '/^[^[:space:]<=>?!]+[[:space:]]*<([[:space:]]|$)/ { n++ } END { print n + 0 }')
  else
    PKGVER=""
  fi
  # That is the catalogue's answer: installed older than the repository. It
  # is not what an upgrade would do. pkg's solver can hold a candidate back
  # to keep dependencies whole -- freebsd14dot4package had 24 older packages
  # and its solver would upgrade 23, holding libdatachannel; on
  # freebsd15dot1package it was 1 and 0, sndio held (issue #59). So the
  # solver is asked too, as a dry run against the catalogues on disk, and its
  # answer reported beside the count rather than replacing it.
  OTHER_BASIS=catalog
  [ -n "$PKGVER" ] && pkg_solver

  if [ "$FETCHED" -eq 1 ]; then
    CHECKED=$NOW
  else
    CHECKED=$(mtime /var/db/pkg/vuln.xml)
    # A fetch that found the feed unchanged left its mtime alone; the last
    # one confirmed is the later and truer date.
    [ -n "$FEED_AT" ] && [ -n "$CHECKED" ] && [ "$FEED_AT" -gt "$CHECKED" ] && CHECKED=$FEED_AT
  fi

  # DragonFly ships no binary base updates: base fixes come from rebuilding
  # world, so there is nothing to ask. Saying so beats a silent zero.
  if [ "$OSNAME" = DragonFly ]; then
    DET="base system not checked (DragonFly ships no binary patch mechanism)"

  # Base system. On a pkgbase host the base IS packages -- FreeBSD-runtime and
  # friends -- and freebsd-update manages nothing here. Running its fetch would
  # download binary patches for a base it does not own, so pkgbase is detected
  # and that whole branch skipped. (Verified: the test host runs pkgbase.)
  #
  # pkg audit does NOT cover base here, though it looks as if it should. VuXML
  # files base advisories under the names FreeBSD and FreeBSD-kernel with
  # versions like 15.1_6; pkgbase installs FreeBSD-runtime-15.1p6 and its kin,
  # which match neither name nor version scheme. Verified on rubidium on
  # 2026-11-18: `pkg audit -q FreeBSD-15.1_5` is flagged, while
  # FreeBSD-runtime-15.1p4, FreeBSD-kernel-generic-15.1p4 and FreeBSD-15.1p4
  # -- all vulnerable to SA-26:73, fixed in p6 -- pass clean. The same morning
  # p7 shipped for a batch of advisories VuXML did not list yet, and the
  # dashboard said nothing.
  #
  # So pending base upgrades are the signal instead, as freebsd-update's staged
  # patch is on a traditional host. A base_release_N repository carries only
  # security advisories and errata for that release, so an upgrade there to a
  # release-patch version (15.1p7, or 15.1 itself) counts as ONE security item,
  # however many packages it touches: one patch level, one action. Snapshot
  # versions (16.snap20261031234729, from base_latest or base_weekly) carry no
  # such meaning and stay counted as other updates.
  elif pkg info -e FreeBSD-runtime >/dev/null 2>&1; then
    SRC="pkg-audit-pkgbase"
    BASEPEND=$(printf '%s\n' "$PKGVER" | awk '$1 ~ /^base\// && /needs updating/')
    NBASE=$(printf '%s' "$BASEPEND" | grep -c . || true)
    # The newest release-patch version on offer: 15.1p10 sorts after 15.1p9 by
    # its patch number, which a plain sort would get wrong.
    BASETO=$(printf '%s\n' "$BASEPEND" \
             | sed -n 's/.*(remote has \([0-9][0-9]*\.[0-9][0-9]*\(p[0-9][0-9]*\)\{0,1\}\))$/\1/p' \
             | awk '{ p = $0; sub(/.*p/, "", p); if ($0 !~ /p/) p = 0
                      if (best == "" || p + 0 > bp) { best = $0; bp = p + 0 } }
                    END { printf "%s", best }')
    # The comparison is the only base check here, so when it failed base was
    # not checked at all, and saying it was would be an all-clear.
    if [ "$OTH" = null ]; then
      DET="pkgbase host: base system not checked (pkg version failed)"
    elif [ "$NBASE" -gt 0 ] && [ -n "$BASETO" ]; then
      add_sec
      OTH=$((OTH - NBASE))
      # What it touches, by component: FreeBSD-openssl, -openssl-dev and
      # -openssl-lib32 are all openssl. The packages say nothing of which
      # advisories they fix, and VuXML lists those late or, for pkgbase, never
      # matches them at all (above), so the components are the most this host
      # can say about what is in the patch. The -o column runs into the "<" on
      # long origins (base/FreeBSD-local-unbound-dbg-lib32<), hence [ <].
      BASEPARTS=$(printf '%s\n' "$BASEPEND" \
                  | sed -E -e 's|^base/FreeBSD-||' -e 's/[ <].*//' \
                           -e 's/(-dbg|-dev|-lib32|-man)+$//' \
                  | sort -u | awk '{ printf "%s%s", (NR > 1 ? " " : ""), $0 }')
      # The target in the same form as the running version, 15.1-RELEASE-p7
      # rather than pkg's 15.1p7, so the two read as a pair.
      BASECUR=$(freebsd-version)
      case "$BASETO" in
        *p*) BASETOREL="${BASECUR%-p*}-p${BASETO##*p}" ;;
        *)   BASETOREL="${BASECUR%-p*}" ;;
      esac
      BASEREPO=$(pkg query %R FreeBSD-runtime 2>/dev/null || true)
      DET="base system security update pending: pkg upgrade -r ${BASEREPO:-FreeBSD-base}, then reboot"
      # Named in the package list, as the staged freebsd-update patch is, so an
      # ack is made against this patch level. The running version only moves
      # once it is installed and booted, and the target moves when a newer
      # patch ships, so neither an old ack nor a half-done upgrade carries over.
      # No ", " inside it: the server splits the list on exactly that.
      SECPKGS=$(printf '%s%sFreeBSD base system missing security updates: %s to %s in %s packages (%s)' \
                "$SECPKGS" "${SECPKGS:+, }" "$BASECUR" "$BASETOREL" "$NBASE" "$BASEPARTS")
    elif [ "$NBASE" -gt 0 ]; then
      DET="pkgbase host tracking snapshots: $NBASE base packages behind, counted as other updates, not security"
    else
      DET="pkgbase host: base system checked by pending pkg upgrades, not freebsd-update"
    fi
    # A freebsd-update stage left behind from before pkgbase -- rubidium had
    # one (issue #63). It is not counted: pkgbase owns this base, and whether
    # the stage still means anything has to be settled by hand. Said, so it is
    # not mistaken for something this check looked at and cleared.
    for l in /var/db/freebsd-update/*-install; do
      if [ -L "$l" ]; then
        DET="$DET; a freebsd-update stage is present but not counted (pkgbase manages this base; reconcile it by hand)"
        break
      fi
    done

  # Otherwise base is separate. updatesready needs no network and exits 2 when
  # nothing is staged, 0 when fetched updates are ready.
  elif command -v freebsd-update >/dev/null 2>&1; then
    if [ "$REFRESH" = yes ]; then
      # What `freebsd-update cron` does, minus its random 1-3600s sleep, which
      # exists to spread a fleet across the hour and is wrong for a job that is
      # already on its own timer.
      #
      # In a jail, freebsd-update would take the release from uname -r -- the
      # host's kernel -- and fetch patches for a base the jail is not running.
      # --currently-running names the jail's own userland instead.
      if [ "$JAILED" = 1 ]; then
        run freebsd-update --not-running-from-cron \
          --currently-running "$(freebsd-version -u)" fetch >/dev/null
      else
        run freebsd-update --not-running-from-cron fetch >/dev/null
      fi
    fi
    # Set as soon as the branch is entered, not only when something turns up
    # pending -- a clean `updatesready` (exit 2, nothing staged) is base
    # genuinely having been checked, and left at the bare "pkg-audit" default
    # it would have been indistinguishable from freebsd-update never running
    # at all. The pkgbase branch above already sets its source unconditionally
    # for the same reason.
    SRC="pkg-audit+freebsd-update"
    if freebsd-update updatesready >/dev/null 2>&1; then
      # Counted as one pending security item. The count is packages plus this,
      # so the detail line says where the extra one came from.
      add_sec
      DET="includes 1 staged base system update (freebsd-update)"
      staged_scan
      [ -n "$STG_ID" ] || DET="$DET whose manifest could not be verified ($STG_WHY), so it is counted but not named and cannot be acknowledged"
      # Named in the package list too, not just counted: netdash
      # acknowledges a pending security state per entry, by this exact string,
      # and "1 security issue" alone cannot tell two different staged patches
      # apart if pkg audit's own package list is unchanged (commonly empty)
      # across both. The running version is part of it -- it only advances
      # once this staged patch is installed and the host reboots onto it --
      # and so is STG_ID, the digest of what the stage would install (see
      # staged_scan): the same work refetched keeps its name and its ack, and
      # different work arrives unacknowledged (issue #63).
      #
      # Names from before the digest carry the stage's directory instead
      # ("stage install.2Ov7") and match none of these, so each such stage is
      # acknowledged once more: nothing on the host says what an old directory
      # held, so there is no evidence the ack was for this content. A stage
      # without an STG_ID is not named at all; the server reads the count it
      # still adds as security it cannot name, which no ack silences.
      if [ -n "$STG_ID" ]; then
        SECPKGS=$(printf '%s%sfreebsd-update: staged patch beyond %s (stage %s)' \
                  "$SECPKGS" "${SECPKGS:+, }" "$(freebsd-version)" "$STG_ID")
      fi
    fi
  fi
  ;;

OpenBSD)
  SRC=syspatch
  # Both checks below ask the mirror every time, so no index on disk
  # describes the answer -- only what is installed.
  INST_PATHS="/var/db/pkg /var/syspatch"
  snap_basis
  # syspatch ships only security and reliability errata, so every patch it
  # lists counts as security. It REQUIRES root -- the source permits only -l
  # and usage unprivileged -- and fetches the patch index from the mirror on
  # every run. There is no local cache to read and /etc/daily does not run it,
  # so this daily job is the only thing that ever will, and the check time is
  # therefore genuinely now.
  if [ "$(id -u)" != 0 ]; then
    echo "netdash-patchcheck: syspatch -c needs root" >&2
    exit 1
  fi
  if ! OUT=$(syspatch -c 2>/dev/null); then
    echo "netdash-patchcheck: syspatch -c failed; keeping the previous result" >&2
    exit 1
  fi
  SEC=$(printf '%s' "$OUT" | grep -c . || true)
  SECPKGS=$(printf '%s\n' "$OUT" | join_names)
  AUDST=ok
  CHECKED=$NOW

  # No PKG_PATH needed: pkg_add(1) says that with neither TRUSTED_PKG_PATH nor
  # PKG_PATH defined it falls back to "installpath", i.e. /etc/installurl --
  # the same source syspatch already uses here. Gating on PKG_PATH skipped this
  # entirely on every normally configured host.
  #
  # Only upgrade lines are counted, one per line:
  #   curl-8.10.1->8.11.0: ok
  # Everything else pkg_add says is not an update. It prints the quirks
  # signature whenever it reads the index, and quirks is always run through
  # the updater first, so a host with nothing pending says:
  #   quirks-7.227 signed on 2026-10-28T17:12:24Z
  #   quirks-7.227->7.227: ok
  # Counting every line but the signature reported a phantom pending package
  # there (verified on openbsd8dot0), so a same-version quirks line is dropped
  # too. A quirks version change is a real upgrade and still counts.
  #
  # Both streams are read and the exit status kept: with stderr discarded and
  # the status swallowed, an unreachable mirror printed nothing and read as a
  # clean zero. A failed check reports other as null -- not counted -- instead.
  if PKGOUT=$(pkg_add -u -n 2>&1); then
    OTH=$(printf '%s\n' "$PKGOUT" | pkg_add_upgrades)
  else
    OTH=null
    DET="package check failed (pkg_add -u -n); packages not counted"
  fi

  # /etc/installurl points at the release package set. OpenBSD's security-fixed
  # packages are built separately, so set PKG_PATH to a packages-stable path in
  # collector.conf if you want those counted here.
  [ -n "${PKG_PATH:-}" ] || [ "$OTH" = null ] || DET="release packages only (PKG_PATH unset)"
  ;;

NetBSD)
  SRC=pkg_admin-audit
  # No vulnerability database ships with the system, and on a stock NetBSD 11.0
  # install nothing ever fetches one: /etc/daily.conf does not set
  # fetch_pkg_vulnerabilities=YES by default (verified on the test host, where
  # the file was simply absent). So this daily job is normally the only thing
  # that will ever populate it, which is why the fetch runs before the audit
  # rather than trusting the system to have done it.
  FRC=0
  if [ "$REFRESH" = yes ]; then pkg_admin fetch-pkg-vulnerabilities >/dev/null 2>&1 || FRC=$?; fi
  FEED_REFRESH=$(refresh_result "$FRC"); FEED_AT=$(carry "$FEED_REFRESH" feed_refreshed_at)
  # pkgin's catalogue is not refreshed here; what it holds is what it holds.
  INDEX_REFRESH=none; INDEX_AT=""
  INST_PATHS="/usr/pkg/pkgdb /var/db/pkg"
  IDX_PATHS="/var/db/pkgin/pkgin.db /usr/pkg/pkgdb/pkg-vulnerabilities /var/db/pkg/pkg-vulnerabilities"
  snap_basis

  # The file's mtime is the freshness signal, as with vuln.xml on FreeBSD, so a
  # failed fetch ages out instead of reporting a stale count as current.
  for f in /usr/pkg/pkgdb/pkg-vulnerabilities /var/db/pkg/pkg-vulnerabilities; do
    CHECKED=$(mtime "$f"); [ -n "$CHECKED" ] && break
  done
  [ -n "$FEED_AT" ] && [ -n "$CHECKED" ] && [ "$FEED_AT" -gt "$CHECKED" ] && CHECKED=$FEED_AT
  # Checked before the audit, not after: `pkg_admin audit` against a missing
  # database prints "Cannot open ..." and exits, which counts as zero
  # vulnerabilities and is indistinguishable from a clean host. Bail with
  # something the admin can act on instead.
  if [ -z "$CHECKED" ]; then
    echo "netdash-patchcheck: no pkg-vulnerabilities database on this host, so" >&2
    echo "  packages cannot be audited. Fix either way:" >&2
    echo "    - run this as root with NETDASH_PATCH_REFRESH=yes (the default)" >&2
    echo "    - or set fetch_pkg_vulnerabilities=YES in /etc/daily.conf" >&2
    exit 1
  fi

  # Audits installed packages against that local file; no network. One line per
  # finding:
  #   Package perl-5.42.3 has a symlink-attack vulnerability, see https://...
  # Deduplicated by package name so this counts the same thing FreeBSD's
  # "N package(s) found" does -- packages needing an upgrade, not advisories.
  # A package carrying three CVEs is still one action, and on FreeBSD one
  # chromium alone accounts for hundreds.
  #
  # Match on 'vulnerability' exactly. A lenient 'vulnerabilit' also matches
  # pkg-vulnerabilities in the "Cannot open" error, turning a host with no
  # database into a host with one finding.
  #
  # A run that exits non-zero having named nothing is a failed audit, not a
  # clean one: pkg_admin exits non-zero for findings, so a findings line is
  # what makes a non-zero exit an answer.
  PARC=0
  PAOUT=$(pkg_admin audit 2>/dev/null) || PARC=$?
  AUDITED=$(printf '%s\n' "$PAOUT" | awk '/vulnerability/ {print $2}' | sort -u)
  if [ "$PARC" -eq 0 ] || [ -n "$AUDITED" ]; then
    AUDST=ok
    SEC=$(printf '%s' "$AUDITED" | grep -c . || true)
    SECPKGS=$(printf '%s\n' "$AUDITED" | join_names)
  else
    AUDST=failed; AUDWHY="pkg_admin audit failed (exit $PARC)"
  fi

  # NetBSD has no syspatch or freebsd-update equivalent: base security fixes
  # mean rebuilding from source or installing new sets. Saying so beats a
  # silent zero that reads as "base is clean".
  DET="base system not checked (NetBSD ships no binary patch mechanism)"

  # pkgin is optional and its wording varies between versions, so anything
  # unrecognised leaves the count null rather than guessing at zero.
  #
  # "nothing to do." is verified on the test host and is the steady state most
  # of the time, so it is worth reading as a real 0 rather than an unknown --
  # otherwise a NetBSD box with nothing pending looks the same as one nobody
  # could ask. The populated wording is still unconfirmed; that branch stays
  # best-effort.
  #
  # Its plan holds more than upgrades. netbsd10dot0 and netbsd11dot0 both said
  #   2 packages to refresh:
  #   p5-Email-Valid-1.204nb3
  #   p5-MailTools-2.22nb2
  #
  #   1 package to upgrade:
  #   p5-Net-DNS-1.58
  #
  #   0 to remove, 2 to refresh, 1 to upgrade, 0 to install
  # A refresh is the same version rebuilt, not a newer one and not a
  # vulnerability (issue #60): `other` stays the upgrade count it always was,
  # and the refreshes are reported beside it. The summary line is the answer;
  # sections that disagree with it, or no summary at all, leave the plan
  # unread rather than guessed.
  if command -v pkgin >/dev/null 2>&1; then
    PRC=0
    PKGIN=$(pkgin -n upgrade 2>/dev/null) || PRC=$?
    case "$PKGIN" in
      *"nothing to do"*)
        OTH=0; OTHER_BASIS=solver
        EXTRA_JSON="$EXTRA_JSON,\"refreshes\":0,\"refresh_names\":\"\",\"upgrade_names\":\"\",\"plan_installs\":0,\"plan_removals\":0"
        ;;
      *)
        PLAN=$(printf '%s\n' "$PKGIN" | awk '
          /^[0-9]+ packages? to [a-z]+:$/ { sec = $(NF); sub(/:$/, "", sec); next }
          /^[0-9]+ to remove, [0-9]+ to refresh, [0-9]+ to upgrade, [0-9]+ to install$/ {
            sm = $1 " " $4 " " $7 " " $10; sec = ""; next }
          /^$/ { sec = ""; next }
          sec != "" { for (i = 1; i <= NF; i++) { c[sec]++; names[sec] = names[sec] (names[sec] ? "\n" : "") $i } }
          END {
            if (sm == "") { print "x"; exit }
            split(sm, a, " ")
            if (c["remove"] + 0 != a[1] + 0 && c["remove"] + 0 != 0) { print "x"; exit }
            if (c["refresh"] + 0 != a[2] + 0 || c["upgrade"] + 0 != a[3] + 0) { print "x"; exit }
            print a[1], a[2], a[3], a[4]
            print "@@U"; if (names["upgrade"] != "") print names["upgrade"]
            print "@@R"; if (names["refresh"] != "") print names["refresh"]
          }')
        set -- $(printf '%s\n' "$PLAN" | head -1)
        if [ "${1:-x}" != x ] && [ "$PRC" -eq 0 ]; then
          OTH=$3; OTHER_BASIS=solver
          UN=$(printf '%s\n' "$PLAN" | sed -n '/^@@U$/,/^@@R$/p' | sed '1d;$d' | join_names)
          RN=$(printf '%s\n' "$PLAN" | sed -n '/^@@R$/,$p' | sed '1d' | join_names)
          EXTRA_JSON="$EXTRA_JSON,\"refreshes\":$2,\"refresh_names\":\"$RN\",\"upgrade_names\":\"$UN\",\"plan_installs\":$4,\"plan_removals\":$1"
        else
          # An older pkgin with no summary line still says how many upgrades.
          N=$(printf '%s\n' "$PKGIN" | sed -n 's/^\([0-9][0-9]*\) packages* to upgrade.*/\1/p' | head -1)
          [ -n "$N" ] && [ "$PRC" -eq 0 ] && OTH=$N
        fi
        ;;
    esac
  fi
  ;;
MidnightBSD)
  SRC=mport-audit
  # mport, not pkg. `mport index` fetches the package index and exits non-zero
  # when it cannot; that is the refresh, and the index file dates it otherwise.
  FETCHED=0
  if [ "$REFRESH" = yes ] && mport index >/dev/null 2>&1; then FETCHED=1; fi
  INDEX_REFRESH=$(refresh_result $((1 - FETCHED))); INDEX_AT=$(carry "$INDEX_REFRESH" index_refreshed_at)
  INST_PATHS="/var/db/mport/master.db"
  IDX_PATHS="/var/db/mport/index.db"
  snap_basis
  if [ "$FETCHED" -eq 1 ]; then
    CHECKED=$NOW
  else
    CHECKED=$(mtime /var/db/mport/index.db)
  fi

  # One row per package behind the index (verified on MidnightBSD 4.0):
  #   curl                              8.17.0  <  8.19.0_3
  OTH=$(run mport list updates | awk 'NF >= 4 && $3 == "<" { n++ } END { print n + 0 }')

  # mport audit has no local database: it asks sec.midnightbsd.org about each
  # package's CPE, and when that request fails it skips the package without a
  # word and still exits 0 (libmport/audit.c, mport/mport.c). Empty output is
  # therefore a clean host and an unreachable feed alike -- and the feed was
  # answering 502 to everything on 2026-10-31, the day the test host's audit
  # came back empty. So the feed is asked directly first, with the same query
  # mport makes, and only an answer that looks like JSON lets the audit count.
  # Otherwise security stays null, never 0. A lookup that fails partway
  # through an audit still goes unseen; this catches the feed being down.
  FEED="https://sec.midnightbsd.org/api/cpe/partial-match?includeVersion=true&cpe=cpe%3A2.3%3Aa%3Ahaxx%3Acurl&startDate=2006-02-28"
  if command -v curl >/dev/null 2>&1; then
    PROBE=$(curl -fsS --max-time 30 "$FEED" 2>/dev/null | head -c 1 || true)
  else
    PROBE=$(fetch -q -T 30 -o - "$FEED" 2>/dev/null | head -c 1 || true)
  fi
  case "$PROBE" in
    '['|'{')
      # A package with findings opens with "<name>-<version> is vulnerable:",
      # pkg's wording. Counted once per package, as on FreeBSD.
      AUDITED=$(run mport audit | awk '/ is vulnerable:$/ { print $1 }' | sort -u)
      SEC=$(printf '%s' "$AUDITED" | grep -c . || true)
      SECPKGS=$(printf '%s\n' "$AUDITED" | join_names)
      AUDST=ok
      DET="base system not checked"
      ;;
    *)
      AUDST=failed
      AUDWHY="the MidnightBSD security feed (sec.midnightbsd.org) did not answer"
      DET="base system not checked"
      ;;
  esac
  ;;
esac

if [ "$SRC" = unknown ]; then
  echo "netdash-patchcheck: unsupported BSD: $OSNAME" >&2
  exit 1
fi

# ---- Reboot required ----
# null means "no mechanism to ask", never "no reboot needed".
# FreeBSD: freebsd-version -k reports the INSTALLED kernel, uname -r the
# RUNNING one, so a difference means a kernel was updated and not yet booted --
# which is the whole point on a pkgbase host, where the kernel arrives as an
# ordinary package upgrade with nothing to announce it.
# OpenBSD and NetBSD have no equivalent, so they stay null.
#
# A jail has no kernel of its own to reboot onto: any kernel under its /boot is
# never run, and restarting the jail changes nothing, so it stays null rather
# than raising a flag that no action inside the jail could clear.
REBOOT=null
if [ "$OSNAME" = FreeBSD ] && [ "$JAILED" != 1 ] && command -v freebsd-version >/dev/null 2>&1; then
  KINST=$(freebsd-version -k 2>/dev/null || true)
  KRUN=$(uname -r)
  if [ -n "$KINST" ]; then
    if [ "$KINST" = "$KRUN" ]; then REBOOT=false; else REBOOT=true; fi
  fi
fi

# Never write a reading that cannot be honestly dated: leaving the previous
# state file in place lets it age into "unknown" on the dashboard, which is the
# truthful outcome. Writing `now` over it would claim a stale count is current.
if [ -z "$CHECKED" ]; then
  echo "netdash-patchcheck: no vulnerability database found; keeping the previous result" >&2
  exit 1
fi

# Said first in the detail, so it is the first thing read about this host.
case "$AUDST" in
  failed|partial) DET="packages not audited: $AUDWHY${DET:+; $DET}" ;;
esac

# Moved while this ran: published with the fingerprints from before, so the
# collector finds it invalidated at once. See the note in the Linux check.
if [ -n "$INST_PATHS$IDX_PATHS" ] &&
   { [ "$(fingerprint $INST_PATHS)" != "$B_INST" ] || [ "$(fingerprint $IDX_PATHS)" != "$B_IDX" ]; }; then
  echo "netdash-patchcheck: packages or indexes changed during the check; published as already invalidated" >&2
  DET="${DET:+$DET; }packages changed during the check"
fi
[ -n "$FEED_REFRESH" ] && EXTRA_JSON="$EXTRA_JSON,\"feed_refresh\":\"$FEED_REFRESH\",\"feed_refreshed_at\":${FEED_AT:-null}"
[ -n "$INDEX_REFRESH" ] && EXTRA_JSON="$EXTRA_JSON,\"index_refresh\":\"$INDEX_REFRESH\",\"index_refreshed_at\":${INDEX_AT:-null}"
[ -n "$OTHER_BASIS" ] && [ "$OTH" != null ] && EXTRA_JSON="$EXTRA_JSON,\"other_basis\":\"$OTHER_BASIS\""

JSON=$(printf '{"security":%s,"other":%s,"reboot_required":%s,"checked_at":%d,"source":"%s","detail":"%s","packages":"%s","audit":"%s","checker":"%s","checker_sha256":"%s","assessed_at":%d,"basis_installed":"%s","basis_index":"%s"%s}' \
  "$SEC" "$OTH" "$REBOOT" "$CHECKED" "$SRC" "$DET" "$SECPKGS" "${AUDST:-failed}" "$NETDASH_VERSION" "$CHECKER_SHA" \
  "$NOW" "$B_INST" "$B_IDX" "$EXTRA_JSON")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

# This run's own temporary name: the collector can start a check while the
# daily one is still running.
mkdir -p "$(dirname "$STATE")"
printf '%s\n' "$JSON" > "$STATE.tmp.$$"
mv "$STATE.tmp.$$" "$STATE"
chmod 644 "$STATE"
