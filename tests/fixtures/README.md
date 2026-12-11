# Test fixtures

Every file here is **real output captured from a real host**, not invented. That
matters: most of the bugs these tests lock in came from a command behaving
differently than its documentation or its sibling platforms implied, and a
fixture written from imagination would have encoded the same wrong assumption
the code had.

Hostnames and addresses have been replaced with generic ones; the shape and the
numbers are untouched.

| file | captured from | what it pins down |
|---|---|---|
| `openbsd/df-k-l.txt` | OpenBSD 7.9 | `df -l` output; `-T`, `-B1` and `-x` are all rejected there |
| `openbsd/vmstat-s.txt` | OpenBSD 7.9 | page counters — `sysctl vm.uvmexp` is refused, answering "use vmstat" |
| `openbsd/vmstat-s-bufcache.txt` | OpenBSD 7.9 GENERIC#30 amd64 (openbsd7dot9), 2026-12-09 | the full `vmstat -s`, one session with `top-b-d1-0.txt`: 33252 managed pages on no queue, which the 88M buffer cache must fit inside |
| `openbsd/top-b-d1-0.txt` | OpenBSD 7.9 GENERIC#30 amd64 (openbsd7dot9), 2026-12-09 | `top -b -d 1 0`: four header lines, `Cache: 88M` (KiB shown as K/M/G), two trailing blank lines; `Free: 222M` matches the vmstat capture's 56857 free pages |
| `openbsd/cp_time.txt` | OpenBSD 7.9 | six fields, comma-separated |
| `openbsd/pkg_add-un-none.txt` | OpenBSD 7.9 | the quirks signature line pkg_add always prints — not an update |
| `openbsd/pkg_add-un-quirks-same.txt` | OpenBSD 8.0 | signature plus `quirks-7.227->7.227: ok` — quirks at the version it has, not an update |
| `netbsd/df-k-l.txt` | NetBSD 11.0 | `-l` does **not** exclude tmpfs/kernfs/ptyfs/procfs here |
| `netbsd/vmstat-s.txt` | NetBSD 11.0 | page counters; both `vm.uvmexp` and `vm.uvmexp2` are refused |
| `netbsd/cp_time.txt` | NetBSD 11.0 | `user = N, nice = N, ...` key/value pairs |
| `macos/df-k-l-intel.txt` | macOS 15.7.9, Intel | five APFS volumes sharing one container's free space |
| `macos/mount-intel.txt` | macOS 15.7.9, Intel | the `read-only` / `nobrowse` flags the filter depends on |
| `macos/df-k-l-applesilicon.txt` | macOS 26.6.2, Apple Silicon | Xcode CoreSimulator runtimes, permanently ~97% full |
| `macos/mount-applesilicon.txt` | macOS 26.6.2, Apple Silicon | `Hardware`/`xarts`/`iSCPreboot` are read-**write** but `nobrowse` |
| `linux/proc-mounts-opensuse.txt` | openSUSE layout | eight btrfs subvolumes on one device, plus ZFS and NFS |
| `linux/df-P-k-opensuse.txt` | openSUSE layout | the same filesystem repeated once per subvolume |
| `freebsd/df-k-T-l.txt` | FreeBSD 15.1 | `-T` is accepted here and on DragonFly, nowhere else |
| `midnightbsd/df-k-T-l.txt` | MidnightBSD 4.0 (bhyve guest) | `df -T` works as on FreeBSD; the header says `1024-blocks` |
| `midnightbsd/mport-list-updates.txt` | MidnightBSD 4.0 | `mport list updates`: `name  version  <  newversion`, 17 rows and a blank line |
| `midnightbsd/sec-feed-502.html` | sec.midnightbsd.org, 2026-10-31 | the 502 the CVE feed gave every request while `mport audit` printed nothing and exited 0 |
| `dragonfly/df-k-T-l.txt` | DragonFly 6.4 (bhyve guest) | root is `serno/<disk>.s1d`, no `/dev/`; six `null` mounts repeat `/build`'s numbers |
| `dragonfly/pkg-audit.txt` | DragonFly 6.4 | FreeBSD's `pkg audit` wording exactly: 17 problems in 6 packages |
| `dragonfly/pkg-version-refresh.txt`, `freebsd/pkg-version-refresh.txt` | DragonFly 6.4; FreeBSD 15.1 pkgbase (rubidium) | `pkg version -vRL=` with nothing pending: only the catalogue refresh lines, two per repository and one more |
| `freebsd/pkg-version-pending.txt` | FreeBSD 16 snapshot, pkgbase (freebsd16pkgbase) | `pkg version -U -vRL=` with 11 base packages behind: one line per package, nothing else |
| `freebsd/pkg-version-refresh-only.txt` | FreeBSD 15.1-RELEASE-p8, pkg 2.9.2 (fastfetch-core) | `pkg version -vRL=` with nothing pending: two repositories' refresh lines and the closing one, five lines that read as `other=5` |
| `freebsd/pkg-version-refresh-pending.txt` | composed | the fastfetch-core refresh lines above, then the five ports lines of `pkg-version-pkgbase-patch.txt`: the order pkg prints them in when it refreshes first |
| `freebsd/pkg-version-operators.txt` | composed, rubidium and pkg's `src/version.c` | one record per operator: the `?` (`orphaned:`) and `=` lines as rubidium printed them for `pkg version -U -ovR`, against a repository that lacked the packages for `?`; the `>` and `!` lines from pkg's format strings, never seen live; and a long origin running into its `<` |
| `freebsd/pkg-version-pkgbase-patch.txt` | FreeBSD 15.1-RELEASE-p6 pkgbase (rubidium), 2026-11-18 | `pkg version -U -ovRL=` with p7 out: 65 `base/` origins to 15.1p7 and 5 ports behind |
| `omnios/kstat-p.txt` | OmniOS r151054by (omnios, bhyve guest) | `kstat -p` lines: `cpu::sys:cpu_nsec_*` (cpu 0 whole, cpu 1 cut short by the capture), `unix:0:system_pages`, `boot_time` |
| `omnios/df-n.txt` | OmniOS r151054by | `df -n`: `<mount> : <type>`, padded; everything but ZFS is tmpfs, lofs or a kernel pseudo-fs |
| `omnios/zfs-list.txt` | OmniOS r151054by | `zfs list -Hp -d 0`, name/used/avail of the capture's wider listing |
| `omnios/zpool-status-p.txt` | OmniOS r151054by | `zpool status -p`: illumos device names (`c3t0d0`), `scan: none requested` |
| `omnios/smbios-system.txt` | OmniOS r151054by | the SMBIOS system record: bhyve is Manufacturer `FreeBSD`, Product `BHYVE` |
| `omnios/beadm-H.txt` | OmniOS r151054by, after its update's reboot | `beadm list -H`: semicolon-separated, the running BE flagged `NR` |
| `omnios/pkg-update-n-none.txt` | OmniOS r151054by | `pkg update -n` with nothing to do: catalogue refresh, the planner, "No updates available for this image." |
| `omnios/patches-adapter.json` | OmniOS r151054by | the state file a host-local Python adapter wrote before this collector: `json.dumps` spacing, `"reboot_required": null` |
| `omnios/release.txt` | OmniOS r151054by | `/etc/release`: the distribution and release on line 1, indented |
| `freebsd/zfs-list.txt`, `netbsd/zfs-list.txt` | — | `zfs list -Hp -d 0` pool roots |
| `freebsd/zpool-status-p.txt` | FreeBSD 15.1, OpenZFS 2.4.2 (cerium, at -0500) | `zpool status -p`: two pools, a multi-line `status:`, the scrub line's local-time date, and `repaired 0B` even under `-p` |
| `truenas/core13/*.json` | TrueNAS CORE 13.0-U6.8 (mercury) | `/pool`, `/boot/get_state`, `/disk`, `/smart/test/results`, `/disk/smart_attributes`: the boot pool's tree is `groups`, not `topology`; tests are dated in power-on hours |
| `truenas/freecore15/*.json` | FreeCORE 15.1-U1.4 | the same endpoints: a pool never scrubbed (every scan field null), a disk with no tests, and the 422 a non-ATA disk gives for attributes |
| `freebsd/cp_time.txt` | FreeBSD 15.1 | five fields, space-separated |
| `freebsd/df-k-root.txt` | FreeBSD 15.1 | `df -k /`, which is all a jail reports of disk; captured on a host, since a jail's columns are the same |
| `linux/apt-dist-upgrade.txt` | Debian 13 | the security origin sits *inside* the parentheses |
| `linux/zypper-list-updates-tumbleweed.txt` | openSUSE Tumbleweed | 23 real pending updates; header and `---+---` separator must not count |
| `linux/zypper-patch-check-tumbleweed.txt` | openSUSE Tumbleweed | the same host answering *"0 patches needed"* |
| `netbsd/pkg_admin-audit.txt` | NetBSD 11.0 | `Package X has a Y vulnerability, see URL` — one line per finding |
| `linux/dnf5-check-update.txt` | Fedora 43 | dnf5's three-column rows; 11 pending |
| `linux/dnf5-check-update-security.txt` | Fedora 43 | the 6 of them that are security — kernel is *not* among them |
| `freebsd/pkg-audit.txt` | FreeBSD 15.1 | `14 problem(s) in 9 package(s) found.` — the package count is the one to use |
| `netbsd/pkg_admin-audit-nodb.txt` | NetBSD 11.0 | the same command with no database: must count zero, not one |
| `netbsd/pkgin-upgrade-none.txt` | NetBSD 11.0 | `nothing to do.` — a real zero, not a parse failure |
| `linux/apt-dist-upgrade-phased.txt` | composed, ubuntu26dot04server's 2026-12-11 audit capture (issue #56) | `apt-get -s dist-upgrade` selecting 4 upgrades from `-updates` and deferring 11 to phasing: Inst records with the installed version in brackets, Conf lines, the deferred list; only the four Inst lines count |
| `netbsd/pkgin-upgrade-refresh.txt` | NetBSD 10.2 and 11.0_STABLE (netbsd10dot0, netbsd11dot0), 2026-12-11, verbatim from issue #60 | `pkgin -n upgrade` with one upgrade and two same-version refreshes, and the summary line that is the answer |
| `freebsd/pkg-upgrade-n-none.txt` | FreeBSD 15.1 pkgbase (rubidium), 2026-12-11 | `pkg -o REPO_AUTOUPDATE=false upgrade -n` with nothing to do |
| `freebsd/pkg-upgrade-n-heldback.txt`, `freebsd/pkg-upgrade-n-heldback-none.txt` | composed: the held-back lines and counts of freebsd14dot4package and freebsd15dot1package (issue #59), in pkg's transaction layout; the 23 package names are placeholders | the solver holding one candidate back: 23 of 24 upgraded, and 0 of 1 |
| `macos/softwareupdate-none.txt` | macOS 26.6.2 | both streams combined: the all-clear string is what makes a zero safe to report |
| `macos/softwareupdate-stdout-only.txt` | macOS 26.6.2 | the same command with stderr discarded — a lone banner, and not an all-clear |
| `services/plex-identity.xml` | Plex Media Server 1.41.3 | `/identity`: one `MediaContainer` start tag, no token needed (machineIdentifier replaced) |
| `services/hass-manifest.json` | Home Assistant | `/manifest.json`, the unauthenticated proof the frontend is HA's |
| `services/transmission-rpc-409.*` | Transmission, RPC 6.0.1 | the CSRF 409 and its `X-Transmission-Session-Id` (id replaced) |
| `services/transmission-session-stats.json` | Transmission, RPC 6.0.1 | `session-stats` from an idle daemon: zero torrents is a real answer |
| `ipmi/channel-auth-reply.hex` | Supermicro BMC (mercury's) | the pre-session Get Channel Authentication Capabilities reply: completion 00, IPMI 2.0 |
| `slackware/slackpkg-upgrade-all.txt` | Slackware 15.0 | `upgrade-all` declined in batch mode: 157 pending, and the `Total package(s)` line the count is checked against |
| `slackware/ChangeLog-excerpt.txt` | Slackware 15.0 mirror | `(* Security fix *)` under a *group* of package lines (the kernel's five), a bugfix entry directly above a security one, and the release line |

`apt-dist-upgrade.txt` is real `apt-get --just-print` output, captured with
`-o Dir::State::status=/dev/null` because the host had nothing pending — that
makes apt resolve every dependency as a fresh install, so the `Inst` lines and
their origin annotations are exactly what a real pending upgrade produces. It
deliberately includes `debian-security-support`, a genuine package whose *name*
contains `-security` but which ships from the plain archive: a naive whole-line
match counts 4 security updates where there are 3.

The two `zypper-*-tumbleweed.txt` files are one capture from one host at one
moment, and they only mean anything as a pair: `patch-check` says 0 patches and
0 security patches while `list-updates` lists 23, including `kernel-default`.
Tumbleweed ships no patch metadata, so the zero is an absence of data rather
than a clean bill of health. Routing a rolling release through the patch-check
branch would report that host as up to date.

`freebsd/pkg-audit.txt` is the real capture with its `CVE:` lines removed —
one chromium entry alone listed over 300 of them, and nothing in the parse reads
them. Every remaining line is verbatim, including all nine `is vulnerable`
headers and the summary line the parse actually depends on.

`slackware/ChangeLog-excerpt.txt` is six verbatim runs of the real 2.4MB
`slackware64-15.0/ChangeLog.txt`, cut at entry boundaries, newest first as
upstream writes it. The upgrade-all capture is from a 15.0 host that had never
been patched, which is why it pends nearly every package in `patches/`.

`openbsd/vmstat-s-bufcache.txt` and `openbsd/top-b-d1-0.txt` came from one
shell command on openbsd7dot9 (hw.physmem=497573888, kern.bufcachepercent=20),
which also showed that `sysctl vfs.generic.bcachestat` is refused — *"second
level name generic in vfs.generic.bcachestat is invalid"* — with exit status 0.
The `openbsd-bufcache` cases in `tests/run.sh` vary only top's `Cache:` field,
or its exit status, stderr or whole output, through `MOCK_TOP_TEXT`,
`MOCK_TOP_RC` and `MOCK_TOP_ERR`. Those displays are synthetic and live in the
test script, not here. The older `openbsd/vmstat-s.txt` is a different moment
with no top capture beside it, so the `openbsd` case runs it without top, which
is the fallback figure.

`cp_time.txt` holds two lines: two successive reads, so the mock can return a
delta rather than a single sample.

Not here, on purpose: `ipmitool sdr elist` and `chassis status` output. No BMC
credentials were available to capture any, so `tests/ipmi.py` carries
format-derived samples inline and says so. Replace them with a real capture
once there is one.

`truenas/*/*.json` are the API's answers verbatim, except that each disk's
serial and LUN id are replaced with `SERIAL-<DEV>` and `LUNID-<DEV>`, and the
box's hostname with `nas`. The `smart-attributes-*.json` files for FreeCORE
hold the HTTP 422 error body the box returned, wrapped as `{"__error__": ...}`
by the capture script; `tests/storage.py` replays them as the errors they were.
No box here has a DEGRADED pool, a failed test or a scrub with errors, so
`tests/storage.py` builds each of those by changing one field of these real
answers.

`freebsd/zpool-status-p.txt` came through a terminal paste, which turned
zpool's tab indentation into four spaces; the text is otherwise verbatim.
`tests/storage.py` parses it again with the tabs put back and requires the
same result.
