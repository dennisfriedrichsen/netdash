#!/bin/sh
# netdash collector -- FreeBSD, MidnightBSD, DragonFly, OpenBSD and NetBSD.
# Native tools only: sysctl, df, and curl / fetch / ftp.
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

# FreeBSD packages live under /usr/local/etc; OpenBSD and NetBSD installs put
# the config in /etc. Take whichever exists.
CONF="${NETDASH_CONF:-}"
if [ -z "$CONF" ]; then
  for c in /usr/local/etc/netdash/collector.conf /etc/netdash/collector.conf \
           /usr/pkg/etc/netdash/collector.conf; do
    [ -f "$c" ] && { CONF="$c"; break; }
  done
  CONF="${CONF:-/usr/local/etc/netdash/collector.conf}"
fi
[ -f "$CONF" ] && . "$CONF"

NETDASH_URL="${NETDASH_URL:-}"
NETDASH_TOKEN="${NETDASH_TOKEN:-}"
HOST="${NETDASH_HOSTNAME:-$(hostname -s 2>/dev/null || hostname)}"

# ---- Jail ----
# A FreeBSD jail runs on its host's kernel, so every kernel counter read below
# -- cp_time, physmem, the page queues, boottime, vm_guest -- describes the
# HOST. Reported as-is, a jail on a TrueNAS box shows that box's CPU, memory
# and uptime under the jail's name. security.jail.jailed is 1 only inside one;
# the other BSDs have no such sysctl and read as not jailed.
JAILED=$(sysctl -n security.jail.jailed 2>/dev/null || true)

# ---- CPU: two samples of kern.cp_time ----
# Three different renderings of the same counters:
#   FreeBSD  1000 50 500 20 8430                     (5, space-separated)
#   OpenBSD  7413,20,29570,0,20845,90572418          (6, comma-separated)
#   NetBSD   user = 16238, nice = 3814, ... idle = N (5, "key = value" pairs)
# DragonFly and MidnightBSD print FreeBSD's form.
# Strip everything that is not a digit or separator, so all three reduce to bare
# numbers. Without this, NetBSD only worked by accident: awk coerced the "user"
# and "=" tokens to zero, which happened to leave the arithmetic right while
# quietly depending on idle staying the last field.
# Idle is last on all three, so sum every field and take the last as idle.
cp_time() { sysctl -n kern.cp_time 2>/dev/null | tr -cd '0-9 ,\n' | tr ',' ' '; }
if [ "$JAILED" = 1 ]; then
  # Inside a jail ps sees only the jail's own processes, so their summed %cpu
  # is the jail's share. ps counts one fully busy core as 100, so divide by the
  # core count to land on the same 0-100 scale as cp_time. %cpu is ps's
  # decaying average rather than a one-second delta: it lags a spike by a few
  # seconds, which is the price of not needing racct on the host.
  NCPU=$(sysctl -n hw.ncpu 2>/dev/null || true)
  CPU=$(ps -ax -o %cpu= 2>/dev/null | awk -v n="${NCPU:-0}" '
    { s += $1 } END { if (n+0 <= 0) { print "null"; exit }
                      p=s/n; if(p>100)p=100; printf "%.1f", p }')
else
S1=$(cp_time); sleep 1; S2=$(cp_time)
CPU=$(awk -v a="$S1" -v b="$S2" 'BEGIN{
  na=split(a,A," "); nb=split(b,B," ")
  if (na<4 || nb<4 || na!=nb) { print "null"; exit }
  dt=0; for(i=1;i<=nb;i++) dt += B[i]-A[i]
  di = B[nb]-A[na]
  if (dt<=0) { print "null"; exit }
  p=100*(dt-di)/dt; if(p<0)p=0; if(p>100)p=100
  printf "%.1f", p
}')
fi

# ---- Memory ----
# Reported as "not reclaimable": free and inactive pages are available to the
# system, and the ZFS ARC is cache. Laundry pages are not: they are dirty, and
# must be written out -- usually to swap -- before they can be reused, so they
# count as used. This matches the Linux collector's MemAvailable (which counts
# anonymous memory as used) and the TrueNAS poller (active + wired + laundry,
# less ARC), so every host means the same thing (issue #7).
# Any sysctl that does not exist leaves the value null rather than wrong.
OSNAME=$(uname -s)
MEM_TOTAL=null
MEM_USED=null

# Must never return non-zero: under `set -e`, VAR=$(failing_cmd) aborts the
# script. Several of these sysctls are legitimately absent -- hw.physmem64 does
# not exist on OpenBSD, and kstat.zfs.misc.arcstats.size does not exist on a
# FreeBSD box without ZFS -- and querying one must yield "" rather than death.
sysctl_n() { sysctl -n "$1" 2>/dev/null || true; }

# OpenBSD's buffer cache size in bytes, or "" when it cannot be known.
#
# The kernel counts it in bcstats.numbufpages, behind the vfs.generic.bcachestat
# sysctl -- but that node is a struct, and sysctl(8) cannot read it: OpenBSD
# 7.9 answers "second level name generic in vfs.generic.bcachestat is invalid"
# and still exits 0. top(1) is the one unprivileged base tool that reads it,
# as "Cache:" on its Memory line. `-b -d 1 0` is one batch display with no
# process list: no sleep, no terminal, a handful of lines. Values are KiB,
# printed as NK below 10000K, then as whole MiB (NM) and whole GiB (NG),
# rounded to nearest -- so the figure is good to half a MiB below ~9.8 GiB of
# cache, and to half a GiB above.
#
# Unknown, rather than zero, when top is missing, exits non-zero, prints no
# single well-formed Memory line, or warns on stderr: top zeroes the counters
# when its sysctl fails and still prints "Cache: 0K", so a warning is the only
# thing telling that 0K from a real one. A clean "Cache: 0K" is zero.
#
# The pagedaemon only shrinks the cache down to a floor of about 5% of RAM
# (buflowpages, which nothing exports), so on a host whose cache sits at that
# floor, up to that much of what is subtracted here will not be given back.
# The ARC and NetBSD's file pages are subtracted whole despite their own floors
# (arc_min, vm.filemin); this keeps OpenBSD meaning the same thing.
openbsd_bufcache() {
  _top=$(top -b -d 1 0 2>&1) || return 0
  printf '%s\n' "$_top" | awk '
    /^top:/ { bad=1 }
    $1=="Memory:" {
      n++
      for (i=2; i<NF; i++) if ($i=="Cache:") { v=$(i+1); c++ }
    }
    END {
      if (bad || n!=1 || c!=1 || v !~ /^[0-9]+[KMG]$/) exit
      u=substr(v, length(v)); k=substr(v, 1, length(v)-1)+0
      if (u=="M") k*=1024; else if (u=="G") k*=1048576
      printf "%.0f\n", k*1024
    }'
}

case "$OSNAME" in
# MidnightBSD keeps up with FreeBSD closely enough to share every sysctl read
# here, laundry queue and ARC included. Verified on MidnightBSD 4.0.
FreeBSD|MidnightBSD)
  MEM_TOTAL=$(sysctl_n hw.physmem)
  if [ "$JAILED" = 1 ]; then
    # The page queues are the host's. The jail's footprint is its processes'
    # resident memory, against the host's RAM -- a jail has no memory size of
    # its own unless rctl caps it. Shared libraries are counted once per
    # process that maps them, so this reads a little high, never low.
    MEM_USED=$(ps -ax -o rss= 2>/dev/null | awk '{ s += $1 } END { printf "%.0f", s*1024 }')
    [ -n "$MEM_TOTAL" ] || MEM_TOTAL=null
  else
  PS=$(sysctl_n vm.stats.vm.v_page_size)
  FREE=$(sysctl_n vm.stats.vm.v_free_count)
  INACT=$(sysctl_n vm.stats.vm.v_inactive_count)
  ARC=$(sysctl_n kstat.zfs.misc.arcstats.size); ARC=${ARC:-0}
  if [ -n "$MEM_TOTAL" ] && [ -n "$PS" ] && [ -n "$FREE" ] && [ -n "$INACT" ]; then
    MEM_USED=$(awk -v t="$MEM_TOTAL" -v ps="$PS" -v f="$FREE" -v i="$INACT" -v a="$ARC" 'BEGIN{
      u = t - (f+i)*ps - a; if (u<0) u=0; printf "%.0f", u }')
  else
    MEM_TOTAL="${MEM_TOTAL:-null}"
  fi
  fi
  ;;
DragonFly)
  # FreeBSD's sysctl names, as of before FreeBSD 12 dropped the cache queue.
  # DragonFly still has it: cache pages are clean and can be reused at once,
  # so they count as reclaimable with free and inactive. No ARC -- HAMMER2's
  # cache lives in those same page queues -- and no laundry queue.
  MEM_TOTAL=$(sysctl_n hw.physmem)
  PS=$(sysctl_n vm.stats.vm.v_page_size)
  FREE=$(sysctl_n vm.stats.vm.v_free_count)
  INACT=$(sysctl_n vm.stats.vm.v_inactive_count)
  CACHE=$(sysctl_n vm.stats.vm.v_cache_count); CACHE=${CACHE:-0}
  if [ -n "$MEM_TOTAL" ] && [ -n "$PS" ] && [ -n "$FREE" ] && [ -n "$INACT" ]; then
    MEM_USED=$(awk -v t="$MEM_TOTAL" -v ps="$PS" -v f="$FREE" -v i="$INACT" -v c="$CACHE" 'BEGIN{
      u = t - (f+i+c)*ps; if (u<0) u=0; printf "%.0f", u }')
  fi
  ;;
OpenBSD|NetBSD)
  # OpenBSD refuses to expose vm.uvmexp through sysctl -- it answers "use vmstat
  # or systat" -- and has no hw.physmem64 or vm.uvmexp2 (those are NetBSD names).
  # vmstat -s prints the page counters on both, and its figures cross-check
  # against top: free 51501 pages = 201 MiB against top's "Free: 201M".
  #
  # Field-exact matching matters here: a loose /pages free/ also matches
  # "66725 pages freed by pagedaemon", which is a lifetime counter, not a gauge.
  #
  # What counts as reclaimable differs. NetBSD keeps file cache on the active
  # queue as well as the inactive one, so free + inactive counted most of the
  # cache as used: an idle 512 MiB host with no swap in use read 77%, and 98%
  # whenever the pagedaemon happened to have drained the inactive queue. NetBSD
  # reports the whole cache as "cached file pages", so subtract that in place
  # of inactive -- not as well as it: the inactive pages overlap the file
  # pages, and subtracting both would count part of the cache twice (issue #4).
  #
  # OpenBSD has no file-pages counter. Its cache is the buffer cache, which
  # takes pages off the free list and wires them by hand (wire_count = 1,
  # bypassing uvm_pagewire), so they are on no page queue: not free, not
  # inactive, not even "pages wired". Free + inactive therefore never counted
  # any of it, and it is subtracted on top of them, once (issue #6). See
  # openbsd_bufcache above for where the figure comes from.
  MEM_TOTAL=$(sysctl_n hw.physmem64); [ -n "$MEM_TOTAL" ] || MEM_TOTAL=$(sysctl_n hw.physmem)
  eval "$(vmstat -s 2>/dev/null | awk '
    function opt(seen, v) { return seen ? sprintf("%.0f", v) : "" }
    $2=="bytes" && $3=="per" && $4=="page"  { ps=$1 }
    $2=="pages" && $3=="free"     && NF==3  { free=$1 }
    $2=="pages" && $3=="inactive" && NF==3  { inact=$1 }
    $2=="pages" && $3=="managed"  && NF==3  { mgd=$1;  hasmgd=1 }
    $2=="pages" && $3=="active"   && NF==3  { act=$1;  hasact=1 }
    $2=="pages" && $3=="wired"    && NF==3  { wired=$1; haswired=1 }
    $2=="cached" && $3=="file" && $4=="pages" && NF==4 { file=$1; hasfile=1 }
    END { printf "VM_PS=%.0f\nVM_FREE=%.0f\nVM_INACT=%.0f\nVM_FILE=%s\n", ps, free, inact, opt(hasfile, file)
          printf "VM_MANAGED=%s\nVM_ACT=%s\nVM_WIRED=%s\n", opt(hasmgd, mgd), opt(hasact, act), opt(haswired, wired) }')"
  VM_PS=${VM_PS:-0}; VM_FREE=${VM_FREE:-0}; VM_INACT=${VM_INACT:-0}
  VM_RECLAIM=${VM_FILE:-$VM_INACT}
  # Bytes of buffer cache, or "" when unknown -- including when vmstat lacks the
  # counters that bound it (see the cap below). Unknown is not zero: it leaves
  # the pre-#6 figure, which overstates used by the cache but is never low.
  BUFCACHE=""
  if [ "$OSNAME" = OpenBSD ] && [ -n "$VM_MANAGED" ] && [ -n "$VM_ACT" ] && [ -n "$VM_WIRED" ]; then
    BUFCACHE=$(openbsd_bufcache)
  fi
  if [ -n "$MEM_TOTAL" ] && [ "$VM_PS" -gt 0 ] && [ "$VM_FREE" -gt 0 ]; then
    # Same shape as the FreeBSD formula: physical total minus what the system
    # can reclaim, so every host means the same thing.
    #
    # top and vmstat are two snapshots, and top rounds to the nearest MiB, so
    # the cache can come out larger than the managed pages that are on no
    # queue -- the only place it can live. It is capped there: that keeps the
    # active and wired pages (and the kernel's unmanaged memory) counted as
    # used, rather than letting a skewed reading drive used toward zero.
    MEM_USED=$(awk -v t="$MEM_TOTAL" -v ps="$VM_PS" -v f="$VM_FREE" -v r="$VM_RECLAIM" \
                   -v b="$BUFCACHE" -v m="${VM_MANAGED:-0}" -v a="${VM_ACT:-0}" -v w="${VM_WIRED:-0}" 'BEGIN{
      if (b == "") b = 0
      else { off = (m - f - r - a - w) * ps; if (off < 0) off = 0; if (b > off) b = off }
      u = t - (f+r)*ps - b; if (u<0) u=0; if (u>t) u=t; printf "%.0f", u }')
  else
    MEM_TOTAL="${MEM_TOTAL:-null}"
  fi
  ;;
esac
[ -n "$MEM_TOTAL" ] || MEM_TOTAL=null
[ -n "$MEM_USED" ] || MEM_USED=null

# ---- Disk ----
# FreeBSD: one entry per ZFS pool (datasets share the pool's free space, so
# listing each would report the same pool dozens of times -- 40 on one test
# host),
# using used+available, the usable view, rather than zpool's raw size which
# counts raidz parity. Plus real non-ZFS mounts filtered on df -T's type column,
# because `df -t no<type>` does not exclude on FreeBSD.
# MidnightBSD takes the FreeBSD path as it is. DragonFly takes it too: it has df -T, and needs it, because its
# root is mounted as "serno/<disk>.s1d" with no /dev/ in front. Its nullfs
# type is spelled "null", and the default install null-mounts six of /build's
# directories, each repeating /build's numbers.
# OpenBSD/NetBSD: no df -T, so keep rows whose device sits under /dev/. That is
# what drops tmpfs/kernfs/ptyfs/procfs, since -l does NOT exclude them on NetBSD
# -- its -l output is identical to plain df. NetBSD does ship ZFS, so the pool
# branch above runs there too whenever zfs(8) is present; without it those
# datasets would vanish entirely, their device names not starting with /dev/.
# -l restricts all of them to local filesystems.
ZPOOLS=""
if command -v zfs >/dev/null 2>&1; then
  ZPOOLS=$(zfs list -Hp -d 0 -o name,used,avail 2>/dev/null | awk '
    { total=$2+$3
      if (total > 0) printf "%s{\"mount\":\"%s\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}", (n++?",":""), $1, $2, total }')
fi

if [ "$OSNAME" = "FreeBSD" ] || [ "$OSNAME" = "MidnightBSD" ] || [ "$OSNAME" = "DragonFly" ]; then
  # In a jail, / is reported on its own below, whatever its filesystem.
  OTHER=$(df -k -T -l 2>/dev/null | awk -v jailed="$JAILED" '
    NR>1 && $3+0 > 0 && $2 !~ /^(zfs|devfs|procfs|fdescfs|tmpfs|linprocfs|linsysfs|nullfs|null|cd9660|fusefs|nfs|nfs4|smbfs|cifs)$/ {
      mp=$7; for(i=8;i<=NF;i++) mp=mp" "$i
      if (jailed == 1 && mp == "/") next
      gsub(/\\/,"\\\\",mp); gsub(/"/,"\\\"",mp)
      printf "%s{\"mount\":\"%s\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}", (n++?",":""), mp, $4*1024, $3*1024
    }')
else
  OTHER=$(df -k -l 2>/dev/null | awk '
    NR>1 && $1 ~ /^\/dev\// && $2+0 > 0 {
      mp=$6; for(i=7;i<=NF;i++) mp=mp" "$i
      gsub(/\\/,"\\\\",mp); gsub(/"/,"\\\"",mp)
      printf "%s{\"mount\":\"%s\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}", (n++?",":""), mp, $3*1024, $2*1024
    }')
fi

# A jail's root is usually a ZFS dataset, which the filter above drops in favour
# of whole pools -- and a jail cannot see the pools. Its root is the one disk
# that is its own, so it is reported directly. Datasets share their pool's free
# space, so this is the host pool's fullness as seen from the jail. nullfs
# mounts stay excluded: they are the host's storage lent in, not the jail's.
if [ "$JAILED" = 1 ]; then
  ZPOOLS=""
  JROOT=$(df -k / 2>/dev/null | awk '
    NR==2 && $2+0 > 0 { printf "{\"mount\":\"/\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}", $3*1024, ($3+$4)*1024 }')
  if [ -n "$JROOT" ] && [ -n "$OTHER" ]; then OTHER="$JROOT,$OTHER"
  else OTHER="$JROOT$OTHER"; fi
fi
if [ -n "$ZPOOLS" ] && [ -n "$OTHER" ]; then DISKS="$ZPOOLS,$OTHER"
else DISKS="$ZPOOLS$OTHER"; fi

# FreeBSD and NetBSD print '{ sec = N, usec = M }', DragonFly
# '{ sec = N, nsec = M }'; anchor on the leading brace,
# because a greedy .* before 'sec' runs past the 'u' in 'usec' and captures the
# microseconds (~20000 days of uptime). OpenBSD prints a bare epoch instead.
RAWBOOT=$(sysctl -n kern.boottime 2>/dev/null || true)
BOOT=$(printf '%s' "$RAWBOOT" | sed -n 's/^{ *sec *= *\([0-9][0-9]*\).*/\1/p')
[ -n "$BOOT" ] || BOOT=$(printf '%s' "$RAWBOOT" | sed -n 's/^\([0-9][0-9]*\)$/\1/p')
# The host's own clock at the moment uptime is read, sent as host_ts. The
# server stamps a sample with its own receipt time, and a boot moment worked
# out as receipt minus uptime mixes two clocks: slackware15dot0's came out ten
# seconds off its own (issue #67). Patch checks are dated by this host's clock,
# so "did the check run before the boot" needs the boot on that clock too.
HOST_TS=$(date +%s)
if [ -n "$BOOT" ]; then UPTIME=$(( HOST_TS - BOOT )); else UPTIME=0; fi
OS="$(uname -sr)"
ARCH=$(uname -m)
if [ "$JAILED" = 1 ]; then
  # boottime is the host's. A jail has no boot of its own, but its oldest
  # process started when the jail did, give or take a few seconds.
  # A jail with nothing running in it but this script has no age to read --
  # null, not the host's uptime, which is the one number known to be wrong.
  JUP=$(ps -ax -o etimes= 2>/dev/null | awk '$1+0 > m { m = $1+0 } END { if (m > 0) printf "%.0f", m }')
  UPTIME=${JUP:-null}
  # uname -r is the host's kernel; the jail's own release is its userland,
  # which is what its packages and patches are built against.
  # FreeBSD only: freebsd-version names a FreeBSD release, whatever ran it.
  JREL=""
  [ "$OSNAME" = FreeBSD ] && JREL=$(freebsd-version -u 2>/dev/null || true)
  [ -n "$JREL" ] && OS="FreeBSD $JREL"
fi

# ---- Virtualisation ----
# FreeBSD answers directly. OpenBSD and NetBSD have no equivalent sysctl, so
# the DMI strings are matched instead: a recognised hypervisor vendor names it,
# a real hardware vendor means bare metal, and nothing readable means null
# rather than a guess. Verified: kern.vm_guest reads "none" on the bare-metal
# FreeBSD host.
VIRT=null
virt_name() {
  case "$1" in
    *BHYVE*|*bhyve*)        echo bhyve ;;
    *QEMU*|*qemu*)          echo kvm ;;
    *VMware*|*vmware*)      echo vmware ;;
    *innotek*|*VirtualBox*) echo oracle ;;
    *Microsoft*|*Hyper-V*)  echo microsoft ;;
    *Xen*|*xen*)            echo xen ;;
    *Parallels*)            echo parallels ;;
    *)                      echo "" ;;
  esac
}
case "$OSNAME" in
FreeBSD|MidnightBSD)
  # kern.vm_guest inside a jail answers for the host, so a jail on a physical
  # box would read as bare metal.
  if [ "$JAILED" = 1 ]; then V=jail; else V=$(sysctl_n kern.vm_guest); fi
  [ -n "$V" ] && VIRT="\"$V\""
  ;;
DragonFly)
  # Its own sysctl for the same thing, under another name. "unknown" is a
  # guest it could not identify, which is not an answer.
  V=$(sysctl_n kern.vmm_guest)
  case "$V" in ""|unknown) ;; *) VIRT="\"$V\"" ;; esac
  ;;
OpenBSD|NetBSD)
  HWV=""
  for k in hw.vendor hw.product machdep.dmi.system-vendor machdep.dmi.system-product; do
    HWV="$HWV $(sysctl_n "$k")"
  done
  V=$(virt_name "$HWV")
  if [ -n "$V" ]; then
    VIRT="\"$V\""
  elif [ -n "$(printf '%s' "$HWV" | tr -d ' ')" ]; then
    # DMI readable and no hypervisor vendor in it: real hardware.
    VIRT='"none"'
  fi
  ;;
esac

# ---- Patch status ----
# Read back from whatever netdash-patchcheck last wrote on its own daily
# schedule. This stays a file read on purpose: syspatch -c fetches from the
# mirror on every run, and pkg audit parses the whole vulnerability database.
# An absent, unreadable or truncated file reports null, which the server
# renders as "unknown" -- never as up to date.
PATCHES=null
PSTATE=""
# An explicit NETDASH_PATCH_STATE is authoritative: if the admin names a file
# and it is missing or malformed, that reports unknown rather than quietly
# falling through to some other host-state file left in a default location.
if [ -n "${NETDASH_PATCH_STATE:-}" ]; then
  PATCH_FILES="$NETDASH_PATCH_STATE"
else
  PATCH_FILES="/var/db/netdash-collector/patches.json /var/lib/netdash-collector/patches.json /var/db/netdash/patches.json"
fi
for f in $PATCH_FILES; do
  [ -r "$f" ] || continue
  P=$(tr -d '\n' < "$f" 2>/dev/null || true)
  case "$P" in '{'*'}') PATCHES="$P"; PSTATE=$f; break ;; esac
done
# Run inside a jail by its host (see "Jails, from the host" below), the host's
# copy of the jail's patch check arrives here directly: it lives on the host,
# never in the jail's filesystem where the jail could rewrite it.
case "${NETDASH_PATCHES_JSON:-}" in
  '{'*'}'|null) PATCHES="$NETDASH_PATCHES_JSON"; PSTATE="" ;;
esac

# ---- Is the patch answer still about this host? ----
# The check records what its answer was computed from -- the package database
# and the indexes, as "path=mtime.size" -- and nothing but the next daily run
# rewrites the answer. Installing the very updates it lists leaves them listed
# as pending security updates until then: hermes did, for hours (issue #55).
# One stat per path says whether that is still the state of the host, and the
# server shows a moved one as history, not as a finding and not as zero.
#
# A moved basis also starts the check, in the background and without a
# metadata refresh -- no network, the same answer a daily run would give
# against the indexes on disk -- at most once in ten minutes, so a long
# upgrade does not set off one per minute. NETDASH_PATCH_REASSESS=no leaves
# it to the schedule; the answer still reads invalidated meanwhile.
#
# How the re-check ended has to reach the card: a Linux one started with a
# bare & died with its systemd unit, and the card sat on "changed since check"
# with nothing to say why. cron's children outlive their job, so here it stays
# detached. $PSTATE.reassess holds "started how [ended exit]", the wrapper
# writing the second half; the payload carries it as reassess: off /
# unavailable / launch_failed / running / ok /
# failed / unfinished -- the last for one that never recorded an end.
basis_moved() { # "path=stamp ..." -> succeeds when any path differs now
  for t in $1; do
    [ "$(stat -f '%m.%z' "${t%=*}" 2>/dev/null || echo -)" = "${t##*=}" ] || return 0
  done
  return 1
}
PATCH_MOVED=""
case "$PATCHES" in
  *'"basis_installed":"'*|*'"basis_index":"'*)
    basis_moved "$(printf '%s' "$PATCHES" | sed -n 's/.*"basis_installed":"\([^"]*\)".*/\1/p')" \
      && PATCH_MOVED=installed
    basis_moved "$(printf '%s' "$PATCHES" | sed -n 's/.*"basis_index":"\([^"]*\)".*/\1/p')" \
      && PATCH_MOVED="${PATCH_MOVED:+$PATCH_MOVED,}index"
    PATCHES="${PATCHES%\}},\"basis_changed\":\"$PATCH_MOVED\"}"
    ;;
esac
if [ -n "$PATCH_MOVED" ] && [ -n "$PSTATE" ] && [ "$MODE" != --print ] \
   && [ "${NETDASH_PATCH_REASSESS:-yes}" != no ]; then
  RECHK=""
  for c in "${NETDASH_PATCHCHECK:-}" "$(dirname "$0")/netdash-patchcheck" "$(dirname "$0")/netdash-patchcheck.sh"; do
    [ -n "$c" ] && [ "$c" != no ] && [ -r "$c" ] && { RECHK=$c; break; }
  done
  [ "${NETDASH_PATCHCHECK:-}" = no ] && RECHK=""
  RLAST=""; read -r RLAST _ < "$PSTATE.reassess" 2>/dev/null || true
  case "$RLAST" in ""|*[!0-9]*) RLAST=0 ;; esac
  RNOW=$(date +%s)
  # $1 check, $2 record, $3 started, $4 how: the end is the check's own exit.
  RWRAP='/bin/sh "$1"; rc=$?; printf "%s %s %s %s\n" "$3" "$4" "$(date +%s)" "$rc" > "$2"'
  if [ -n "$RECHK" ] && [ $((RNOW - RLAST)) -ge 600 ]; then
    if printf '%s detached\n' "$RNOW" > "$PSTATE.reassess" 2>/dev/null; then
      env NETDASH_PATCH_REFRESH=no NETDASH_JAILS=no NETDASH_PATCH_STATE="$PSTATE" \
        /bin/sh -c "$RWRAP" sh "$RECHK" "$PSTATE.reassess" "$RNOW" detached \
        </dev/null >/dev/null 2>&1 &
    fi
  fi
fi
# A jail's answer comes from its host's run, and has no record here.
if [ -n "$PATCH_MOVED" ] && [ -n "$PSTATE" ]; then
  R_AT=""; R_HOW=""; R_END=""; R_RC=""
  { read -r R_AT R_HOW R_END R_RC < "$PSTATE.reassess"; } 2>/dev/null || true
  case "$R_AT" in ""|*[!0-9]*) R_AT="" ;; esac
  case "$R_RC" in ""|*[!0-9]*) R_RC="" ;; esac
  R_STATE=""
  if [ "${NETDASH_PATCH_REASSESS:-yes}" = no ]; then R_STATE=off
  elif [ "$MODE" != --print ] && [ -z "${RECHK:-}" ]; then R_STATE=unavailable
  elif [ -z "$R_AT" ]; then :
  elif [ "$R_HOW" = launch_failed ]; then R_STATE=launch_failed
  elif [ "$R_RC" = 0 ]; then R_STATE=ok
  elif [ -n "$R_RC" ]; then R_STATE=failed
  elif [ $(( $(date +%s) - R_AT )) -lt 600 ]; then R_STATE=running
  else R_STATE=unfinished
  fi
  if [ -n "$R_STATE" ]; then
    R_JSON=",\"reassess\":\"$R_STATE\""
    [ -n "$R_AT" ] && [ "$R_STATE" != off ] && [ "$R_STATE" != unavailable ] \
      && R_JSON="$R_JSON,\"reassess_at\":$R_AT"
    [ "$R_STATE" = failed ] && R_JSON="$R_JSON,\"reassess_exit\":$R_RC"
    PATCHES="${PATCHES%\}}$R_JSON}"
  fi
fi

# ---- ZFS pool health ----
# `zpool status -p` as text, parsed by the server (server/zfs.py): a parser
# fix then ships with the server rather than to every ZFS host. -p gives exact
# error counts; an OpenZFS too old for it falls back to the plain form, whose
# "1.2K" the server also reads. LC_ALL=C pins the scrub dates to the English
# ctime form, and the zone goes with them because zpool prints local time
# without one. Nothing is sent without pools, or when zpool fails: silence
# lets the last report age out, where an empty one would say "no pools".
# Not in a jail: it cannot see the pools, and its host reports them.
# Capped at 64 KB, a quarter of what the server accepts in one payload.
ZFS_JSON=""
if [ "$JAILED" != 1 ] && command -v zpool >/dev/null 2>&1; then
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

# ---- Address, inside a jail ----
# The jail's host reports where the jail can be probed, and with vnet -- every
# iocage jail on a TrueNAS box -- jls on the host knows no address at all. From
# inside, ifconfig lists only the jail's own interfaces.
EXTRA="$ZFS_JSON"
if [ "$JAILED" = 1 ]; then
  JADDR=$(ifconfig -a inet 2>/dev/null | awk '$1=="inet" && $2 !~ /^127\./ { print $2; exit }')
  case "$JADDR" in
    *[!0-9.]*|"") ;;
    *) EXTRA=",\"address\":\"$JADDR\"" ;;
  esac
fi

# ---- Jails, from the host ----
# A host reports its own jails, so a jail needs nothing installed to be listed:
# running ones from jls, stopped ones from jail.conf and iocage, which jls
# cannot see. Each running jail is measured by running THIS script inside it
# with jexec -- the same jail-mode readings an in-jail collector takes, from
# the jail's own ps, df and freebsd-version. Jail-side binaries run as the
# jail's root inside the jail, never as the host's: nothing from a jail's
# filesystem is executed or trusted out here.
#
# The script travels as sh -c's argument, not on stdin, and stdin is
# /dev/null: anything inside that reads a terminal -- pkg's bootstrapper asks
# "fetch and install it now?" -- must read end-of-file, not the script.
#
# Names are kept to what the server accepts. A jail named outside that set is
# skipped rather than escaped: it could not be looked up on the dashboard.
jail_boot() { # name -> true|false|null, from rc.conf's jail_enable/jail_list
  case "$(sysrc -n jail_enable 2>/dev/null || true)" in
    [Yy][Ee][Ss]) ;;
    "") echo null; return ;;
    *) echo false; return ;;
  esac
  JL=$(sysrc -n jail_list 2>/dev/null || true)
  if [ -z "$JL" ]; then echo true; return; fi
  case " $JL " in *" $1 "*) echo true ;; *) echo false ;; esac
}
# A running jail's patch result is missing, or older than the jail, after a
# boot that raced the patch check's one look at jls, or once a jail is added or
# restarted. Noticing is cheap here -- a file read and one ps per jail -- and
# the check itself is not, so the patch check is asked to do it, in the
# background, for just those jails (see its "Jails, from the host"). It keeps
# a retry note per jail, so a jail whose check keeps failing is asked about
# every few minutes, then hours -- not every minute. NETDASH_PATCHCHECK names
# the patch check if it is not installed beside this script; "no" turns this
# off.
# -J alone selects only that jail's processes; with -a or -A, ps(1) adds them
# to every process on the host and in every other jail, so neither is given.
jail_start() { # jid -> when its oldest process started, from the host's ps
  ps -x -J "$1" -o etimes= 2>/dev/null | awk -v now="$(date +%s)" '
    $1+0 > m { m = $1+0 } END { if (m > 0) printf "%d", now - m }'
}
jail_due() { # name jid:start -> the patch check's own test, without the lock
  jc=$(sed -n 's/.*"checked_at":\([0-9][0-9]*\).*/\1/p' "$JSTATE/$1.json" 2>/dev/null | head -1)
  js=${2#*:}
  if [ -n "$jc" ]; then [ -n "$js" ] && [ $((jc + 2)) -lt "$js" ] || return 1; fi
  rg=""; rn=""; rf=""
  [ -r "$JSTATE/$1.retry" ] && read -r rg rn rf < "$JSTATE/$1.retry" 2>/dev/null || true
  case "$rn" in ""|*[!0-9]*) return 0 ;; esac
  # A note from an earlier start of the jail says nothing about this one.
  [ "${rg%%:*}" = "${2%%:*}" ] || return 0
  ra=${rg#*:}
  if [ -n "$ra$js" ]; then
    [ -n "$ra" ] && [ -n "$js" ] && [ $((ra - js)) -le 2 ] && [ $((js - ra)) -le 2 ] || return 0
  fi
  [ "$(date +%s)" -ge "$rn" ]
}
JAILS=""
if [ "$OSNAME" = FreeBSD ] && [ "$JAILED" != 1 ] && [ "${NETDASH_JAILS:-yes}" != no ] \
   && command -v jls >/dev/null 2>&1 && command -v jexec >/dev/null 2>&1; then
  SELF=$(cat "$0" 2>/dev/null || true)
  JSTATE=${NETDASH_JAIL_STATE:-/var/db/netdash-collector/jails}
  # Never from --print, which only looks.
  RECHECK=""
  if [ "$MODE" != --print ]; then
    if [ -n "${NETDASH_PATCHCHECK:-}" ]; then
      [ "$NETDASH_PATCHCHECK" = no ] || RECHECK=$NETDASH_PATCHCHECK
    else
      for c in "$(dirname "$0")/netdash-patchcheck" "$(dirname "$0")/netdash-patchcheck.sh"; do
        [ -r "$c" ] && { RECHECK=$c; break; }
      done
    fi
  fi
  DUE=""
  JTMP=$(mktemp "${TMPDIR:-/tmp}/netdash-jails.XXXXXX")
  RUNNING=" "
  jls -h jid name host.hostname 2>/dev/null | sed 1d > "$JTMP" || true
  while read -r JID JNAME JHOST; do
    [ -n "$JID" ] || continue
    case "$JNAME" in ""|*[!A-Za-z0-9_.-]*) continue ;; esac
    # Its hostname, short, is what a collector inside it would call itself,
    # and what TrueNAS lists it as -- so every source agrees on one name.
    JSHORT=${JHOST%%.*}
    case "$JSHORT" in ""|-|*[!A-Za-z0-9_.-]*) JSHORT=$JNAME ;; esac
    RUNNING="$RUNNING$JNAME "
    JP=null
    if [ -r "$JSTATE/$JNAME.json" ]; then
      P=$(tr -d '\n' < "$JSTATE/$JNAME.json" 2>/dev/null || true)
      case "$P" in '{'*'}') JP=$P ;; esac
    fi
    if [ -n "$RECHECK" ] && jail_due "$JNAME" "$JID:$(jail_start "$JID")"; then
      DUE="$DUE $JNAME"
    fi
    E=""
    [ -n "$SELF" ] && E=$(env -u ASSUME_ALWAYS_YES NETDASH_CONF=/dev/null NETDASH_JAILS=no \
        NETDASH_HOSTNAME="$JSHORT" NETDASH_PATCHES_JSON="$JP" \
        jexec "$JID" /bin/sh -c "$SELF" netdash-collector --print </dev/null 2>/dev/null || true)
    # A jail with no /bin/sh, or one whose run failed, is still running: it is
    # listed with no readings rather than left out.
    case "$E" in
      '{'*'}') ;;
      *) E="{\"host\":\"$JSHORT\",\"virt\":\"jail\"}" ;;
    esac
    E="${E%\}},\"state\":\"running\",\"boot\":$(jail_boot "$JNAME")}"
    JAILS="$JAILS${JAILS:+,}$E"
  done < "$JTMP"
  # Stopped: every jail a manager knows of that jls did not just list.
  { for f in ${NETDASH_JAIL_CONF:-/etc/jail.conf /etc/jail.conf.d/*.conf}; do
      [ -r "$f" ] && awk '/^[ \t]*[A-Za-z0-9_.-]+[ \t]*\{/ {
        sub(/^[ \t]*/, ""); sub(/[ \t]*\{.*/, ""); print "conf", $0, "-" }' "$f"
    done
    if command -v iocage >/dev/null 2>&1; then
      iocage list -h 2>/dev/null | awk -F '\t' '$3=="down" { print "iocage", $2, $4 }'
    fi
  } > "$JTMP" 2>/dev/null || true
  while read -r JSRC JNAME JREL; do
    case "$JNAME" in ""|*[!A-Za-z0-9_.-]*) continue ;; esac
    case "$RUNNING" in *" $JNAME "*) continue ;; esac
    RUNNING="$RUNNING$JNAME "
    JOS=null
    case "$JREL" in -|""|*[!A-Za-z0-9._-]*) ;; *) JOS="\"FreeBSD $JREL\"" ;; esac
    if [ "$JSRC" = conf ]; then JB=$(jail_boot "$JNAME"); else JB=null; fi
    JAILS="$JAILS${JAILS:+,}{\"host\":\"$JNAME\",\"os\":$JOS,\"virt\":\"jail\",\"state\":\"stopped\",\"boot\":$JB}"
  done < "$JTMP"
  rm -f "$JTMP"
  # Detached and silent: this runs every minute, the check takes as long as it
  # takes, and its lock turns away a second one asked for meanwhile.
  [ -n "$DUE" ] && /bin/sh "$RECHECK" --jails $DUE </dev/null >/dev/null 2>&1 &
  EXTRA="$EXTRA,\"jails\":[$JAILS]"
fi

# ---- Is the patch check scheduled? ----
# true, false, or null when this cannot tell. An installed checker that
# nothing runs ages its result for ever while looking deployed: two enrolled
# BSD hosts kept a root crontab saying their patch check was unsupported long
# after it was, and their patch state sat eight days old (issue #52). Saying
# so lets the server tell "not scheduled" from "failing" or "stale".
patch_schedule() {
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] &&
     systemctl is-enabled netdash-patchcheck.timer >/dev/null 2>&1; then
    echo true; return
  fi
  # Regular files only: a FIFO there blocks whoever opens it. And grep -c, not
  # -q, so grep reads to the end -- leaving early once the crontab matched
  # left the cat behind it writing to nobody, or, at a FIFO, waiting for ever.
  n=$( { crontab -l 2>/dev/null
         for f in /etc/crontab /etc/cron.d/*; do
           if [ -f "$f" ]; then cat "$f" 2>/dev/null; fi
         done; } | grep -c '^[[:space:]]*[^#[:space:]].*netdash-patchcheck') || n=0
  if [ "$n" -gt 0 ]; then echo true; return; fi
  # Only root's own crontab is where the installer schedules it, and only
  # root can read it.
  if [ "$(id -u 2>/dev/null)" = 0 ]; then echo false; else echo null; fi
}
# ---- What the readings are, inside a jail ----
# Not what they are on a host (issue #66): CPU is the jail's processes' ps
# %cpu, a decaying average, over the parent's cores; memory is their summed
# RSS against the parent's RAM -- shared pages counted once per process, and
# no jail limit implied; disk is the jail root's dataset. Declared so nothing
# downstream reads a low percentage as room under a jail allocation.
if [ "$JAILED" = 1 ]; then
  EXTRA="$EXTRA,\"metric_basis\":{\"cpu\":\"process_cpu_decay_per_parent_core\",\"mem\":\"process_rss_sum_of_parent_ram\",\"disk\":\"jail_root_dataset\"}"
fi

# A jail can be checked from its host (see "Jails, from the host"), so its own
# crontab lacking the check proves nothing there.
if [ "$JAILED" = 1 ] || [ -n "${NETDASH_PATCHES_JSON:-}" ]; then PSCHED=null; else PSCHED=$(patch_schedule); fi
EXTRA="$EXTRA,\"patch_schedule\":$PSCHED,\"host_ts\":$HOST_TS"

JSON=$(printf '{"host":"%s","os":"%s (%s)","cpu_pct":%s,"mem_used_bytes":%s,"mem_total_bytes":%s,"uptime_seconds":%s,"disks":[%s],"patches":%s,"virt":%s,"collector_version":"%s"%s}' \
  "$HOST" "$OS" "$ARCH" "$CPU" "$MEM_USED" "$MEM_TOTAL" "$UPTIME" "$DISKS" "$PATCHES" "$VIRT" "$NETDASH_VERSION" "$EXTRA")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

[ -n "$NETDASH_URL" ] || { echo "netdash: NETDASH_URL not set (see $CONF)" >&2; exit 1; }

if command -v curl >/dev/null 2>&1; then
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
else
  # fetch(1) is in the FreeBSD base system; curl is not. It has no granular
  # exit codes, so unreachable-vs-misconfigured cannot be told apart here;
  # this branch stays loud. Install curl on a host that moves networks.
  exec fetch -q -T 10 -o /dev/null \
    --method=POST \
    --header="Content-Type: application/json" \
    --header="X-Netdash-Token: $NETDASH_TOKEN" \
    --body="$JSON" "$NETDASH_URL"
fi
