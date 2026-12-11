#!/bin/sh
# netdash collector -- macOS. Native tools only: top, vm_stat, sysctl, df, curl.
# Usage: netdash-collector.sh [--print]
set -eu

# Kept in sync with the repository VERSION file by tests/run.sh.
NETDASH_VERSION="0.5.1"

MODE="${1:-}"

# cron on the BSDs and BusyBox crond run with a minimal PATH that often omits
# /usr/local/bin, where curl lives. Appended, not prepended: this adds the
# standard directories when they are missing without overriding whatever the
# caller already chose.
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/pkg/sbin:/usr/pkg/bin:/opt/homebrew/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

CONF="${NETDASH_CONF:-/usr/local/etc/netdash/collector.conf}"
[ -f "$CONF" ] || CONF="/opt/homebrew/etc/netdash/collector.conf"
[ -f "$CONF" ] && . "$CONF"

NETDASH_URL="${NETDASH_URL:-}"
NETDASH_TOKEN="${NETDASH_TOKEN:-}"
HOST="${NETDASH_HOSTNAME:-$(hostname -s 2>/dev/null || hostname)}"

# ---- CPU: second sample from `top` (the first is a since-boot average) ----
CPU=$(top -l 2 -n 0 -s 1 2>/dev/null | awk '
  /^CPU usage:/ { last=$0 }
  END {
    if (last == "") { print "null"; exit }
    if (match(last, /[0-9.]+% idle/)) {
      idle = substr(last, RSTART, RLENGTH-6) + 0
      p = 100 - idle; if (p<0) p=0; if (p>100) p=100
      printf "%.1f", p
    } else print "null"
  }')

# ---- Memory: active + wired + compressed, against hw.memsize ----
MEM_TOTAL=$(sysctl -n hw.memsize)
MEM_USED=$(vm_stat | awk '
  /page size of/ { for(i=1;i<=NF;i++) if ($i+0 > 4000) { ps=$i+0; break } }
  /^Pages active/                  { gsub(/\./,"",$3); active=$3 }
  /^Pages wired down/              { gsub(/\./,"",$4); wired=$4 }
  /^Pages occupied by compressor/  { gsub(/\./,"",$5); comp=$5 }
  END { if (!ps) ps=4096; printf "%.0f", (active+wired+comp)*ps }')

# ---- Disk: one entry per APFS container ----
# APFS volumes in a container share its free space: every volume reports the
# container's total but only its own Used, so no single volume's used/total is
# the disk's fullness. On one Mac the boot container showed Data at 83% while
# the container was really 90% full. So group by container (disk3s1s1 and
# disk3s5 are both disk3) and report used = total - available -- the same
# treatment ZFS pools get on FreeBSD and TrueNAS.
#
# Containers are then dropped unless they hold storage you could actually free:
#   * every volume read-only  -> a mounted image. Xcode's CoreSimulator runtimes
#     are read-only APFS images, permanently ~97% full because that is what a
#     packed image is. They make a Mac with Xcode read CRITICAL forever.
#   * every volume nobrowse   -> Apple's own "not user-facing" marker. Catches
#     the xarts/iSCPreboot/Hardware container, which is read-WRITE and so not
#     caught by the rule above.
# Neither test alone is sufficient: Data is nobrowse, and "/" is read-only, so
# each is rescued by the other volume in its container. Enumerating Apple's
# synthetic volume names was the previous approach and it broke the moment
# an Apple Silicon Mac on macOS 26 showed a set an Intel Mac does not have.
#
# -l keeps this to local filesystems: the NAS is storage the NAS reports.
DISKS=$( { mount 2>/dev/null; printf '@@DF@@\n'; df -k -l 2>/dev/null; } | awk '
  /^@@DF@@$/ { indf=1; next }

  # --- mount(8): collect per-container flags ---
  !indf {
    if ($1 !~ /^\/dev\//) next
    d=$1; sub(/^\/dev\//,"",d); sub(/s[0-9]+.*$/,"",d)
    seenmount=1
    if (match($0, /\([^)]*\)$/)) {
      f=substr($0, RSTART+1, RLENGTH-2)
      if (f !~ /read-only/) rw[d]=1      # container has a writable volume
      if (f !~ /nobrowse/)  br[d]=1      # container has a user-visible volume
    } else { rw[d]=1; br[d]=1 }
    next
  }

  # --- df -k -l ---
  $1 == "Filesystem" { next }
  $1 ~ /^\/dev\// && $2+0 > 0 {
    d=$1; sub(/^\/dev\//,"",d); sub(/s[0-9]+.*$/,"",d)
    mp=$9; for(i=10;i<=NF;i++) mp=mp" "$i
    if ($2+0 > tot[d]) tot[d]=$2+0
    if (!(d in av) || $4+0 < av[d]) av[d]=$4+0
    if (mp == "/") lbl[d]="/"
    else if (!(d in lbl)) lbl[d]=mp
    else if (lbl[d] != "/" && lbl[d] ~ /^\/System\/Volumes\//) lbl[d]=mp
    seen[d]=1
  }

  END {
    for (d in seen) {
      # If mount(8) gave us nothing, report everything rather than nothing --
      # filtering on absent data would silently drop every disk.
      if (seenmount && (!(d in rw) || !(d in br))) continue
      printf "%s\t%.0f\t%.0f\n", lbl[d], tot[d]*1024, av[d]*1024
    }
  }')

# df's Available leaves out purgeable space: local Time Machine snapshots,
# iCloud files already uploaded, caches macOS will evict the moment something
# needs the room. On one Mac df said 22 GB free (96% full) while Finder said
# 45 GB, and 45 GB is what you can actually still write. Foundation's
# "available for important usage" is that figure -- the one Finder shows -- so
# ask for it per container and keep df's number only if the query fails.
# osascript's JavaScript bridge is on every Mac; no Xcode or Swift needed.
JXA='ObjC.import("Foundation");
function run(argv) {
  var v = $.NSURL.fileURLWithPath(argv[0]).resourceValuesForKeysError(
    ["NSURLVolumeAvailableCapacityForImportantUsageKey"], null);
  var n = v.isNil() ? null : ObjC.unwrap(v.objectForKey("NSURLVolumeAvailableCapacityForImportantUsageKey"));
  return n > 0 ? String(n) : "";
}'
DISKS=$(printf '%s\n' "$DISKS" | while IFS="$(printf '\t')" read -r mp tot av; do
  [ -n "$mp" ] || continue
  imp=$(osascript -l JavaScript -e "$JXA" "$mp" 2>/dev/null || true)
  printf '%s\t%s\t%s\t%s\n' "$mp" "$tot" "$av" "$imp"
done | awk -F '\t' '
  {
    mp=$1; tot=$2+0; av=$3+0; imp=$4
    # Purgeable space only ever adds to what df counts as free, so a smaller
    # answer is a broken query rather than a fuller disk.
    basis = "apfs_container_df"
    if (imp ~ /^[0-9]+$/ && imp+0 > av) { av = imp+0; basis = "apfs_container_important" }
    else if (imp ~ /^[0-9]+$/) basis = "apfs_container_important"
    if (av > tot) av = tot
    gsub(/\\/,"\\\\",mp); gsub(/"/,"\\\"",mp)
    printf "D%s{\"mount\":\"%s\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}\n", (n?",":""), mp, tot-av, tot
    printf "B%s\"%s\":\"%s\"\n", (n++?",":""), mp, basis
  }')
# Each reading is a whole APFS container -- System, Data, VM, Preboot and the
# rest share it -- not the volume the label names (issue #49). Said per mount,
# with whether purgeable space was counted free, so "/" at 89% is not read as
# the System volume's own files.
DBASIS=$(printf '%s\n' "$DISKS" | sed -n 's/^B//p' | tr -d '\n')
DISKS=$(printf '%s\n' "$DISKS" | sed -n 's/^D//p' | tr -d '\n')

# kern.boottime reads '{ sec = N, usec = M } ...'. Anchor on the leading brace:
# a greedy .* before 'sec' happily runs past the 'u' in 'usec' and captures the
# microseconds instead, which reads as ~20000 days of uptime.
BOOT=$(sysctl -n kern.boottime | sed -n 's/^{ *sec *= *\([0-9][0-9]*\).*/\1/p')
# The host's own clock at the moment uptime is read, sent as host_ts. The
# server stamps a sample with its own receipt time, and a boot moment worked
# out as receipt minus uptime mixes two clocks: slackware15dot0's came out ten
# seconds off its own (issue #67). Patch checks are dated by this host's clock,
# so "did the check run before the boot" needs the boot on that clock too.
HOST_TS=$(date +%s)
UPTIME=$(( HOST_TS - ${BOOT:-0} ))
OS="$(sw_vers -productName 2>/dev/null || echo macOS) $(sw_vers -productVersion 2>/dev/null || echo '')"
ARCH=$(uname -m)

# ---- Virtualisation ----
# kern.hv_vmm_present is 1 when macOS is running under a hypervisor. It does not
# name which, so a guest reports the generic "vmm". An older macOS without the
# sysctl reports null rather than claiming bare metal.
VIRT=null
HV=$(sysctl -n kern.hv_vmm_present 2>/dev/null || true)
case "$HV" in
  1) VIRT='"vmm"' ;;
  0) VIRT='"none"' ;;
esac

# ---- Patch status ----
# Read back from whatever netdash-patchcheck last wrote on its own daily
# schedule. This stays a file read on purpose: `softwareupdate -l` triggers a
# network scan taking tens of seconds, so at a 60s cadence the scans would
# overlap. An absent, unreadable or truncated file reports null, which the
# server renders as "unknown" -- never as up to date.
PATCHES=null
# An explicit NETDASH_PATCH_STATE is authoritative: if the admin names a file
# and it is missing or malformed, that reports unknown rather than quietly
# falling through to some other host-state file left in a default location.
if [ -n "${NETDASH_PATCH_STATE:-}" ]; then
  PATCH_FILES="$NETDASH_PATCH_STATE"
else
  PATCH_FILES="/usr/local/var/netdash/patches.json /opt/homebrew/var/netdash/patches.json"
fi
for f in $PATCH_FILES; do
  [ -r "$f" ] || continue
  P=$(tr -d '\n' < "$f" 2>/dev/null || true)
  case "$P" in '{'*'}') PATCHES="$P"; break ;; esac
done

# ---- ZFS pool health ----
# `zpool status -p` as text, parsed by the server (server/zfs.py): a parser
# fix then ships with the server rather than to every ZFS host. -p gives exact
# error counts; an OpenZFS too old for it falls back to the plain form, whose
# "1.2K" the server also reads. LC_ALL=C pins the scrub dates to the English
# ctime form, and the zone goes with them because zpool prints local time
# without one. Nothing is sent without pools, or when zpool fails: silence
# lets the last report age out, where an empty one would say "no pools".
# Capped at 64 KB, a quarter of what the server accepts in one payload.
ZFS_JSON=""
if command -v zpool >/dev/null 2>&1; then
  ZST=$(LC_ALL=C zpool status -p 2>/dev/null || LC_ALL=C zpool status 2>/dev/null || true)
  case "$ZST" in
    *"pool:"*)
      ZST=$(printf '%s\n' "$ZST" | head -c 65536 | tr -d '\r' | awk '
        { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t")
          printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }')
      ZFS_JSON=",\"zpool_status\":\"$ZST\",\"tz\":\"$(date +%z)\""
      ;;
  esac
fi

ZFS_JSON="$ZFS_JSON,\"host_ts\":$HOST_TS"
[ -n "$DBASIS" ] && ZFS_JSON="$ZFS_JSON,\"metric_basis\":{\"disk\":{$DBASIS}}"

JSON=$(printf '{"host":"%s","os":"%s (%s)","cpu_pct":%s,"mem_used_bytes":%s,"mem_total_bytes":%s,"uptime_seconds":%d,"disks":[%s],"patches":%s,"virt":%s,"collector_version":"%s"%s}' \
  "$HOST" "$OS" "$ARCH" "$CPU" "$MEM_USED" "$MEM_TOTAL" "$UPTIME" "$DISKS" "$PATCHES" "$VIRT" "$NETDASH_VERSION" "$ZFS_JSON")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

[ -n "$NETDASH_URL" ] || { echo "netdash: NETDASH_URL not set (see $CONF)" >&2; exit 1; }
rc=0
ERR=$(curl -fsS --connect-timeout 5 --max-time 15 -X POST "$NETDASH_URL" \
  -H "Content-Type: application/json" \
  -H "X-Netdash-Token: $NETDASH_TOKEN" \
  --data "$JSON" -o /dev/null 2>&1) || rc=$?
[ "$rc" -eq 0 ] && exit 0

case "$rc" in
  6|7|28|35)
    # Could not resolve / connect / timed out / TLS. The server is simply not
    # reachable from here -- a laptop off the LAN, or the server restarting.
    # Expected and self-correcting, so stay silent: this runs every 60s and
    # would otherwise add ~1440 lines a day to the launchd or cron log.
    exit 0 ;;
esac
# Anything else (notably 22 = HTTP 4xx/5xx, i.e. a bad token) is a real
# misconfiguration that will not fix itself. Say so.
if [ "$rc" -eq 22 ] && [ -z "$NETDASH_TOKEN" ]; then
  echo "netdash: server rejected the post and NETDASH_TOKEN is empty in $CONF" >&2
else
  echo "netdash: post failed (curl $rc): $ERR" >&2
fi
exit "$rc"
