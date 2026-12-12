#!/bin/sh
# netdash collector -- Linux (Debian, Ubuntu, Raspbian, Fedora, Arch, openSUSE,
# Alpine, Slackware, ...). Native tools only: /proc, df, and curl or wget.
# Usage: netdash-collector.sh [--print]   (--print dumps JSON, posts nothing)
set -eu

# Kept in sync with the repository VERSION file by tests/run.sh.
NETDASH_VERSION="0.5.1"

MODE="${1:-}"   # capture before `set --` below reuses the positional params

# cron on the BSDs and BusyBox crond run with a minimal PATH that often omits
# /usr/local/bin, where curl lives. Appended, not prepended: this adds the
# standard directories when they are missing without overriding whatever the
# caller already chose.
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/pkg/sbin:/usr/pkg/bin:/opt/homebrew/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

CONF="${NETDASH_CONF:-/etc/netdash/collector.conf}"
[ -f "$CONF" ] && . "$CONF"

NETDASH_URL="${NETDASH_URL:-}"
NETDASH_TOKEN="${NETDASH_TOKEN:-}"
HOST="${NETDASH_HOSTNAME:-$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)}"

# ---- Virtualisation ----
# systemd-detect-virt is the canonical answer where it exists: it prints "none"
# and exits 1 on bare metal, so the exit status is not the signal -- the word is.
# Absent (Alpine, which has no systemd), the CPUID hypervisor flag says whether
# this is a guest at all, and DMI says whose. A host that can answer neither
# reports null rather than guessing at "none": claiming bare metal is a claim.
#
# Containers come first, as they do in systemd-detect-virt: a container inside a
# VM is still a container, and its kernel is the VM's. Without systemd, podman
# and docker each leave a marker file, and LXC and systemd-nspawn put
# container=<name> in pid 1's environment. A container that shows none of these
# falls through to the hypervisor checks and reads as its host -- the reason a
# per-host "virt" override exists.
VIRT=null
detect_virt() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt 2>/dev/null || true
    return
  fi
  if [ -e /run/.containerenv ]; then echo podman; return; fi
  if [ -e /.dockerenv ]; then echo docker; return; fi
  C=$(tr '\000' '\n' < /proc/1/environ 2>/dev/null | sed -n 's/^container=//p' | head -1)
  if [ -n "$C" ]; then echo "$C"; return; fi
  if ! grep -qm1 '^flags.*[[:space:]]hypervisor\([[:space:]]\|$\)' /proc/cpuinfo 2>/dev/null; then
    # No hypervisor bit. Only call it bare metal if DMI is actually readable;
    # an unreadable DMI on an unknown platform is not evidence of anything.
    [ -r /sys/class/dmi/id/sys_vendor ] && echo none
    return
  fi
  V=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
  P=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
  case "$V $P" in
    *BHYVE*|*bhyve*)              echo bhyve ;;
    *QEMU*|*qemu*)                echo kvm ;;
    *VMware*|*vmware*)            echo vmware ;;
    *innotek*|*VirtualBox*)       echo oracle ;;
    *Microsoft*|*Hyper-V*)        echo microsoft ;;
    *Xen*|*xen*)                  echo xen ;;
    *"Amazon EC2"*)               echo amazon ;;
    *Parallels*)                  echo parallels ;;
    *)                            echo vm ;;   # a guest, vendor unrecognised
  esac
}
V=$(detect_virt)
[ -n "$V" ] && VIRT="\"$V\""

# Container names as systemd-detect-virt prints them; the server keeps the same
# list. Anything else -- "none", a hypervisor, unknown -- is not a container.
case "$V" in
  lxc|lxc-libvirt|systemd-nspawn|docker|podman|rkt|openvz|wsl|proot|pouch|container-other) CTR=1 ;;
  *) CTR=0 ;;
esac

# ---- Container cgroup ----
# A container shares its host's kernel, so /proc/stat, /proc/meminfo and
# /proc/uptime describe the HOST -- unless lxcfs is mounted over them, which
# LXC usually does and docker never does. The container's own cgroup is the one
# reading that is right either way: cgroup v2 at /sys/fs/cgroup, v1 split into
# per-controller directories. Neither readable leaves the /proc figures, which
# are the host's -- the best left to report, not a correct one.
CG=""
if [ "$CTR" = 1 ]; then
  if [ -r /sys/fs/cgroup/cpu.stat ] && [ -r /sys/fs/cgroup/memory.current ]; then CG=v2
  elif [ -r /sys/fs/cgroup/cpuacct/cpuacct.usage ] && [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then CG=v1
  fi
fi

# ---- CPU: two samples of /proc/stat, one second apart ----
read_cpu() { awk '/^cpu /{idle=$5+$6; total=0; for(i=2;i<=NF;i++) total+=$i; print total, idle; exit}' /proc/stat; }
if [ -n "$CG" ]; then
  # CPU time the cgroup used, in microseconds, against wall time from
  # /proc/uptime (host or lxcfs, both advance in real seconds), divided by the
  # CPUs it may use: its cpu.max quota when it has one, else the cores visible
  # to it -- nproc honours a cpuset. One busy core of four is 25%, as on a host.
  cg_usage() {
    if [ "$CG" = v2 ]; then awk '$1=="usage_usec"{print $2; exit}' /sys/fs/cgroup/cpu.stat
    else awk '{printf "%.0f", $1/1000}' /sys/fs/cgroup/cpuacct/cpuacct.usage; fi
  }
  U1=$(cg_usage); W1=$(cut -d' ' -f1 /proc/uptime)
  sleep 1
  U2=$(cg_usage); W2=$(cut -d' ' -f1 /proc/uptime)
  NCPU=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo || true)
  QUOTA=$(cat /sys/fs/cgroup/cpu.max 2>/dev/null || true)
  CPU=$(awk -v u1="$U1" -v u2="$U2" -v w1="$W1" -v w2="$W2" -v n="${NCPU:-0}" -v q="$QUOTA" 'BEGIN{
    split(q, Q, " "); if (Q[1] ~ /^[0-9]+$/ && Q[2]+0 > 0 && Q[1]/Q[2] < n) n = Q[1]/Q[2]
    dw=(w2-w1)*1e6
    if (u1=="" || u2=="" || dw<=0 || n<=0) { print "null"; exit }
    p=100*(u2-u1)/dw/n; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p
  }')
else
set -- $(read_cpu); T1=$1; I1=$2
sleep 1
set -- $(read_cpu); T2=$1; I2=$2
CPU=$(awk -v t1="$T1" -v i1="$I1" -v t2="$T2" -v i2="$I2" 'BEGIN{
  dt=t2-t1; di=i2-i1;
  if (dt<=0) { print "null" } else { p=100*(dt-di)/dt; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p }
}')
fi

# ---- Memory: used = MemTotal - MemAvailable (excludes reclaimable cache) ----
eval "$(awk '
  /^MemTotal:/     {t=$2}
  /^MemAvailable:/ {a=$2}
  # %.0f, not %d: BusyBox awk (Alpine) uses 32-bit signed ints for %d, so a
  # machine with more than 2 GiB reported mem_total_bytes as -2147483648.
  END { printf "MEM_TOTAL=%.0f\nMEM_USED=%.0f\n", t*1024, (t-a)*1024 }
' /proc/meminfo)"
if [ -n "$CG" ]; then
  # The cgroup's charge less its inactive file cache -- the same "not
  # reclaimable" meaning as MemAvailable above. The total is the cgroup's limit
  # when it has one below the machine's RAM, else that RAM: an unlimited
  # container can use all of it.
  if [ "$CG" = v2 ]; then
    CUR=$(cat /sys/fs/cgroup/memory.current); LIM=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
    INF=$(awk '$1=="inactive_file"{print $2; exit}' /sys/fs/cgroup/memory.stat 2>/dev/null || true)
  else
    CUR=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes)
    LIM=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
    INF=$(awk '$1=="total_inactive_file"{print $2; exit}' /sys/fs/cgroup/memory/memory.stat 2>/dev/null || true)
  fi
  eval "$(awk -v c="$CUR" -v l="$LIM" -v i="${INF:-0}" -v t="$MEM_TOTAL" 'BEGIN{
    if (l ~ /^[0-9]+$/ && l+0 > 0 && l+0 < t+0) t = l
    u = c - i; if (u < 0) u = 0
    printf "MEM_TOTAL=%.0f\nMEM_USED=%.0f\n", t, u }')"
fi

# ---- Disk ----
# Built on /proc/mounts rather than df's flags: BusyBox df (Alpine) rejects both
# -l and -x, so the old invocation returned nothing at all there. /proc/mounts is
# universal on Linux and carries the filesystem type and source device, which is
# what the filtering actually needs.
#
# Entries are grouped by source device, because several mount points can be one
# filesystem: btrfs subvolumes (the Fedora and openSUSE default layouts) and bind
# mounts all repeat the same device with identical usage. ZFS is grouped by pool
# and reported as total-available, matching FreeBSD, TrueNAS and macOS -- its
# datasets share the pool's free space, so no single dataset's used/total is the
# disk's fullness.
#
# Network filesystems are skipped: that storage belongs to the host serving it.
#
# Except a container's root: docker and podman build it from overlay, which is
# otherwise skipped as a layer of something else. There it is the container's
# own disk, and its df figures are those of the host filesystem under it.
DISKS=$( { cat /proc/self/mounts 2>/dev/null || cat /proc/mounts 2>/dev/null
           printf '@@DF@@\n'
           df -P -k 2>/dev/null; } | awk -v ctr="$CTR" '
  function unesc(s) {
    gsub(/\\040/," ",s); gsub(/\\011/,"\t",s); gsub(/\\134/,"\\",s); return s
  }
  /^@@DF@@$/ { indf=1; next }

  # --- /proc/mounts: device, mountpoint, fstype ---
  !indf {
    fs=$3
    if (ctr && fs == "overlay" && $2 == "/") { fstype["/"]=fs; dev["/"]=unesc($1); next }
    if (fs ~ /^(proc|sysfs|devtmpfs|tmpfs|devpts|cgroup|cgroup2|pstore|bpf|securityfs|debugfs|tracefs|configfs|fusectl|mqueue|hugetlbfs|autofs|binfmt_misc|squashfs|overlay|ramfs|efivarfs|rpc_pipefs|nsfs|selinuxfs|iso9660|udf|fuse\.gvfsd-fuse|fuse\.portal|fuse\.snapfuse)$/) next
    if (fs ~ /^(nfs|nfs3|nfs4|cifs|smb3|smbfs|ceph|glusterfs|afs|9p|davfs|fuse\.sshfs|fuse\.rclone|fuse\.s3fs)$/) next
    mp=unesc($2)
    fstype[mp]=fs
    dev[mp]=unesc($1)
    next
  }

  # --- df -P -k ---
  $1 == "Filesystem" { next }
  $2+0 > 0 {
    mp=$6; for(i=7;i<=NF;i++) mp=mp" "$i
    if (!(mp in fstype)) next
    fs=fstype[mp]; d=dev[mp]
    if (fs == "zfs") { i=index(d "/", "/"); d="zfs:" substr(d,1,i-1); shared[d]=1 }
    if (!(d in seen)) { seen[d]=1; tot[d]=$2+0; usd[d]=$3+0; avl[d]=$4+0; lbl[d]=mp }
    else {
      if ($2+0 > tot[d]) tot[d]=$2+0
      if ($3+0 > usd[d]) usd[d]=$3+0
      if ($4+0 < avl[d]) avl[d]=$4+0
    }
    if (mp == "/") lbl[d]="/"
    else if (lbl[d] != "/" && length(mp) < length(lbl[d])) lbl[d]=mp
  }

  END {
    for (d in seen) {
      u = (d in shared) ? tot[d]-avl[d] : usd[d]
      if (u < 0) u = 0
      mp = lbl[d]
      gsub(/\\/,"\\\\",mp); gsub(/"/,"\\\"",mp)
      printf "%s{\"mount\":\"%s\",\"used_bytes\":%.0f,\"total_bytes\":%.0f}", (n++?",":""), mp, u*1024, tot[d]*1024
    }
  }')

# The host's own clock at the moment uptime is read, sent as host_ts. The
# server stamps a sample with its own receipt time, and a boot moment worked
# out as receipt minus uptime mixes two clocks: slackware15dot0's came out ten
# seconds off its own (issue #67). Patch checks are dated by this host's clock,
# so "did the check run before the boot" needs the boot on that clock too.
HOST_TS=$(date +%s)
UPTIME=$(awk '{printf "%.0f", $1}' /proc/uptime)
# In a container that is the host's uptime unless lxcfs serves /proc/uptime.
# Without lxcfs, the container's age is the host's uptime less the moment its
# pid 1 started, which /proc/1/stat gives in clock ticks since host boot -- the
# 20th field after the parenthesised command name, which may itself hold spaces.
if [ "$CTR" = 1 ] && ! awk '$2=="/proc/uptime"{f=1} END{exit !f}' /proc/mounts 2>/dev/null; then
  HZ=$(getconf CLK_TCK 2>/dev/null || echo 100)
  CUP=$(sed 's/.*) //' /proc/1/stat 2>/dev/null | awk -v up="$UPTIME" -v hz="$HZ" '
    $20+0 > 0 && hz+0 > 0 { a = up - $20/hz; if (a >= 0) printf "%.0f", a }')
  [ -n "$CUP" ] && UPTIME=$CUP
fi
OS=$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-${NAME:-Linux}}" )
ARCH=$(uname -m)
# Slackware's PRETTY_NAME already ends in the architecture ("Slackware 15.0
# x86_64"), which the " (arch)" this script appends to it then repeated.
case "$OS" in *" $ARCH") OS=${OS%" $ARCH"} ;; esac

# Raspberry Pi OS reports PRETTY_NAME="Debian GNU/Linux 13 (trixie)", so a Pi is
# indistinguishable from any other Debian box by os-release alone. The board
# model lives in the device tree (absent on x86, present on most ARM SBCs).
MODEL=""
for f in /proc/device-tree/model /sys/firmware/devicetree/base/model; do
  if [ -r "$f" ]; then
    MODEL=$(tr -d '\000' < "$f" | sed -e 's/ Rev [0-9.]*$//' -e 's/[[:space:]]*$//')
    break
  fi
done
[ -n "$MODEL" ] && OS="$OS - $MODEL"

# ---- Patch status ----
# Read back from whatever netdash-patchcheck last wrote on its own daily
# schedule. This stays a file read on purpose: every mechanism that can answer
# "are there security updates" costs seconds and usually a network round trip,
# which is untenable at a 30s cadence. An absent, unreadable or truncated file
# reports null, and the server renders that as "unknown" -- never as up to date.
PATCHES=null
PSTATE=""
# An explicit NETDASH_PATCH_STATE is authoritative: if the admin names a file
# and it is missing or malformed, that reports unknown rather than quietly
# falling through to some other host-state file left in a default location.
if [ -n "${NETDASH_PATCH_STATE:-}" ]; then
  PATCH_FILES="$NETDASH_PATCH_STATE"
else
  PATCH_FILES="/var/lib/netdash-collector/patches.json /var/db/netdash-collector/patches.json /var/lib/netdash/patches.json"
fi
for f in $PATCH_FILES; do
  [ -r "$f" ] || continue
  P=$(tr -d '\n' < "$f" 2>/dev/null || true)
  case "$P" in '{'*'}') PATCHES="$P"; PSTATE=$f; break ;; esac
done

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
# The re-check has to outlive the collector, and how it ended has to reach the
# card. ubuntu26dot04server's was started with a bare & inside the oneshot
# collector unit, whose exit ends the unit and kills its cgroup; the re-check
# never finished, and the card sat on "changed since check" with nothing to
# say why. Under systemd (INVOCATION_ID set) it now runs as its own transient
# unit, as cron's children already outlive their job. $PSTATE.reassess holds
# "started how [ended exit]", the wrapper writing the second half; the payload
# carries it as reassess: off / unavailable / launch_failed / running / ok /
# failed / unfinished -- the last for one that never recorded an end.
#
# dnf's indexes are a digest of their content rather than stamps (see the
# check): every dnf query moves its cache directory. A stamp of that directory
# recorded by an earlier check was therefore never a basis at all, and reads
# as moved -- once: the check it starts records the digest instead. zypper's
# likewise: its raw/ and solv/ directories, and repos.d, move under its own
# queries (see the check).
# netdash-patchcheck.sh carries this function verbatim; change both together.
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
basis_moved() { # "path=stamp ..." -> succeeds when any path differs now
  for t in $1; do
    case "$t" in
      /var/cache/dnf=*|/var/cache/libdnf5=*) return 0 ;;
      /var/cache/zypp/raw=*|/var/cache/zypp/solv=*|/etc/zypp/repos.d=*) return 0 ;;
      dnf4-index=*|dnf5-index=*|zypp-index=*)
        [ "$(index_digest "${t%%-*}")" = "$t" ] || return 0 ;;
      *)
        [ "$(stat -c '%Y.%s' "${t%=*}" 2>/dev/null || echo -)" = "${t##*=}" ] || return 0 ;;
    esac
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
    if [ -n "${INVOCATION_ID:-}" ]; then
      # A bare & here dies with the collector's unit. No systemd-run means no
      # way out of the cgroup: launch_failed, not a run that cannot finish.
      if systemctl is-active --quiet netdash-patch-reassess.service 2>/dev/null; then
        :
      elif printf '%s systemd\n' "$RNOW" > "$PSTATE.reassess" 2>/dev/null; then
        systemd-run --no-block --quiet --collect --unit=netdash-patch-reassess \
          --property=RuntimeMaxSec=3600 \
          --setenv=NETDASH_PATCH_REFRESH=no --setenv=NETDASH_JAILS=no \
          --setenv=NETDASH_PATCH_STATE="$PSTATE" \
          /bin/sh -c "$RWRAP" sh "$RECHK" "$PSTATE.reassess" "$RNOW" systemd \
          </dev/null >/dev/null 2>&1 \
          || printf '%s launch_failed\n' "$RNOW" > "$PSTATE.reassess" 2>/dev/null || true
      fi
    elif printf '%s detached\n' "$RNOW" > "$PSTATE.reassess" 2>/dev/null; then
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
ZFS_JSON="$ZFS_JSON,\"patch_schedule\":$(patch_schedule),\"host_ts\":$HOST_TS"

JSON=$(printf '{"host":"%s","os":"%s (%s)","cpu_pct":%s,"mem_used_bytes":%s,"mem_total_bytes":%s,"uptime_seconds":%d,"disks":[%s],"patches":%s,"virt":%s,"collector_version":"%s"%s}' \
  "$HOST" "$OS" "$ARCH" "$CPU" "$MEM_USED" "$MEM_TOTAL" "$UPTIME" "$DISKS" "$PATCHES" "$VIRT" "$NETDASH_VERSION" "$ZFS_JSON")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

[ -n "$NETDASH_URL" ] || { echo "netdash: NETDASH_URL not set (see $CONF)" >&2; exit 1; }

# ---- POST: curl if present, else wget (Alpine ships BusyBox wget, no curl) ----
rc=0
if command -v curl >/dev/null 2>&1; then
  ERR=$(curl -fsS --connect-timeout 5 --max-time 15 -X POST "$NETDASH_URL" \
    -H "Content-Type: application/json" \
    -H "X-Netdash-Token: $NETDASH_TOKEN" \
    --data "$JSON" -o /dev/null 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && exit 0
  case "$rc" in
    6|7|28|35) exit 0 ;;   # resolve/connect/timeout/TLS -- see below
  esac
elif command -v wget >/dev/null 2>&1; then
  ERR=$(wget -q -O /dev/null --timeout=15 \
    --header="Content-Type: application/json" \
    --header="X-Netdash-Token: $NETDASH_TOKEN" \
    --post-data="$JSON" "$NETDASH_URL" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && exit 0
  # BusyBox wget exits 1 for everything, so the message is the only signal.
  # GNU wget uses 4 for a network failure and 8 for an HTTP error response.
  case "$rc$ERR" in
    4*|*"server returned error"*|*"ERROR 4"*|*"ERROR 5"*|*40[0-9]*|*50[0-9]*) ;;
    *) exit 0 ;;
  esac
else
  echo "netdash: neither curl nor wget found; install one of them" >&2
  exit 1
fi

# Reaching here means a real misconfiguration, not a transient network problem.
# Unreachable-server cases exited 0 above: this runs every 30-60s and its log is
# never rotated, so a laptop off the LAN must not add ~1440 lines a day.
if [ -z "$NETDASH_TOKEN" ]; then
  echo "netdash: server rejected the post and NETDASH_TOKEN is empty in $CONF" >&2
else
  echo "netdash: post failed (rc $rc): $ERR" >&2
fi
exit "$rc"
