#!/bin/sh
# netdash patch check -- Linux (apt, dnf, pacman, zypper, apk, slackpkg).
#
# Runs DAILY and once at every boot, not at collector cadence: every backend
# below either hits the network or parses the whole package database, which is
# untenable every 30s. It writes a small JSON file that netdash-collector reads
# back and inlines.
#
# The boot run is not an optimisation. Nothing but this script updates that
# file, so after a patch-and-reboot the dashboard keeps reporting what was
# pending beforehand -- including reboot_required, which is read from
# /var/run/reboot-required and is exactly what the reboot cleared.
#
#   netdash-patchcheck.sh            # check, write the state file
#   netdash-patchcheck.sh --print    # check, print, write nothing
#
# See PATCH-CHECKS.md for what each package manager can and cannot answer.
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

PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
export DEBIAN_FRONTEND=noninteractive LC_ALL=C

CONF="${NETDASH_CONF:-/etc/netdash/collector.conf}"
[ -f "$CONF" ] && . "$CONF"

# Deliberately NOT /var/lib/netdash: on a host that also runs the netdash
# server that directory belongs to the server, is mode 750 netdash:netdash, and
# deploy.sh does `chown -R netdash:netdash` over it -- so collector state landed
# in another component's data directory and changed owner on the next deploy.
STATE="${NETDASH_PATCH_STATE:-/var/lib/netdash-collector/patches.json}"
# Refreshing package metadata is what makes this indicator mean anything on a
# host with no unattended-upgrades: without it the counts come from whenever
# the admin last ran an update by hand, and "0 pending" from March reads
# identically to a patched host. Set NETDASH_PATCH_REFRESH="no" to forbid it.
REFRESH="${NETDASH_PATCH_REFRESH:-yes}"

NOW=$(date +%s)
SEC=null        # security-classified count; null means "cannot classify"
OTH=null        # everything else pending
SRC=unknown
DET=""
# Whether a security classification actually ran, apart from its count:
# ok (SEC is its answer, zero included), failed (it did not run; SEC is null),
# or unsupported (this platform publishes none). See the BSD check's note.
AUDST=""
META=""         # when the package metadata was last known current, if knowable
REFRESHED=0     # 1 once this run has brought the metadata up to date
REFRESH_FAILED=0
OTHER_BASIS=""

# Backends legitimately fail (no network, a repo down, a lock held by the
# admin's own upgrade). Under `set -e` a bare failing command aborts the whole
# script, so every one of them is guarded.
run() { "$@" 2>/dev/null || true; }

mtime() { [ -e "$1" ] && stat -c %Y "$1" 2>/dev/null || true; }

# ---- What the answer was computed from ----
# An answer describes the packages installed and the indexes read when it was
# computed, and nothing else rewrites it until the next daily run. hermes went
# on reporting libcups2t64 and patch as pending security updates for hours
# after both were installed (issue #55), and an Ubuntu index refresh can bring
# new updates the same way (issue #56). So the check records a fingerprint of
# each -- "path=mtime.size", "-" for an absent path -- and the collector, which
# runs every minute, re-reads them and says when either has moved. That costs
# a stat per path, not a reassessment.
#
# Taken AFTER the refresh and BEFORE the assessment, and compared again after
# it: a transaction that lands while the check runs would otherwise publish a
# snapshot that is half one state and half the other, dated as current.
fingerprint() {
  for f in "$@"; do
    printf '%s=%s\n' "$f" "$(stat -c '%Y.%s' "$f" 2>/dev/null || echo -)"
  done | awk 'NF { printf "%s%s", (n++ ? " " : ""), $0 }'
}

# dnf's indexes are fingerprinted by content instead. Every dnf query --
# check-update, needs-restarting -- rewrites /var/cache/dnf/expired_repos.json,
# which moves the cache directory, so a stamp of that directory moved during
# every check and both AlmaLinux hosts published every answer already
# invalidated. What dnf reads is each repository's repomd.xml, which names
# every other metadata file by checksum and so changes whenever any of them
# does, and the configuration choosing and filtering repositories. Their
# content, not their mtime, which a refresh can move without changing them. The
# solv caches, locks, expired_repos.json and dnf5's attrs/ are derived or
# bookkeeping and are left out; so are downloaded packages.
#
# The cost is one sha256sum over those files -- a few KB per repository, a
# few dozen files on a typical host -- plus one over the sorted result. The
# collector repeats it every minute, so it is deliberately not recursive.
#
# zypper's the same way, for the same reason: a plain `zypper --no-refresh
# list-updates` on the opensuse (Tumbleweed) host moved /var/cache/zypp/raw --
# an entry made and removed in it, the size the same, no file changed -- and
# every answer was published already invalidated. libzypp reads each
# repository's raw metadata, which for rpm-md is repodata/repomd.xml naming
# the rest by checksum and for susetags the content file, and builds the solv
# cache from it; the answer then depends on the repositories and services
# configured, zypp.conf (in /usr/etc on Tumbleweed unless /etc overrides it),
# package locks, vendor equivalence, multiversion, systemCheck and the vars
# that fill repository URLs, and -- for patches -- the installed products.
# The solv caches and every cookie are derived or bookkeeping and left out;
# so are downloaded packages, logs and locks outside the cache. A relocated
# metadatadir in zypp.conf is not followed: that host's basis is the
# configuration alone, and still moves when zypp.conf does.
#
# Prints "dnf4-index=<sha256>" (or dnf5-, zypp-). Fails, printing nothing,
# when any input cannot be read: an unreadable basis is never a matching one.
# netdash-collector.sh carries this function verbatim; change both together.
index_digest() { # dnf4|dnf5|zypp
  dg_v=$1
  if [ "$dg_v" = zypp ]; then
    set -- /var/cache/zypp/raw/*/repodata/repomd.xml /var/cache/zypp/raw/*/content \
      /etc/zypp/repos.d/*.repo /etc/zypp/services.d/*.service \
      /etc/zypp/zypp.conf /usr/etc/zypp/zypp.conf /etc/zypp/zypper.conf /usr/etc/zypp/zypper.conf \
      /etc/zypp/locks /etc/zypp/vars.d/* /usr/etc/zypp/vars.d/* \
      /etc/zypp/vendors.d/* /usr/etc/zypp/vendors.d/* /etc/zypp/multiversion.d/* \
      /etc/zypp/systemCheck /etc/zypp/systemCheck.d/* \
      /etc/products.d/*.prod /etc/products.d/baseproduct
  elif [ "$dg_v" = dnf5 ]; then
    set -- /var/cache/libdnf5/*/repodata/repomd.xml \
      /etc/dnf/dnf.conf /etc/dnf/libdnf5.conf.d/*.conf /usr/share/dnf5/libdnf.conf.d/*.conf \
      /etc/yum.repos.d/*.repo /etc/distro.repos.d/*.repo /usr/share/dnf5/repos.d/*.repo \
      /etc/dnf/repos.override.d/*.repo /etc/dnf/vars/* /usr/share/dnf5/vars.d/* \
      /etc/dnf/modules.d/*.module /etc/dnf/versionlock.toml
  else
    set -- /var/cache/dnf/*/repodata/repomd.xml \
      /etc/dnf/dnf.conf /etc/yum.repos.d/*.repo /etc/yum/repos.d/*.repo /etc/distro.repos.d/*.repo \
      /etc/dnf/vars/* /etc/yum/vars/* /etc/dnf/modules.d/*.module /etc/dnf/modules.defaults.d/*.yaml \
      /etc/dnf/plugins/*.conf /etc/dnf/plugins/versionlock.list
  fi
  # Unmatched globs stay literal and are dropped; so are directories. A glob
  # left unmatched because its directory cannot be listed is no basis: an
  # unreadable repos.d would otherwise hash as "no repositories".
  dg_n=$#
  for dg_f do
    if [ -f "$dg_f" ]; then set -- "$@" "$dg_f"; continue; fi
    case "$dg_f" in *'*'*)
      dg_d=${dg_f%%\**}; dg_d=${dg_d%/*}
      [ ! -d "$dg_d" ] || { [ -r "$dg_d" ] && [ -x "$dg_d" ]; } || return 1 ;;
    esac
  done
  shift "$dg_n"
  dg_s=""
  [ "$#" -eq 0 ] || dg_s=$(sha256sum "$@" 2>/dev/null) || return 1
  dg_s=$(printf '%s\n' "$dg_s" | LC_ALL=C sort | sha256sum 2>/dev/null) || return 1
  dg_s=${dg_s%% *}
  case "$dg_s" in *[!0-9a-f]*) return 1 ;; esac
  [ "${#dg_s}" -eq 64 ] || return 1
  printf '%s-index=%s\n' "$dg_v" "$dg_s"
}
INST_PATHS=""; IDX_PATHS=""; IDX_DIGEST=""; B_INST=""; B_IDX=""
index_basis() {
  ib=$(fingerprint $IDX_PATHS) || return 1
  [ -z "$IDX_DIGEST" ] || ib="${ib:+$ib }$(index_digest "$IDX_DIGEST")" || return 1
  printf '%s' "$ib"
}
snap_basis() { B_INST=$(fingerprint $INST_PATHS); B_IDX=$(index_basis); }
# A numeric field from the state file this run will replace: what an earlier
# run confirmed stays confirmed, and is carried forward rather than forgotten.
prev_field() {
  sed -n "s/.*\"$1\":\([0-9][0-9]*\).*/\1/p" "$STATE" 2>/dev/null | head -1
}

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

# ---------------------------------------------------------------- apt ----
if command -v apt-get >/dev/null 2>&1; then
  SRC=apt
  if [ "$REFRESH" = yes ]; then
    # NoLocking so a concurrent unattended-upgrades run cannot make this fail,
    # and -qq to keep a daily cron job silent.
    if apt-get -qq -o Debug::NoLocking=true update >/dev/null 2>&1
      then REFRESHED=1; else REFRESH_FAILED=1; fi
  fi
  INST_PATHS="/var/lib/dpkg/status"
  IDX_PATHS="/var/lib/apt/lists /etc/apt/sources.list /etc/apt/sources.list.d /etc/apt/preferences /etc/apt/preferences.d"
  snap_basis
  # update-success-stamp is written by unattended-upgrades, not by apt itself,
  # so it is often absent; the lists directory mtime is the universal fallback.
  META=$(mtime /var/lib/apt/periodic/update-success-stamp)
  [ -n "$META" ] || META=$(mtime /var/lib/apt/lists)

  # dist-upgrade, not upgrade: a security fix that arrives in a renamed package
  # -- a new kernel ABI on Ubuntu is the usual case -- is invisible to `upgrade`,
  # which never installs a package that is not already present. Only Inst lines
  # are counted, so the removals dist-upgrade may also propose are ignored.
  #
  # The security classification lives in the origin annotation inside the
  # parentheses and nowhere else:
  #   Inst openssl (3.5.7-1~deb13u2 Debian-Security:13/stable-security [amd64])
  #   Inst zlib1g  (1:1.3.dfsg+really1.3.1-1+b1 Debian:13.6/stable [amd64])
  # Ubuntu spells it Ubuntu:24.04/noble-security, so testing for "-security"
  # covers both. The test is applied to the parenthesised part alone: matching
  # the whole line counts any package whose *name* contains "security". A
  # package name cannot contain "(", so the cut is unambiguous.
  #
  # A simulation that fails prints no Inst lines, which would count as a clean
  # zero; its exit status says whether there was an answer at all.
  UPGRC=0
  UPG=$(apt-get --just-print -o Debug::NoLocking=true dist-upgrade 2>/dev/null) || UPGRC=$?
  if [ "$UPGRC" -eq 0 ]; then
  set -- $(printf '%s\n' "$UPG" | awk '
    /^Inst / { n++; s=$0; sub(/^[^(]*\(/,"",s); if (s ~ /-security/) sec++ }
    END { printf "%d %d\n", sec+0, n-sec+0 }')
  SEC=${1:-0}; OTH=${2:-0}
  SECPKGS=$(printf '%s\n' "$UPG" | awk '
    /^Inst / { s=$0; sub(/^[^(]*\(/,"",s); if (s ~ /-security/) print $2 }' | join_names)
  AUDST=ok
  # What a dist-upgrade would install under this host's own phasing, holds
  # and pins -- not every candidate newer than what is installed. Ubuntu
  # 26.04 had 15 such candidates; the solver took 4 and deferred 11 to
  # phasing, and 4 is the answer (issue #56).
  OTHER_BASIS=solver
  else
    AUDST=failed; DET="apt-get dist-upgrade simulation failed (exit $UPGRC); nothing counted"
  fi

# ---------------------------------------------------------------- dnf ----
elif command -v dnf5 >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1; then
  if command -v dnf5 >/dev/null 2>&1; then DNF=dnf5; else DNF=dnf; fi
  SRC=$DNF
  if [ "$REFRESH" = yes ]; then
    # dnf4 kept metadata fresh with dnf-makecache.timer; under dnf5 that timer
    # is not guaranteed to exist, so refresh rather than assume.
    if $DNF -q makecache >/dev/null 2>&1
      then REFRESHED=1; else REFRESH_FAILED=1; fi
  fi
  # check-update exits 100 when updates are pending and 0 when none are, so the
  # exit status carries the answer and the output is only good for counting.
  # Rows are "name.arch  version  repo"; blank lines and the "Obsoleting
  # Packages" section are dropped by requiring three fields.
  count_dnf() { run $DNF -q check-update "$@" | awk 'NF==3 && $1 ~ /\./ {n++} END{print n+0}'; }
  # rpm keeps the sqlite database in WAL mode: a commit lands in -wal and
  # reaches rpmdb.sqlite only at a checkpoint, normally when rpm closes it --
  # so a transaction still running, or one whose process died, is in -wal
  # alone. Readers do not write -wal. -shm is the readers' shared index into
  # it, rewritten by every query including this check's own, and is left out.
  # Packages is the Berkeley DB of EL8; its __db.* environment files are left
  # out the same way.
  INST_PATHS="/var/lib/rpm/rpmdb.sqlite /var/lib/rpm/rpmdb.sqlite-wal /usr/lib/sysimage/rpm/rpmdb.sqlite /usr/lib/sysimage/rpm/rpmdb.sqlite-wal /var/lib/rpm/Packages"
  if [ "$DNF" = dnf5 ]; then IDX_DIGEST=dnf5; else IDX_DIGEST=dnf4; fi
  # A basis that cannot be read cannot vouch for an answer, so none is
  # published; the previous one goes on being compared, and fails to match.
  if ! snap_basis; then
    echo "netdash-patchcheck: cannot read the dnf metadata to fingerprint it; keeping the previous result" >&2
    exit 1
  fi
  for d in /var/cache/libdnf5 /var/cache/dnf; do
    META=$(mtime "$d"); [ -n "$META" ] && break
  done
  # 0 and 100 are answers; anything else (a broken repo, no updateinfo
  # support) is a check that did not run, and its empty output is not zero.
  SECRC=0
  SECOUT=$($DNF -q check-update --security 2>/dev/null) || SECRC=$?
  case "$SECRC" in
    0|100)
      AUDST=ok
      SEC=$(printf '%s\n' "$SECOUT" | awk 'NF==3 && $1 ~ /\./ {n++} END{print n+0}')
      SECPKGS=$(printf '%s\n' "$SECOUT" | awk 'NF==3 && $1 ~ /\./ {print $1}' | join_names)
      ALL=$(count_dnf)
      OTH=$((ALL - SEC)); [ "$OTH" -ge 0 ] || OTH=0
      ;;
    *)
      AUDST=failed; DET="$DNF check-update --security failed (exit $SECRC); nothing counted"
      ;;
  esac

# ------------------------------------------------------------- pacman ----
elif command -v pacman >/dev/null 2>&1; then
  SRC=pacman
  # Arch publishes no security classification in the repositories and ships
  # NEITHER tool in base, so with both missing there is nothing to report and
  # no amount of retrying will change that. Say which package to install
  # rather than reporting a generic refresh failure.
  HAVE_CU=0; HAVE_AA=0
  command -v checkupdates >/dev/null 2>&1 && HAVE_CU=1
  command -v arch-audit   >/dev/null 2>&1 && HAVE_AA=1
  if [ "$HAVE_CU" -eq 0 ] && [ "$HAVE_AA" -eq 0 ]; then
    echo "netdash-patchcheck: Arch ships no update-checking tool in base, and" >&2
    echo "  neither checkupdates nor arch-audit is installed. Add at least one:" >&2
    echo "    pacman -S pacman-contrib   # checkupdates: how many updates are pending" >&2
    echo "    pacman -S arch-audit       # which installed packages carry advisories" >&2
    echo "  This host reads as 'not checked' until then, which is the honest" >&2
    echo "  answer: nothing here has looked." >&2
    exit 1
  fi

  # checkupdates syncs into a temporary database rather than /var/lib/pacman/sync,
  # so it cannot leave a partial -Sy behind for a later -Su to turn into a broken
  # partial upgrade. It is therefore the refresh as well as the query, and exits
  # 2 when there is simply nothing to upgrade -- success, not failure.
  # checkupdates syncs a temporary copy of the indexes, so there is no index
  # on disk the answer rests on -- only the installed set.
  INST_PATHS="/var/lib/pacman/local"
  snap_basis
  if [ "$HAVE_CU" -eq 1 ]; then
    CU=""; rc=0
    CU=$(checkupdates 2>/dev/null) || rc=$?
    case "$rc" in
      0|2) OTH=$(printf '%s' "$CU" | grep -c . || true); REFRESHED=1 ;;
      *)   REFRESH_FAILED=1 ;;
    esac
  else
    DET="install pacman-contrib for update counts"
  fi

  # arch-audit reports installed packages carrying Arch Security Team
  # advisories. Absent, SEC stays null -- "nobody classified this" -- rather
  # than 0, which would claim the host had been checked and found clean.
  # -u restricts to advisories with a fix available, which is the actionable
  # set; unfixed advisories are not counted.
  if [ "$HAVE_AA" -eq 1 ]; then
    AA=""; rc=0
    AA=$(arch-audit -uq 2>/dev/null) || rc=$?
    # Some builds exit non-zero when they find something, so output counts as
    # success too.
    if [ "$rc" -eq 0 ] || [ -n "$AA" ]; then
      SEC=$(printf '%s' "$AA" | grep -c . || true)
      SECPKGS=$(printf '%s\n' "$AA" | join_names)
      REFRESHED=1
      SRC="pacman+arch-audit"
      AUDST=ok
    else
      REFRESH_FAILED=1
      AUDST=failed
    fi
  else
    AUDST=unsupported
    [ -n "$DET" ] || DET="install arch-audit to classify security updates"
  fi

# ------------------------------------------------------------- zypper ----
elif command -v zypper >/dev/null 2>&1; then
  ID=$( . /etc/os-release 2>/dev/null; echo "${ID:-}" )
  if [ "$REFRESH" = yes ]; then
    if zypper --non-interactive --quiet refresh >/dev/null 2>&1
      then REFRESHED=1; else REFRESH_FAILED=1; fi
  fi
  # rpm's database wherever this openSUSE keeps it: ndb's Packages.db
  # (Tumbleweed and Leap 15.3+), sqlite with its -wal, or Berkeley DB's
  # Packages (Leap before 15.3), under /usr/lib/sysimage with /var/lib/rpm a
  # link to it or, on older installs, in /var/lib/rpm itself. ndb's Index.db
  # and sqlite's -shm are rewritten by readers and left out.
  INST_PATHS="/usr/lib/sysimage/rpm/Packages.db /usr/lib/sysimage/rpm/rpmdb.sqlite /usr/lib/sysimage/rpm/rpmdb.sqlite-wal /var/lib/rpm/Packages.db /var/lib/rpm/rpmdb.sqlite /var/lib/rpm/rpmdb.sqlite-wal /var/lib/rpm/Packages"
  IDX_DIGEST=zypp
  if ! snap_basis; then
    echo "netdash-patchcheck: cannot read the zypper metadata to fingerprint it; keeping the previous result" >&2
    exit 1
  fi
  case "$ID" in
    *tumbleweed*|*slowroll*)
      # Rolling snapshots ship no patch metadata at all -- patches are a
      # Leap/SLE concept -- so `zypper list-patches` is empty here because the
      # concept does not exist, not because the host is current. A count is the
      # only honest answer; SEC stays null.
      SRC=zypper-rolling
      OTH=$(run zypper --non-interactive --no-refresh --quiet list-updates | awk '$1=="v"{n++} END{print n+0}')
      DET="rolling release: no security classification available"
      AUDST=unsupported
      ;;
    *)
      SRC=zypper-patches
      # "5 patches needed (2 security patches)"
      # patch-check exits 100 with patches needed and 101 with security
      # patches among them; anything else besides 0 is a failed check.
      ZRC=0
      OUT=$(zypper --non-interactive --no-refresh patch-check 2>/dev/null) || ZRC=$?
      case "$ZRC" in
        0|100|101)
          TOTP=$(printf '%s\n' "$OUT" | sed -n 's/^\([0-9][0-9]*\) patches* needed.*/\1/p')
          SECP=$(printf '%s\n' "$OUT" | sed -n 's/.*(\([0-9][0-9]*\) security patch.*/\1/p')
          SEC=${SECP:-0}; TOTP=${TOTP:-0}
          OTH=$((TOTP - SEC)); [ "$OTH" -ge 0 ] || OTH=0
          AUDST=ok
          ;;
        *)
          AUDST=failed; DET="zypper patch-check failed (exit $ZRC); nothing counted"
          ;;
      esac
      ;;
  esac
  # Dated by the newest repository metadata, not the raw/ directory, which
  # zypper's own queries move: a check without a refresh would otherwise date
  # itself as if the indexes had just been fetched.
  META=""
  for f in /var/cache/zypp/raw/*/repodata/repomd.xml /var/cache/zypp/raw/*/content; do
    m=$(mtime "$f")
    if [ -n "$m" ] && { [ -z "$META" ] || [ "$m" -gt "$META" ]; }; then META=$m; fi
  done

# ---------------------------------------------------------------- apk ----
elif command -v apk >/dev/null 2>&1; then
  SRC=apk
  if [ "$REFRESH" = yes ]; then
    if apk update >/dev/null 2>&1
      then REFRESHED=1; else REFRESH_FAILED=1; fi
  fi
  INST_PATHS="/lib/apk/db/installed"
  IDX_PATHS="/var/cache/apk /etc/apk/cache /etc/apk/repositories"
  snap_basis
  # Alpine publishes secdb JSON at secdb.alpinelinux.org, but nothing in the
  # base system consumes it, so there is no security classification on the host.
  # `apk list --upgradable` is the modern spelling; `apk version -l '<'` is the
  # one that works everywhere, and its first line is a header.
  if apk list --upgradable >/dev/null 2>&1; then
    OTH=$(run apk list --upgradable | grep -c . || true)
  else
    OTH=$(run apk version -l '<' | tail -n +2 | grep -c . || true)
  fi
  META=$(mtime /var/cache/apk)
  DET="no security classification available on Alpine"
  AUDST=unsupported

# ----------------------------------------------------------- slackpkg ----
elif command -v slackpkg >/dev/null 2>&1; then
  SRC=slackpkg
  SPDIR=/var/lib/slackpkg
  # Every slackpkg call runs with -batch=on -default_answer=n and stdin closed.
  # Batch mode answers each prompt with default_answer instead of reading one,
  # so the "Do you wish to upgrade selected packages (Y/n)?" at the end of
  # upgrade-all is declined, never accepted. For update the only prompt is
  # "No changes in ChangeLog.txt ... download all other files (y/N)?", where
  # n skips a redundant download and the metadata is current either way.
  if [ "$REFRESH" = yes ]; then
    if slackpkg -batch=on -default_answer=n update </dev/null >/dev/null 2>&1
      then REFRESHED=1; else REFRESH_FAILED=1; fi
  fi
  META=$(mtime "$SPDIR/ChangeLog.txt")
  INST_PATHS="/var/log/packages"
  IDX_PATHS="$SPDIR/ChangeLog.txt $SPDIR/pkglist /etc/slackpkg/blacklist"
  snap_basis

  # There is no query verb: upgrade-all, declined, is the list. It applies the
  # blacklist and repository priority exactly as a real upgrade would, which a
  # hand-rolled pkglist diff would have to reimplement. Exit 20 is slackpkg's
  # "no package found", which here means nothing is pending; 0 is what a
  # declined upgrade with 157 pending returned on the 15.0 host.
  rc=0
  UPG=$(slackpkg -dialog=off -batch=on -default_answer=n upgrade-all </dev/null 2>/dev/null) || rc=$?
  case "$rc" in
    0|20)
        PEND=$(printf '%s\n' "$UPG" | grep -E '^[^ ]+-[^-]+-[^-]+-[^-]+\.t[gxlb]z$' || true)
        TOTAL=$(printf '%s\n' "$UPG" | sed -n 's/^Total package(s): *\([0-9][0-9]*\).*/\1/p')
        # Nothing pending prints "No packages match the pattern for upgrade"
        # and no total at all.
        [ -z "$PEND$TOTAL" ] && printf '%s\n' "$UPG" | grep -q 'No packages match' && TOTAL=0
        # A list that disagrees with slackpkg's own total was misparsed, and a
        # wrong count is worse than the previous one ageing out.
        if [ "$(printf '%s' "$PEND" | grep -c . || true)" != "${TOTAL:-x}" ]; then
          echo "netdash-patchcheck: slackpkg listed ${TOTAL:-no} total, parsed a different count" >&2
          exit 1
        fi ;;
    *)  echo "netdash-patchcheck: slackpkg upgrade-all exited $rc; keeping the previous result" >&2
        exit 1 ;;
  esac

  # Slackware's only security classification is "(* Security fix *)" in the
  # ChangeLog, under a group of package lines (the kernel's five share one
  # description). A pending package is security if any entry for it NEWER than
  # the installed build carries the mark: the log is newest first, so each
  # name is read until its installed build turns up. One installed from the
  # release media never turns up, and the walk stops at the release line --
  # everything above that is a patch it has not had.
  #
  # testing/ and pasture/ are ignored: upgrade-all never takes from them, and
  # a fix to a same-named testing package says nothing about the stable one.
  # Each read is guarded: under set -e a failing one ends the group, awk sees
  # nothing, and every pending package silently vanishes from the count.
  CLASS=$( { ls /var/log/packages 2>/dev/null || true; echo @@PEND@@
             printf '%s\n' "$PEND"; echo @@LOG@@
             cat "$SPDIR/ChangeLog.txt" 2>/dev/null || true; } | awk '
    function pname(f,   n, a, s, i) {
      sub(/^.*\//, "", f); sub(/\.t[gxlb]z$/, "", f)
      n = split(f, a, "-"); s = a[1]
      for (i = 2; i <= n - 3; i++) s = s "-" a[i]
      return s
    }
    function close_group(   i, f, b, k) {
      for (i = 1; i <= ng; i++) {
        f = grp[i]; b = f; sub(/^.*\//, "", b); sub(/\.t[gxlb]z$/, "", b)
        k = pname(f)
        if (!(k in pend) || (k in done)) continue
        if (b == inst[k]) done[k] = 1
        else if (gsec) sec[k] = 1
      }
      ng = 0; gsec = 0; indesc = 0
    }
    /^@@PEND@@$/ { part = 1; next }
    /^@@LOG@@$/  { part = 2; next }
    part == 0 && NF { inst[pname($0)] = $0; next }
    part == 1 && NF { k = pname($0); pend[k] = 1; order[++np] = k; next }
    part == 2 && stop { next }
    part == 2 && /stable is released!/ { close_group(); stop = 1; next }
    part == 2 && /^[^ ]+\.t[gxlb]z:/ {
      if (indesc) close_group()
      if ($0 ~ /^(patches|extra)\//) { f = $0; sub(/:.*/, "", f); grp[++ng] = f }
      next
    }
    part == 2 && /^[^ ]/ { close_group(); next }
    part == 2 { indesc = 1; if (index($0, "(* Security fix *)")) gsec = 1 }
    END {
      close_group()
      for (i = 1; i <= np; i++) print ((order[i] in sec) ? "S " : "O ") order[i]
    }' )
  SEC=$(printf '%s\n' "$CLASS" | grep -c '^S ' || true)
  OTH=$(printf '%s\n' "$CLASS" | grep -c '^O ' || true)
  SECPKGS=$(printf '%s\n' "$CLASS" | sed -n 's/^S //p' | join_names)
  # No ChangeLog means nothing was classified, so every package landed in
  # "other". That is a count, not a finding of zero security fixes.
  if [ ! -s "$SPDIR/ChangeLog.txt" ]; then
    SEC=null; SECPKGS=""; AUDST=failed
    DET="no slackpkg ChangeLog to classify from; run slackpkg update"
  fi
fi

if [ "$SRC" = unknown ]; then
  echo "netdash-patchcheck: no supported package manager found" >&2
  exit 1
fi

# ---- Reboot required ----
# The one false green the package database cannot see: security updates that
# are installed but not yet running. A Fedora host here finished `dnf update`
# with a clean database while still running the old kernel and the old
# libbluez, both of which were on its security list.
#
# null means "this host has no mechanism to ask", never "no reboot needed".
REBOOT=null
case "$SRC" in
apt)
  # /run/reboot-required is created by a helper script, NOT by apt, so its
  # absence on a host without that helper says nothing at all.
  if [ -e /run/reboot-required ] || [ -e /var/run/reboot-required ]; then
    REBOOT=true

  # Test for the SCRIPT, not a package name: it comes from
  # update-notifier-common on Ubuntu and from reboot-notifier on Debian 13,
  # which dropped update-notifier-common entirely (apt-config-auto-update
  # replaces only its APT config half, not this). Same path either way.
  elif [ -x /usr/share/update-notifier/notify-reboot-required ]; then
    REBOOT=false

  else
    # No flag mechanism installed. The running kernel can still be compared
    # against the newest one on disk, which needs no package at all and catches
    # the case that matters most.
    #
    # sort -V, not sort: 6.12.94 sorts AFTER 6.12.107 as text, which would call
    # a freshly-booted host stale on every Debian point release.
    #
    # This can only prove a reboot IS needed. An unchanged kernel says nothing
    # about an openssl update wanting its services restarted, so it stays null
    # rather than claiming false -- a weaker signal must not masquerade as the
    # complete one above.
    KRUN=$(uname -r)
    KNEW=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -1)
    if [ -n "$KNEW" ] && [ "$KNEW" != "$KRUN" ]; then
      REBOOT=true
      DET="${DET:+$DET; }running kernel $KRUN, newest installed $KNEW"
    fi
  fi
  ;;
dnf5|dnf)
  # Verified on Fedora 43: exit 1 with "Reboot is required to fully utilize
  # these updates", 0 when none is needed. It loads repository metadata first,
  # which is why this belongs in the daily job and nowhere near the collector.
  rc=0; $DNF -q needs-restarting -r >/dev/null 2>&1 || rc=$?
  case "$rc" in 0) REBOOT=false ;; 1) REBOOT=true ;; esac
  ;;
zypper-*)
  # NOT `zypper needs-restarting`. The zypper-needs-restarting package ships a
  # standalone /usr/bin/needs-restarting -- a dnf compatibility shim -- and no
  # zypper subcommand at all, so `zypper needs-restarting` answers "Unknown
  # command" even with the package installed. Verified on the Tumbleweed host,
  # where rpm -ql lists exactly the binary and its man page.
  #
  # Being a dnf shim, it takes dnf's convention: -r exits 0 for "no reboot
  # needed" and 1 for "reboot required". Any other status leaves this null.
  if command -v needs-restarting >/dev/null 2>&1; then
    rc=0; needs-restarting -r >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) REBOOT=false ;; 1) REBOOT=true ;; esac
  fi
  ;;
slackpkg)
  # /boot/vmlinuz-* is no use here: Slackware names them vmlinuz-generic-5.15.19
  # and vmlinuz-huge-5.15.19, so the comparison the apt branch makes would call
  # every host stale. The installed kernel package carries the version cleanly
  # (kernel-generic-5.15.223-x86_64-1; -smp on 32-bit, which uname -r repeats).
  # As there, this can only prove a reboot IS needed, so a match stays null.
  KRUN=$(uname -r | sed 's/-smp$//')
  KNEW=$(ls /var/log/packages 2>/dev/null | awk -F- '
    /^kernel-(generic|huge)(-smp)?-[0-9]/ { print $(NF-2) }' | sort -V | tail -1)
  if [ -n "$KNEW" ] && [ "$KNEW" != "$KRUN" ]; then
    REBOOT=true
    DET="${DET:+$DET; }running kernel $KRUN, newest installed $KNEW"
  fi
  ;;
esac

# checked_at means "when was this answer last known current".
#
# A successful refresh settles that: it is now, whether or not anything on disk
# changed. Using the cache's own mtime instead was wrong for dnf, which leaves
# /var/cache/libdnf5 untouched when the metadata it fetched turns out to be
# unchanged -- a Fedora host checking hourly reported checked_at as 344 minutes
# old, and at 48h would have started showing "unknown" while working perfectly.
#
# The metadata timestamp is the fallback for the cases where this run did NOT
# bring anything up to date: NETDASH_PATCH_REFRESH="no", or a refresh that
# failed. There the counts really are as old as the cache, and dating them to it
# lets them age into "unknown" rather than posing as current.
#
# A refresh this run did not make may still have been confirmed by an earlier
# one: an index fetched and found unchanged keeps its old mtime, so the cache
# alone would date the answer older than it is. The last confirmed refresh is
# carried forward from the previous state file and the later of the two used.
IDX_AT=""
if [ "$REFRESHED" -eq 1 ]; then IDX_AT=$NOW; else IDX_AT=$(prev_field index_refreshed_at); fi
if [ "$REFRESHED" -eq 1 ]; then INDEX_REFRESH=ok
elif [ "$REFRESH_FAILED" -eq 1 ]; then INDEX_REFRESH=failed
elif [ "$REFRESH" != yes ]; then INDEX_REFRESH=off
else INDEX_REFRESH=none; fi
if [ "$REFRESHED" -eq 1 ]; then
  CHECKED=$NOW
elif [ -n "$META$IDX_AT" ]; then
  CHECKED=${META:-0}
  [ -n "$IDX_AT" ] && [ "$IDX_AT" -gt "$CHECKED" ] && CHECKED=$IDX_AT
else
  # Neither a fresh refresh nor a datable cache: leaving the previous state file
  # in place lets it age out, which beats overwriting it with a lie.
  echo "netdash-patchcheck: refresh failed; keeping the previous result" >&2
  exit 1
fi
[ "$REFRESH_FAILED" -eq 1 ] && DET="${DET:+$DET; }metadata refresh failed"

# A branch that classified without saying so classified successfully; one
# that left SEC null without saying why could not classify.
if [ -z "$AUDST" ]; then
  if [ "$SEC" = null ]; then AUDST=failed; else AUDST=ok; fi
fi

# The package database or the indexes moved while this ran, so the counts
# above may be a mix of before and after. They are published with the
# fingerprints from BEFORE, which no longer match: the collector's next look
# finds the answer invalidated, so it is shown as history and never as
# current, and a fresh check follows. Refusing to publish instead would loop
# for ever on a package manager that touched its own database while reading.
if [ -n "$INST_PATHS$IDX_PATHS$IDX_DIGEST" ] &&
   { [ "$(fingerprint $INST_PATHS)" != "$B_INST" ] || [ "$(index_basis)" != "$B_IDX" ]; }; then
  echo "netdash-patchcheck: packages or indexes changed during the check; published as already invalidated" >&2
  DET="${DET:+$DET; }packages changed during the check"
fi

JSON=$(printf '{"security":%s,"other":%s,"reboot_required":%s,"checked_at":%d,"source":"%s","detail":"%s","packages":"%s","audit":"%s","checker":"%s","checker_sha256":"%s","assessed_at":%d,"basis_installed":"%s","basis_index":"%s","index_refresh":"%s","index_refreshed_at":%s%s}' \
  "$SEC" "$OTH" "$REBOOT" "$CHECKED" "$SRC" "$DET" "$SECPKGS" "$AUDST" "$NETDASH_VERSION" "$CHECKER_SHA" \
  "$NOW" "$B_INST" "$B_IDX" "$INDEX_REFRESH" "${IDX_AT:-null}" \
  "${OTHER_BASIS:+,\"other_basis\":\"$OTHER_BASIS\"}")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

# Written whole, then moved into place: the collector reads this file every
# 30-60s and must never catch a half-written one.
# The temporary name is this run's own: the collector can start a check while
# the daily one is still running (see its "still about this host"), and two
# runs sharing one .tmp could move each other's half-written file into place.
mkdir -p "$(dirname "$STATE")"
printf '%s\n' "$JSON" > "$STATE.tmp.$$"
mv "$STATE.tmp.$$" "$STATE"
chmod 644 "$STATE"
