# Patch status: what each platform can actually tell you

Notes behind the **Patches** indicator on each card. Recorded here because the
per-platform differences are not guessable, several of the obvious commands are
wrong in ways that fail silently, and the useful answer on three of these
platforms is "the OS cannot tell you that".

Everything below is from man pages and source unless marked **verified**, which
means it was run against a real host and the output pasted in.

## "Up to date with security patches" is three different questions

No single number is comparable across these platforms, because they do not
answer the same question:

| question | platforms that answer it |
|---|---|
| pending updates, classified as security | Debian, Ubuntu, Raspbian, Fedora, openSUSE Leap, Slackware, macOS |
| installed packages with known CVEs | FreeBSD, MidnightBSD, DragonFly, NetBSD, Arch (with `arch-audit`) |
| base-system patches pending, separate from packages | FreeBSD, OpenBSD |
| "N packages behind", no security classification at all | Alpine, Arch (base), openSUSE Tumbleweed, OpenBSD packages, OmniOS |

A host reporting `security: 0` therefore means something different on Alpine
(nothing knows how to classify) than on Debian (apt looked, and there are none).
The payload carries `source` so the UI can say which was meant.

Two of these are worth stating plainly because they are gaps, not oversights:

- **NetBSD has no base-system patch mechanism.** There is no `syspatch` or
  `freebsd-update` equivalent; base security fixes mean rebuilding from source
  or installing new sets. netdash reports NetBSD *packages* and says nothing
  about base, rather than implying base is clean. DragonFly is the same: base
  is rebuilt from source, and only its `pkg` packages are audited.
- **MidnightBSD's audit needs the network, and fails silently.** `mport audit`
  asks sec.midnightbsd.org about each package and, when that request fails,
  skips the package and still exits 0, so a down feed prints exactly what a
  clean host does. The check asks the feed directly first and reports
  security as unknown when it does not answer. Base is not checked.
- **OmniOS's IPS has no security classification.** Security fixes ship in
  each release's weekly updates alongside everything else, so the count is of
  packages `pkg update -n` would change, and `security` is `null`. Not `pkg
  list -u`: it lists any newer version in the catalogue, including ones the
  installed `entire` incorporation will never allow.
- **openSUSE Tumbleweed ships no patch metadata.** Patches are a Leap/SLE
  concept, so `zypper list-patches` is empty there by design — not because the
  host is current. Tumbleweed can only ever report a count.

## Two failure modes this design exists to avoid

**A stale check reads as green.** "0 pending" from package metadata last
refreshed in March is the worst possible output for a security indicator: it is
indistinguishable from a patched host. Every check therefore records
`checked_at`, and the server renders anything older than `patch_stale_hours`
as *unknown* — never as OK. On macOS the same trap has a second door:
`AutomaticCheckEnabled` being false freezes the cached counts forever, so that
key gates the whole reading.

The same rule runs against a second clock: a check whose `checked_at` is older
than the host's own boot (`host_ts` minus the `uptime_seconds` in the same
sample — `host_ts` being the host's clock when it read its uptime, so the boot
and `checked_at` share one clock) is describing a
machine that is no longer there, and also reads *unknown*. A sample's `ts` is
the server's receipt time, not the host's: computing the boot from it carried
the host's clock offset and the collection delay into the comparison —
slackware15dot0's boot came out 9.5 seconds from one measured on the host
(issue #67). Collectors older than `host_ts` still fall back to `ts`. `reboot_required` is
why it earns its own rule rather than waiting for the next scheduled check: it
comes from `/var/run/reboot-required`, which is tmpfs and is emptied by the
very reboot that satisfied it, so a pending reboot dated before the last boot
is not merely doubtful but known to be wrong. It is dropped rather than
repeated, and the counts go with it — if the reboot ended a patch run, what was
pending beforehand is precisely what just got installed. The card says *checked
before reboot* rather than the bare *check stale* it would otherwise share with
a host nobody has looked at in a fortnight — unless the check is already past
`patch_stale_hours` too, in which case it says *check stale*. The reboot
explains a check that was current until the host went down; one that had
already stopped arriving before that has a different problem, and naming the
reboot sends you looking in the wrong place.

This is not airtight, and errs the same way the rest of this does. A host whose
refresh failed dates its counts by the package cache rather than by the run
(see `CHECKED` in the script), so a cache older than the last boot lands here
too — which is the honest reading of counts that really are that old.

**The check is far too expensive for the collector.** Every mechanism below
either hits the network or parses the entire package database; the fast ones
still take seconds. At a 30–60s collector cadence that is untenable. So the
work is split: a separate `netdash-patchcheck` writes a small JSON file, and
the collector — which must stay fast — only reads that file back.

```
netdash-patchcheck  (daily + at boot, root, network)  ->  patches.json
netdash-collector   (every 30-60s)                    ->  reads it, inlines it
```

**And once at every boot**, because the daily schedule reads one situation
badly. Patching a machine and rebooting it is the single most common way its
patch state changes, and nothing about a reboot updates the state file — so
until the next daily run the dashboard is still describing the machine as it
was before it went down. `reboot_required` is the worst of it: it comes from
`/var/run/reboot-required`, which lives on tmpfs and is cleared by the very
reboot that satisfied it, so a patched and rebooted host goes on asking to be
rebooted for up to a day. One live host sat that way for two hours on the
strength of a check that had run ten hours before it went down.

The boot run is ordered after `network-online.target` and pulls it in
(`Wants=`, not only `After=`, which orders nothing on a timer-started unit
unless something else brings the target into the transaction). A refresh that
runs before the network is up falls back to dating the counts by the package
cache, and on that path the check keeps the previous result rather than
overwriting it — which would leave exactly the stale reboot flag the boot run
is there to clear.

The fleet spread moved out of `RandomizedDelaySec` and into the calendar minute
to make room for this. A randomised delay applies to every elapse point in a
timer, boot included, so keeping it would have meant waiting up to an hour
after a reboot to see the thing you rebooted for. Non-systemd hosts get an
`@reboot` crontab line beside the daily one; every cron the installer targets
(the three BSDs, BusyBox) has that extension, and a cron that rejects it falls
back to the daily line alone rather than losing the whole crontab.

The state file lives at `/var/lib/netdash-collector/patches.json` on Linux,
`/var/db/netdash-collector/patches.json` on the BSDs, and
`<brew --prefix>/var/netdash/` on macOS. All three collectors search every one
of those paths, so a mis-guessed platform convention degrades to *unknown*, not
to a wrong reading.

The `-collector` suffix matters on a host that also runs the netdash server.
`/var/lib/netdash` is the *server's* data directory — mode 750 `netdash:netdash`,
holding the database — and `deploy.sh` runs `chown -R netdash:netdash` over it.
Collector state written there ended up owned by another component and changed
owner on the next server deploy. The old paths are still searched, so a host
installed before this keeps working until its next patch check.

## Per platform

The division that matters is which half is cheap. Where the OS already
refreshes on its own schedule, netdash reads what is there and schedules
nothing.

| platform | cheap local read | refresh (daily job) | already refreshed by the OS? |
|---|---|---|---|
| Debian / Ubuntu / Raspbian | `apt-get --just-print upgrade` | `apt-get update` | only with `unattended-upgrades` |
| Fedora | `dnf5 check-update --security` | `dnf5 makecache` | dnf4 yes; dnf5 **check the host** |
| Arch | — | `checkupdates`, `arch-audit` | no |
| openSUSE Tumbleweed | `zypper --no-refresh list-updates` **(verified)** | `zypper refresh` | no |
| Alpine | `apk list --upgradable` | `apk update` | no |
| Slackware | `slackpkg upgrade-all`, declined **(verified)** | `slackpkg update` | no |
| FreeBSD | `pkg audit -q`, `freebsd-update updatesready` | none needed | **yes, both** |
| MidnightBSD | `mport list updates`; `mport audit` asks sec.midnightbsd.org per package | `mport index` | no |
| DragonFly | `pkg audit -q` | `pkg audit -F` | unverified (pkg's periodic script, if enabled) |
| OpenBSD | — | `syspatch -c` | no |
| OmniOS | — | `pkg update -n` refreshes the catalogues as it plans | no |
| NetBSD | `pkg_admin audit` | `pkg_admin fetch-pkg-vulnerabilities` | yes, if enabled |
| macOS | read `com.apple.SoftwareUpdate.plist`; `brew outdated` | `brew update`, Homebrew only | **yes, every 6h** (Apple only) |
| TrueNAS CORE | `update.check_available` (server-side) | n/a | n/a |

### Debian, Ubuntu, Raspbian — **verified** on Debian 13

The security classification is in the origin annotation of the `Inst` line, not
anywhere in `apt list --upgradable`:

```
Inst openssl (3.5.7-1~deb13u2 Debian-Security:13/stable-security [amd64])
Inst zlib1g (1:1.3.dfsg+really1.3.1-1+b1 Debian:13.6/stable [amd64])
```

Ubuntu spells it `Ubuntu:24.04/noble-security`, so testing the annotation for
`-security` covers both. **Match inside the parentheses, not the whole line** —
a package whose name contains `security` is otherwise counted as a security
update. The parse is `sub(/^[^(]*\(/, "")` and then the test, which is safe
because a package name cannot contain `(`.

`apt-get --just-print upgrade` works fine unprivileged; only the refresh needs
root. Metadata age comes from `/var/lib/apt/periodic/update-success-stamp` when
it exists (it is written by `unattended-upgrades`, not by apt itself) and
otherwise from the mtime of `/var/lib/apt/lists`.

Not used: `/usr/lib/update-notifier/apt-check`, which prints a tidy
`updates;security` pair but is Ubuntu-only — **verified** absent on Debian 13.

### Fedora — **verified** on Fedora 43 (dnf5)

`dnf5 check-update --security` exits 100 when security updates are pending, 0
when none are, 1 on error — so the exit status is the signal and the output is
only for the detail string. `dnf5 advisory list --available --security` gives
the itemised view.

Verified on the Fedora 43 host: 11 pending rows, 6 of them security, so
`other` is 5. The rows are three columns — `name.arch  version  repo` — which
the `NF==3` filter handles. Notably the four `kernel*` rows appear in
`check-update` but **not** in `--security` there, so a kernel update lands in
`other`.

`dnf-makecache.timer` **is** present on Fedora 43, contrary to what this file
previously guessed, and had last run 2h27m before the check.

Two traps in dating the result, both found on that host:

- `/var/cache/dnf` still exists as an **empty dnf4 leftover** (mtime October
  2025) beside the live `/var/cache/libdnf5`. The cache directories are probed
  libdnf5-first for that reason; the other order dates every Fedora host to
  whenever dnf4 was last used.
- **dnf does not touch the cache directory's mtime when the metadata it fetched
  is unchanged.** The host reported `checked_at` as 344 minutes old immediately
  after a successful check. `checked_at` is therefore `now` whenever this run
  refreshed successfully, and only falls back to the cache mtime when the
  refresh was skipped or failed. The old rule — "the metadata timestamp always
  wins" — was right for apt, whose lists directory mtime does advance on every
  successful update, and wrong here.

### Arch

Arch has no security classification in the repositories, so this needs two
tools and neither is in base:

- `checkupdates` (from `pacman-contrib`) — count of pending updates. Syncs to a
  temporary database rather than `/var/lib/pacman/sync`, so it does not
  interfere with a later `pacman -Syu`, and needs no root.
- `arch-audit` — installed packages with advisories from the Arch Security
  Team's tracker.

Without `arch-audit` the host reports a count with no security figure, which is
the honest reading rather than a zero.

### openSUSE — **verified** on Tumbleweed

On Leap or SLE, `zypper --no-refresh --quiet list-patches --category security`
is the right query. On **Tumbleweed** — which is what is in the fleet — there
are no patches to list, so the check uses `zypper --no-refresh list-updates`
and reports a count only.

The captured host makes the trap concrete. It reports:

```
$ zypper --non-interactive --no-refresh patch-check
0 patches needed (0 security patches)

$ zypper --non-interactive --no-refresh --quiet list-patches --category security
(nothing)
```

while `list-updates` on that same box lists **23 pending updates**, among them
`kernel-default` and `libseccomp2`. Patch metadata is a Leap/SLE concept and
Tumbleweed ships none, so `patch-check` answers 0 because there is nothing to
count — not because the host is current. Believing it would paint the card
green on a machine with a pending kernel update.

This is why the branch is chosen by `ID` from `/etc/os-release`
(`opensuse-tumbleweed`, `opensuse-slowroll`) rather than by whether
`patch-check` produced any output: both a fully-patched Leap host and a badly
out-of-date Tumbleweed host print exactly the same `0 patches needed`.
`tests/run.sh patches-zypper` pins it against the real capture.

Rows are counted with `$1=="v"`, which excludes the `S | Repository | ...`
header and the `---+---------+---` separator; those made the naive count 25.

`--no-refresh` matters on both spellings: without it every invocation hits the
network.

### Alpine

`apk list --upgradable` after `apk update`. Alpine publishes secdb JSON at
`secdb.alpinelinux.org`, but nothing in base consumes it, so there is no
security classification available on the host. Count only.

### Slackware — **verified** on 15.0

slackpkg has no query verb. The list is `upgrade-all` with the upgrade
declined:

```
slackpkg -dialog=off -batch=on -default_answer=n upgrade-all </dev/null
```

Batch mode answers each prompt with `default_answer` instead of reading one,
so the closing `Do you wish to upgrade selected packages (Y/n)?` gets `n` and
nothing is installed. On a never-patched 15.0 host this listed 157 packages,
ended with `Total package(s): 157` and exited 0. The parsed list is checked
against that total; a mismatch keeps the previous result rather than reporting
a wrong count. Exit 20 is slackpkg's "no package found", a real zero.

Using upgrade-all, rather than diffing `pkglist` against `/var/log/packages`
by hand, means the blacklist and repository priority apply exactly as they
would to a real upgrade.

**Security comes from the ChangeLog**, the only place Slackware marks it:
`(* Security fix *)` closes an entry's description. One description can sit
under several package lines (a kernel update is five lines and one
description), so the mark covers the whole group. A pending package counts as
security if any entry for it *newer than the installed build* carries the mark.
The log is newest first, so each name is read until its installed build turns
up. A package from the release media never turns up, and reading stops at
`stable is released!`. `testing/` and `pasture/` entries are ignored.

A package line with no description of its own is grouped with the one below
it. That is right for the kernel. It is occasionally wrong for a bare
`extra/` rebuild listed directly above a security fix, which then counts as
security too. That error goes the safe way.

`slackpkg update` refreshes. With no mirror uncommented in
`/etc/slackpkg/mirrors` it fails, and the host reads as not checked. Without a
downloaded ChangeLog the count is still reported, but security is `null`.

Reboot: Slackware names kernels `vmlinuz-generic-5.15.19`, so the apt branch's
`/boot` comparison would call every host stale. The installed
`kernel-generic`/`kernel-huge` package version is compared with `uname -r`
instead. That can only prove a reboot is needed, so a match stays `null`.

### FreeBSD — **verified** on FreeBSD 15.1 (pkgbase)

The best-behaved platform here: both reads are local, cheap, and fed by jobs
the base system already schedules. netdash reads and schedules nothing.

- `pkg audit` reads `/var/db/pkg/vuln.xml` with **no network** — `-F` is what
  fetches, and running that from a 60s collector would hammer VuXML. Exit 0
  means clean, 1 means vulnerable packages were found.

  It ends with an authoritative summary, and **the package count is the one to
  take**:

  ```
  14 problem(s) in 9 package(s) found.
  ```

  Those were the real figures on the test host. Counting *problems* lets a
  single package swamp the badge: one `chromium-151.0.7922.137_2` there carried
  over 300 CVEs across three advisories, so "14 security" would have been driven
  almost entirely by one browser. Nine is the number of upgrades to perform.
  NetBSD's count is deduplicated by package name for the same reason, so the two
  BSDs mean the same thing.
  `/usr/local/etc/periodic/security/410.pkg-audit` refreshes the database daily
  when `daily_status_security_pkgaudit_enable="YES"` in `periodic.conf`.
- `freebsd-update updatesready` needs **no network** and exits 2 when nothing is
  pending, 0 when fetched updates are ready to install. The fetching is
  `freebsd-update cron`, which is what belongs in nightly cron — its whole
  purpose is a random 1–3600s sleep so a fleet does not stampede the mirror.

**pkgbase changes the picture.** On a host where the base system is itself
packages — `FreeBSD-runtime` and friends, which is what the test host runs —
`freebsd-update` manages nothing, and its `fetch` would pull binary patches for
a base it does not own. So pkgbase is detected with `pkg info -e
FreeBSD-runtime` and the whole freebsd-update branch is skipped, with the
source reported as `pkg-audit-pkgbase` to say so.

**`pkg audit` does not cover base on pkgbase**, though it looks as if it
should. VuXML files base advisories under the names `FreeBSD` and
`FreeBSD-kernel` with versions like `15.1_6`; pkgbase installs
`FreeBSD-runtime-15.1p6` and its kin, which match neither the name nor the
version scheme. Verified on the test host on 2026-11-18: `pkg audit -q
FreeBSD-15.1_5` is flagged, while `FreeBSD-runtime-15.1p4`,
`FreeBSD-kernel-generic-15.1p4` and `FreeBSD-15.1p4` -- all vulnerable to
SA-26:73, fixed in p6 -- pass clean. That same morning p7 shipped for a batch
of advisories VuXML did not list yet, and the dashboard showed nothing.

So on pkgbase the pending base upgrades are the signal, read from `pkg version
-o`, where base packages have origins under `base/`. A `base_release_N`
repository carries only advisories and errata for its release, so an upgrade
there to a release-patch version (`15.1p7`) counts as **one** security item
however many packages it touches, and those packages leave the "other" count.
It is named for what it is, in words:

```
FreeBSD base system missing security updates: 15.1-RELEASE-p6 to 15.1-RELEASE-p7 in 65 packages (bsnmp clibs ... openssl ... ssh ... zfs zoneinfo)
```

The packages are folded into components (`openssl`, not `openssl`,
`openssl-dev` and `openssl-lib32`), which is as much as the host can say about
what the patch contains: the packages do not name the advisories they fix. The
name is also the ack key, and it changes when the patch is installed and
booted, or when a newer one ships. Errata count too, as they do with freebsd-update. Snapshot versions
(`16.snap20261031234729`, from `base_latest` or `base_weekly`) say nothing
about security, so a host tracking them keeps its base packages under "other".

**The freebsd-update branch: detection verified on a real 14.4 host, the
"something is actually pending" path still is not.** `command -v freebsd-update`
and `pkg info -e FreeBSD-runtime` were confirmed against real output on a
traditional-base 14.4 box (14.4 and earlier default to this; pkgbase is
opt-in before 15.0), so the branch is confirmed to fire on real hardware. But
that host had nothing staged (`updatesready` exits 2), which is the common
steady state and exposed a real bug: `SRC`/`DET` were previously set only
*inside* the "something is pending" check, so a clean freebsd-update result
left them at the bare `pkg-audit` default -- identical to freebsd-update never
running at all. Fixed: the source is now recorded as soon as the branch is
entered, same as pkgbase already does unconditionally, so "checked, clean"
and "never checked" are distinguishable again. The "something IS staged"
sub-path (`SEC` incremented, `DET` naming it, the package list enriched with
the running version) remains unverified against a host with a patch actually
staged.

That package-list enrichment exists because `updatesready` only says yes or
no, naming nothing -- so without help the package list stays whatever `pkg
audit` alone found, commonly empty on a base-only host. That is a real gap now
that a pending security item can be acknowledged: an unnamed staged patch is
acknowledged as "one item this check could not name", and two different staged
patches that both leave pkg audit equally quiet are indistinguishable under
that key. So the branch also names the running version in the package list --
`freebsd-update: staged patch beyond 14.4-RELEASE-p7` -- which gives the base
update an ack key of its own, and one that is exactly what changes once *this*
staged patch is installed and the host reboots onto it, so an old ack cannot
silently carry over onto whatever patch comes next.

If neither scheduled job is enabled on a given host, both reads still answer,
just from an ageing database — which is exactly what `checked_at` is for.

**Judge the fetch by stderr, not by exit status.** `pkg audit -F` exits 1 both
when the fetch failed and when it succeeded and found vulnerable packages; on
the test host it exits 1 with nine vulnerable packages and prints *nothing* to
stderr. Since pkg also leaves `vuln.xml`'s mtime untouched when the remote copy
is unchanged, dating the reading to that file alone drifts behind the real
check — the host read 250 minutes old immediately after one, and on a quiet
VuXML week that would cross `patch_stale_hours` and show *unknown* on a host
checking daily. Silence on stderr therefore means the fetch worked and
`checked_at` is now; any output falls back to the mtime, which errs toward
unknown.

### OpenBSD — **verified** on OpenBSD 7.9

The worst-behaved, on three counts:

1. `syspatch -c` **requires root**. The source is explicit that listing
   installed patches (`-l`) and usage are the only actions permitted to an
   unprivileged user.
2. It **fetches the patch index from the mirror on every run** — there is no
   local cache to consult.
3. Nothing runs it for you. `/etc/daily` does not invoke syspatch (checked
   against the current source), so unlike FreeBSD there is no OS-scheduled
   result sitting on disk. netdash's own daily job is the only thing running it.

On the test host, a box with nothing pending:

```
$ doas syspatch -c ; echo "exit=$?"
exit=0
```

No output at all, exit 0. `syspatch -l` on the same host lists 14 installed
patches (`002_smtpd` through `014_expat`), which is what makes that zero
meaningful rather than merely empty: the machinery demonstrably works there and
has applied patches, so "none available" is an all-clear and not a silent
failure to look. Worth remembering as the first diagnostic when an OpenBSD card
reads 0 — `syspatch -l` distinguishes a patched box from a box where syspatch
does nothing, such as one running -current.

That confirms empty output is a genuine all-clear —
but only *together with* the exit status. An unreachable mirror also prints
nothing to stdout, and syspatch(8) exits 0 on success and >0 on error, so the
status is the only thing separating "nothing to patch" from "could not check".
The check tests it and keeps the previous result on failure, letting the badge
age into *unknown* rather than reporting an unreachable box as fully patched.
`tests/run.sh patches-openbsd` pins that; swallowing the status with
`|| true` fails it.

The whole check on that host:

```json
{"security":0,"other":null,"checked_at":1788371193,"source":"syspatch",
 "detail":"packages not checked (PKG_PATH unset)"}
```

Packages are separate and unclassified. `pkg_add -u -n` is the documented dry
run, and it needs **no** `PKG_PATH`: pkg_add(1) states that with neither
`TRUSTED_PKG_PATH` nor `PKG_PATH` defined it falls back to *installpath*, i.e.
`/etc/installurl` — the same source syspatch already uses. An earlier version
gated the count on `PKG_PATH` and so skipped it on every normally configured
host.

It prints its quirks signature whenever it reads the index:

```
$ doas pkg_add -u -n
quirks-7.194 signed on 2026-09-01T16:57:41Z
```

That is the *entire* output on a host with nothing to update, and it is not an
update — counting raw lines reported one phantom pending package. Newer
releases also run quirks itself through the updater at the version it already
has, which is not an update either:

```
$ doas pkg_add -u -n
quirks-7.227 signed on 2026-10-28T17:12:24Z
quirks-7.227->7.227: ok
```

So only upgrade lines (`curl-8.10.1->8.11.0: ok`) are counted, and a
same-version quirks line is dropped; a quirks version change still counts.
Both streams are read and the exit status is checked: a `pkg_add` that fails —
an unreachable mirror prints nothing on stdout — reports `other` as null with
*package check failed* in the detail, rather than a clean zero.

`/etc/installurl` points at the release package set, and OpenBSD's
security-fixed packages are built separately, so set `PKG_PATH` to a
`packages-stable` path in `collector.conf` to have those counted. Without it the
detail line says *release packages only*, since a bare zero would read cleaner
than it is.

### NetBSD — **verified** end to end on NetBSD 11.0

`pkg_admin audit` checks installed packages against the local
`pkg-vulnerabilities` file in pkgdb — cheap, no network. The fetch is
`pkg_admin fetch-pkg-vulnerabilities`, which `/etc/daily` performs when
`fetch_pkg_vulnerabilities=YES` is set in `/etc/daily.conf`.

**On the test host that file did not exist, and nothing was going to create
it.** `/etc/daily.conf` did not set `fetch_pkg_vulnerabilities`, so the daily
fetch was off, and the audit simply failed:

```
$ pkg_admin audit
pkg_admin: Cannot open /usr/pkg/pkgdb/pkg-vulnerabilities: No such file or directory
```

Two consequences, both handled. First, netdash's own daily job runs the fetch
rather than assuming the system did — otherwise this platform would never
report at all. Second, the database's presence is checked *before* the audit
runs: `pkg_admin audit` against a missing file prints that error and exits, and
counting its output gives zero, which is indistinguishable from a host with no
vulnerable packages. A missing database is *unknown*, and the script says which
of the two fixes to apply.

The error string cannot be miscounted, incidentally: the grep looks for
`vulnerability` and the path is `pkg-vulnerabilities`, which does not contain
it.

Once the database was fetched, the audit produced one line per finding:

```
$ pkg_admin audit
Package perl-5.42.3 has a symlink-attack vulnerability, see https://nvd.nist.gov/vuln/detail/CVE-2011-4116
```

and the whole check, run as root on that host:

```json
{"security":1,"other":null,"checked_at":1788368590,"source":"pkg_admin-audit",
 "detail":"base system not checked (NetBSD ships no binary patch mechanism)"}
```

The format is `Package <pkg> has a <type> vulnerability, see <url>`, one line
per *finding* — so a package carrying three advisories contributes three. The
badge counts issues, not packages, which is the right reading for a security
indicator.

Match on `vulnerability` exactly. The tempting leniency — `vulnerabilit`, to
cover a possible plural — matches `pkg-vulnerabilities` in the missing-database
error instead, turning a host with no data into a host with one finding.
`tests/run.sh patches-netbsd` pins both directions against the real captures.

Pending package *updates* need `pkgin` (`pkgin -n upgrade`, root only —
unprivileged it answers *"You don't have enough rights for this operation"*);
with plain `pkg_add` there is nothing built in. **The pkgin parse is half confirmed.** On the test host it returns
`nothing to do.`, which is read as a real `0` — a box with nothing pending must
not look like one nobody could ask. The populated wording is still unverified,
so anything else leaves the count null rather than guessing. That is the designed degradation rather than a wrong number, but it
means NetBSD currently reports security findings and no update count.

That count would come from pkgin's own database, whose age is not reflected in
`checked_at`, so `other` on NetBSD is a softer number than `security` even once
it works. Base system: nothing, as above.

### macOS — **verified** on macOS 26.6.2 (Apple Silicon)

**Do not run `softwareupdate -l` from the collector.** It triggers a full
network scan that takes tens of seconds, and at a 60s cadence the scans overlap.

Read `/Library/Preferences/com.apple.SoftwareUpdate.plist` instead, via
`plutil -convert json -o -` — it is world-readable, so this works from the
launchd job running as your user rather than root. The keys that matter:

| key | use |
|---|---|
| `LastSuccessfulDate` | freshness — this is `checked_at` |
| `AutomaticCheckEnabled` | advisory only — absent on macOS 26 |
| `LastRecommendedUpdatesAvailable` | **do not use** — see below |
| `LastUpdatesAvailable` | **do not use** |

The counts come from `softwareupdate --list --no-scan`, which reads the cache
the system already refreshed and so costs nothing.

**The plist's integer counters are unreliable.** On the macOS 26 test host,
`LastRecommendedUpdatesAvailable` read `1` while every other source said the
machine was fully patched:

```
$ defaults read /Library/Preferences/com.apple.SoftwareUpdate RecommendedUpdates
(
)
$ softwareupdate --list --no-scan
No new software available.
$ softwareupdate --list            # forced fresh scan
No new software available.
$ defaults read /Library/Preferences/com.apple.SoftwareUpdate LastRecommendedUpdatesAvailable
1
```

Note the last two lines: a forced fresh scan did not reset it. Nothing does.
An earlier version of this check trusted that integer and pinned a fully
patched Mac at "1 security" indefinitely.

That is a false *positive*, which is the safer direction to fail — it nags
about a patched machine rather than blessing an unpatched one. It is still
wrong, and a badge that cries wolf is one that gets ignored, which costs the
real alert later.

macOS scans on its own every six hours, so the cache is normally fresher than
a daily job would manage. On the test host `LastSuccessfulDate` was four
minutes old, and `date -j -f "%Y-%m-%d %H:%M:%S %z"` parsed
`2026-09-02 17:04:55 +0000` correctly.

**`AutomaticCheckEnabled` does not exist on macOS 26.** `defaults read` answers
*"The domain/default pair ... does not exist"*. An earlier draft leaned on that
key to detect a Mac that had stopped scanning, which would have been a check
that silently never fired on the newest release in the fleet.

The durable signal is the *age of the last successful scan*. If the system has
not managed one in 24 hours, something is stopping it — whatever the preference
is called on that release — and only then is a `softwareupdate -l` scan worth
its tens of seconds and network round trip. The key is still consulted when
present, but nothing depends on it.

A neglected Mac is therefore caught twice over: the forced rescan tries to fix
it, and if that fails `checked_at` stops advancing and the badge ages into
*unknown* rather than reporting a confident zero.

**Capture both streams.** `softwareupdate` splits its output: only the
`Software Update Tool` banner goes to stdout, while `No new software
available.` — and the update list — arrive on **stderr**. Redirecting stderr to
/dev/null leaves a lone banner, which is neither an all-clear nor a parseable
entry, so every Mac in the fleet read as *unknown*. Found because the check
refused to report a zero it could not justify, which is the guard below working
exactly as intended.

**The prefix is the classification.** From softwareupdate(8): recommended
updates are *"prefixed with a `*` character"*, non-recommended ones *"with a
`-` character"*. An earlier version counted only `*`-prefixed lines, which
hides every non-recommended update and would have pinned `other` at 0 forever.
Entries are counted with `^[*-][[:space:]]`; the `Title:`/`Version:`
continuation lines are tab-indented and cannot be mistaken for entries.

`Recommended: YES` is the security marker on modern releases; older ones tag
the title line `[recommended]` instead, and if neither marker is present the
count falls back to the `*` prefix. Rapid Security Responses appear in the same
list.

**The populated-output parse is still unverified.** Both Macs in the fleet are
fully patched, so no capture of a real pending update exists; only the
all-clear path has been exercised on hardware. The shape above is from
softwareupdate(8) rather than from a host.

Output that is neither the all-clear string nor a single parseable entry is
reported as *unknown*, not zero: both cases count zero entries, so the count
alone cannot tell "nothing pending" from "nothing understood", and only the
explicit `No new software available` string makes zero safe to report.

`--include-config-data` items (XProtect and friends) are deliberately not
reported: macOS installs them silently and never shows them in the Software
Update pane, and reporting something the user cannot act on is noise.

**Homebrew, where it is installed.** openssl, curl and most browsers on a Mac
come from Homebrew, not from softwareupdate, so a Mac Apple calls current can
still be well behind. When `brew` is on the PATH the daily check runs
`brew update --quiet` (skipped under `NETDASH_PATCH_REFRESH="no"`) and then
`brew outdated --quiet`, which lists formulae and casks; casks that update
themselves are left out, as `brew outdated` does without `--greedy`. `source`
becomes `softwareupdate+brew`.

- **Counted into `other`, never `security`, and never named.** Homebrew
  publishes no security classification. `packages` is the security list that
  acknowledgements are made against, so a brew name there would let someone
  silence an unclassified update as though it had been reviewed. `detail` says
  how many of the other updates are Homebrew's.
- **`brew outdated` exits 0 whether or not anything is outdated**; it fails
  only when given package names. So a non-zero exit is an error, and the check
  reports Apple's counts alone with a note rather than a Homebrew zero it
  never established.
- **A failed `brew update` dates the answer by Homebrew's metadata.**
  `checked_at` drops to the mtime of the API cache (`formula.jws.json`), or of
  `FETCH_HEAD` for a git-based install, if that is older than the last
  softwareupdate scan — the same rule as the Linux check, so stale brew counts
  age into *unknown* instead of posing as current.
- **Homebrew refuses to run as root.** Under `sudo brew services start` the
  check is a LaunchDaemon running as root, so brew commands run via
  `sudo -u` as the owner of `brew --prefix` — the account whose taps and cache
  are the real ones. A prefix owned by root is not checked, and `detail` says
  so.

Unverified on hardware so far: the brew half has been run only against mocks.

### TrueNAS CORE — **verified**, and it cannot answer

Polled server-side like every other TrueNAS metric, so there is no collector
involved. `POST /api/v2.0/update/check_available` returns:

```json
{ "status": "AVAILABLE", "version": "13.0-U6.9" }
```

`UNAVAILABLE` means current. This is an OS-image check with no per-package
security classification, and it contacts the update server, so it is polled on
its own slow interval (`patch_poll_seconds`, default hourly) rather than at the
metric poll rate.

On the live CORE 13.0-U6.8 box the call returns **HTTP 500**:

```
Unable to connect to url https://update-master.ixsystems.com/TrueNAS/trains.txt
UpdateNetworkConnectionException
```

`check_available` asks the NAS to fetch iXsystems' train list, so it needs the
NAS to reach the internet and that update server to still be answering — and
CORE is end-of-life. The badge therefore reads *unknown*, which is the correct
outcome: netdash does not know whether the NAS is current, and says so rather
than guessing.

Two things that failure exposed in the poller, both fixed:

- The interval gated on the last *success*, so a box that can never answer was
  retried on every 60-second metric poll instead of hourly — and made the NAS
  attempt an internet round trip each time. It now gates on the last **attempt**.
- The failure was swallowed entirely: no log line anywhere, just a permanently
  unknown badge. It is now reported once, and again only when the error text
  changes, since this runs forever into a journal nothing rotates.

Worth knowing for later: `update.check_available` was **removed in TrueNAS 25.x**
in favour of `update.status`. CORE 13 is unaffected, but this call is the reason
the poller is CORE-specific.

## Reboot required

The one false green the package database cannot see. A Fedora host here
finished `dnf update` with a completely clean database while still running the
old kernel and the old `libbluez` — **both of which had been on its security
list minutes earlier**:

```
$ dnf needs-restarting -r
Core libraries or services have been updated since boot-up:
  * bluez  * bluez-libs  * kernel  * kernel-core  * kernel-modules ...
Reboot is required to fully utilize these updates.
exit=1
```

So `patches` carries `reboot_required`, and the server has a distinct `reboot`
state that ranks below `security` (where there is still work to do) and above
`updates` (where the work is done and only a reboot is outstanding).

| platform | signal | status |
|---|---|---|
| Fedora / RHEL | `dnf needs-restarting -r`, exit 1 | **verified** |
| Debian / Ubuntu / Raspbian | `/run/reboot-required` exists | gated, see below |
| openSUSE | `needs-restarting -r`, exit 1 | **verified present** |
| FreeBSD | `freebsd-version -k` ≠ `uname -r` | unverified |
| Slackware | newest `kernel-generic`/`kernel-huge` package ≠ `uname -r` | true only, never false |
| OmniOS | `beadm list -H`: a BE flagged `R` (next boot) that is not also `N` (running); read fresh by the collector each minute, since illumos cron has no `@reboot` | **verified** with nothing pending |
| Arch, Alpine, MidnightBSD, DragonFly, OpenBSD, NetBSD, macOS | none | always `null` |

`null` means *"this host has no way to answer"* and never *"no reboot needed"*.
Two gates matter:

- On Debian, `/run/reboot-required` is written by **`update-notifier-common`,
  not by apt**. Its absence on a host without that package says nothing, so
  `false` is reported only once the package is confirmed installed.

  **The package differs by distribution, so the gate tests the script.**
  `update-notifier-common` ships it on Ubuntu; on Debian 13 that package no
  longer exists at all — `apt-config-auto-update` replaces only its APT config
  half — and `reboot-notifier` ships the same
  `/usr/share/update-notifier/notify-reboot-required` path instead. Testing for
  the file covers both and survives the next rename.

  Where no such helper is installed, the running kernel is compared against the
  newest one in `/boot`, which needs no package at all:

  ```
  running : 6.12.107+deb13-amd64
  /boot   : 6.12.107+deb13-amd64  6.12.94+deb13-amd64
  ```

  Sorted with `sort -V`, not `sort` — as text `6.12.94` comes after `6.12.107`,
  which would call a freshly booted host stale on every Debian point release.

  That fallback may only ever report **true**. An unchanged kernel says nothing
  about an openssl update wanting its services restarted, so it stays null
  rather than claiming false: a weaker signal must not masquerade as the
  complete one.
- On openSUSE it is **not a zypper subcommand at all**. The
  `zypper-needs-restarting` package ships exactly two files:

  ```
  $ rpm -ql zypper-needs-restarting
  /usr/bin/needs-restarting
  /usr/share/man/man1/needs-restarting.1.gz
  ```

  A standalone dnf compatibility shim. With the package installed,
  `zypper needs-restarting` still answers *"Unknown command"* and exits 2, so
  the original invocation could never have worked. `/usr/bin/needs-restarting`
  is called directly instead, with dnf's `-r` convention. Note the exit code
  that mistake produced was 2, not 1 — the `case` maps only 0 and 1, so it
  reported *null* rather than a false "reboot required". Mapping specific
  statuses rather than testing for non-zero is what made a wrong invocation
  fail safe.

macOS is genuinely not applicable: it installs updates during a reboot rather
than leaving a booted system running stale code.

## Naming the packages

A count alone means going to the box to find out what it is. Each check also
reports the *security-relevant names* — all of them:

| platform | names come from |
|---|---|
| Debian / Ubuntu / Raspbian | the `Inst` lines whose origin is `-security` |
| Fedora | `check-update --security` rows |
| Arch | `arch-audit -u` output |
| FreeBSD | the `<pkg> is vulnerable:` headers |
| NetBSD | `Package <pkg> has a …`, deduplicated |
| OpenBSD | the syspatch names themselves (`014_expat`) |
| macOS | the `* Label:` values |

Alpine and Tumbleweed name nothing, because neither can say which updates are
security ones in the first place.

These names are also the key an acknowledgement is stored against — one row per
package, so acknowledging a months-old `pkg audit` hit on `python312` survives
the rest of the list changing around it (see *Acknowledging a security state* in
the README).

### Why the cap is gone

Until 0.4.1 this list stopped at six names and summarised the rest as
`(+N more)`. The server turned that tail into an ack target of its own, so the
packages past the sixth could only be acknowledged as an anonymous group keyed
on how many of them there were — which asks an admin to sign off on packages
the dashboard cannot show them, and an acknowledgement nobody can inspect is
not a review.

It was also unsound. Which packages landed in the group is *positional*, and
none of these backends sort their output, so the membership shifts while the
count stays put. cerium showed exactly that in a day: `srt-1.5.5` was fixed and
`qt6-webengine` moved up out of the group into the named six. The reverse
slide is the dangerous one — a package sliding *in* while the count lands back
on the same number inherits an ack made about a different set of packages.
That is the landmine `prune()` exists to defuse, reintroduced inside the one
entry nobody could read.

What the cap bought was not worth that, and on inspection it was not buying
much. The justification was that the string rides on *every* sample, once or
twice a minute, forever — true, but only the newest sample's copy was ever
read, by `summarize()` and by `prune()`, both of which start from
`latest_per_host`. On a live 30-host server that was 4.36 MB of a 37.3 MB
database, of which thirty rows mattered.

So the names moved to their own table, `patch_pending`, keyed per host and
rewritten only when the list actually changes — which is once a day, when the
check behind it runs, rather than 2,880 times. `samples.patch_packages` is
vestigial and written NULL; the old copies age out with the window. Uncapping
the list now costs nothing that was not already being paid, and the worst host
in that fleet went from 131 bytes to about 800.

A platform that reports a count and names nothing (openSUSE Leap's
`zypper patch-check`) still cannot be acknowledged package by package — there
is nothing to key on. It reports its count and stays loud.

Names are also stripped of anything outside a safe character set before they
reach the JSON. The payload is assembled by `printf` in shell, so a quote or a
backslash in a package name would produce malformed JSON that the server then
rejects — losing the whole sample, metrics included, over a cosmetic field.

## Payload

Collectors add one optional `patches` object; hosts that have never run a check
simply omit it and read as *unknown*.

```json
"patches": {
  "status":     "ok | security | reboot | updates | unknown",
  "security":   3,
  "other":      41,
  "reboot_required": false,
  "checked_at": 1788300000,
  "source":     "apt",
  "detail":     "",
  "packages":   "openssl-provider-legacy, libssl3t64, openssl",
  "audit":      "ok",
  "checker":    "0.5.1",
  "checker_sha256": "643e7a67…"
}
```

`checker_sha256` is the patch check's hash of its own file, compared by the
server with the builds it ships; the version alone cannot tell two builds of
one release apart. Beside `patches`, each collector sends `patch_schedule`
(true, false, or null when it cannot tell) — whether anything runs the check.
The server reports both as `patches.checker` (`build`: current / other /
unreported; `scheduled`).

`security` is **null**, not 0, on any platform that cannot classify — Alpine,
Arch without `arch-audit`, openSUSE Tumbleweed, TrueNAS. Zero would claim the
host was checked for security updates and found clean; null says nobody looked.
The two render differently, and `tests/run.sh patches-stale` pins the
distinction.

**`audit` says whether the security audit ran**, separately from the count,
because null alone cannot tell "this platform has no classification" from
"the audit failed this time":

| `audit` | meaning | `security` |
|---|---|---|
| `ok` | the audit ran; the count is its answer, zero included | a number |
| `failed` | it did not run or could not be read (pkg audit exiting 70, an unreachable MidnightBSD feed, a failed `dnf check-update --security`) | null |
| `partial` | the package audit failed but a base-system patch was found anyway; the count is a floor | a number |
| `unsupported` | the platform publishes no classification (Alpine, Tumbleweed, IPS, TrueNAS CORE) | null |

A failed audit is never a zero and never green: the BSD check used to swallow
`pkg audit`'s exit status, count zero vulnerable headers and publish
`security: 0`. Exit status is now read on every backend, and a failed audit
reads *audit failed* on the card. It also leaves the last-known package list
and its acknowledgements alone, since it named nothing because it looked at
nothing. A check older than this field sends no `audit`; the server then
reads a numeric count as `ok`, and a null count with nothing else pending as
*security unaudited* rather than *up to date*.

The server reports the three things a reading carries apart, so none of them
has to be inferred from another: `freshness` (`never`, `stale`,
`predates_boot`, `invalidated`, `current`), `audit`, and the verdict `status`, with
`unknown_reason` saying which made it unknown. A reading that is no longer
current keeps what it found as `last_known` (counts, package names, when) —
the card reads *check stale · last 2 security* — but those are history: not
acknowledgeable, not current, and not cleared either.

### What the answer rests on

A check also says what its answer was computed from, so it can stop being
believed the moment that changes rather than at `patch_stale_hours`. All of
these are additive: a check older than them sends none, and the server then
says *not reported* — never *validated*, *current* or *assessed*.

| field | from | meaning |
|---|---|---|
| `assessed_at` | check | when the assessment ran (`checked_at` is when its metadata was last known current, and can be older) |
| `basis_installed`, `basis_index` | check | `path=mtime.size` for the package database and for the indexes read (`-` for an absent path), taken after any refresh and before the assessment |
| `basis_changed` | collector | `""` when every recorded path is as it was, else `installed`, `index` or both |
| `index_refresh`, `feed_refresh` | check | this run's refresh of the package catalogue / the vulnerability feed: `ok`, `failed`, `off` (`NETDASH_PATCH_REFRESH=no`) or `none` (not attempted) |
| `index_refreshed_at`, `feed_refreshed_at` | check | the last refresh *seen to succeed*, carried forward from the previous state file; never a file's mtime |
| `other_basis` | check | what `other` counts: `catalog` (installed older than the repository; installability not assessed) or `solver` (what an upgrade would do) |
| `solver_status`, `solver_upgrades`, `held_back`, `plan_installs`, `plan_removals`, `refreshes` | FreeBSD, DragonFly | `pkg -o REPO_AUTOUPDATE=false upgrade -n` beside the catalogue count; a failed or unreadable dry run is `failed`, never zero |
| `refreshes`, `refresh_names`, `upgrade_names`, `plan_installs`, `plan_removals` | NetBSD | `pkgin -n upgrade`'s plan: same-version refreshes beside the upgrades `other` counts |
| `staged_status`, `staged_paths`, `staged_src`, `staged_config`, `staged_runtime` | FreeBSD, traditional base | what a staged `freebsd-update` touches, from its `INDEX-NEW`; `unreadable` when the stage cannot be found or read, `malformed` when its indexes are not freebsd-update's format |

**A moved basis invalidates the answer.** The collector re-stats the recorded
paths every run. When either has moved, the server reports `freshness:
invalidated` and `unknown_reason: invalidated`; the old counts and names
become `last_known` history, exactly as a stale check's do, and the card reads
*changed since check · last 2 security*. hermes went on listing libcups2t64
and patch as pending security updates for hours after both were installed
(issue #55), and an index refresh can add ordinary updates the same way
(issue #56). An invalidated answer never rewrites the pending list or the
acknowledgements.

The collector then runs the check once in the background with
`NETDASH_PATCH_REFRESH=no` — the indexes on disk, no network — at most once in
ten minutes (`NETDASH_PATCH_REASSESS=no` leaves it to the schedule). That run
dates itself by the later of the cache's mtime and the last refresh it knows
succeeded. A package transaction that lands *during* a check makes the check
publish with its before-fingerprints, so its answer arrives already
invalidated rather than as a current mix of two states. Jails checked from
their host are invalidated the same way but reassessed only by the host's
daily run.

The re-check must outlive the collector. Under systemd the collector is a
oneshot unit, and its exit kills everything left in its cgroup:
ubuntu26dot04server's re-check, started with a bare `&`, was killed on every
attempt, and the card sat on *changed since check* with no reason given. When
`INVOCATION_ID` says it is running under a unit, the collector hands the
re-check to `systemd-run` as the transient unit `netdash-patch-reassess`
(capped at an hour, never started twice); from cron it stays a detached child.
Either way a wrapper records `started how ended exit` in the state file's
`.reassess` companion, and the payload carries the outcome while the answer
is invalidated:

| `reassess` | meaning |
|---|---|
| `running` | started under ten minutes ago, no end recorded yet |
| `ok` | finished with exit 0 — the packages changed again after it |
| `failed` | finished non-zero; `reassess_exit` has the status |
| `unfinished` | started over ten minutes ago and never recorded an end: killed or hung |
| `launch_failed` | `systemd-run` refused or is missing |
| `unavailable` | no patch check found to run |
| `off` | `NETDASH_PATCH_REASSESS=no` |

`reassess_at` is when it started. The server reports it as
`assessment.reassessment` (`state`, `started_at`, `exit`), and the card reads
*changed since check · re-checking* or *· re-check failed*, with the reason in
the tooltip.

**Paths fingerprinted**: apt `/var/lib/dpkg/status` and `/var/lib/apt/lists`
plus sources and preferences; dnf the rpm database and its `-wal` (never
`-shm`, which every query rewrites), and for its indexes a sha256 over each
repository's `repodata/repomd.xml` and the repository, vars, module and
versionlock configuration -- `dnf4-index=` over `/var/cache/dnf`, `dnf5-index=`
over `/var/cache/libdnf5` -- because every dnf query rewrites
`expired_repos.json` and so moves the cache directory itself (a basis from an
older checker naming that directory reads as moved once, and is replaced);
zypper the rpm database (ndb's `Packages.db`, sqlite and its `-wal`, or
Berkeley DB's `Packages`, under `/usr/lib/sysimage/rpm` or `/var/lib/rpm`), and
for its indexes `zypp-index=`, a sha256 over each repository's raw
`repodata/repomd.xml` (rpm-md) or `content` (susetags) and over the
repositories, services, `zypp.conf` and `zypper.conf` (in `/etc` or
`/usr/etc`), locks, vars, vendors, multiversion, systemCheck and installed
products -- because a plain `zypper --no-refresh list-updates` moves
`/var/cache/zypp/raw` itself, and opensuse published every answer already
invalidated. Solv caches and cookies are left out. A basis from an older
checker naming `raw`, `solv` or `repos.d` reads as moved once, and is
replaced. Without a refresh the answer is dated by the newest repository
metadata, not by that directory. A `metadatadir` relocated in `zypp.conf` is
not followed;
pacman `/var/lib/pacman/local` (checkupdates syncs a private copy, so no index);
apk `/lib/apk/db/installed` and its caches; slackpkg `/var/log/packages` and
its ChangeLog and package list; FreeBSD and DragonFly `local.sqlite`,
`/var/db/freebsd-update`, `vuln.xml` and each `repos/*/db` in use; NetBSD the
pkgdb and `pkgin.db`; OpenBSD `/var/db/pkg` and `/var/syspatch`; MidnightBSD
mport's two databases. macOS, illumos and the appliances record none.

The server adds:

- `assessment`: `assessed_at`, `validated` (true / false / null when nothing
  was recorded), `invalidated_by`, and `reassessment` while invalidated.
- `inputs`: per input (`index`, `security_feed`) the refresh result and when
  it was last confirmed current. dragonflybsd6dot4dot0's feed was two hours
  old while its catalogue was 515 (issue #61); one `checked_at` cannot say both.
- `plan`: what `other` counts and the solver's view. freebsd14dot4package
  had 24 older packages and a solver that would upgrade 23, holding
  libdatachannel back (issue #59): the card reads *24 updates (23
  installable)*. NetBSD's refreshes ride here, never in `security`
  (issue #60).
- `staged`: a staged `freebsd-update` by component, and
  `vulnerable_packages` — the security count less the stage. plexserver's
  *17 security* reads *16 security + base stage* (issue #63). Whether a stage
  is applied, stale or a live fix is not decided from its index;
  `reconciled` is always false. Its acknowledgement key carries a digest of
  what the stage would install — `(stage 0a1b2c3d4e5f)`, the first 12 hex of
  a sha256 over its sorted `INDEX-OLD` and `INDEX-NEW`, every field, and
  install's `kerneldone`/`worlddone` markers. The same work refetched keeps
  its name and its ack; changed content, mode, owner, flags, link targets,
  added or removed paths are different work and are asked about again. An
  earlier build named the stage by its directory, which is
  `mktemp -d install.XXXXXX` and is recreated by every `freebsd-update
  fetch`, so on fastfetch the daily check dropped the ack each day
  (`install.ItdY`, then `install.2Ov7`); those acks match nothing now, and
  each such stage is acknowledged once more, since nothing says what an old
  directory held. A stage whose indexes cannot be read (`unreadable`) or are
  not what freebsd-update writes (`malformed`) is counted but not named, so
  it reads as security the check could not name and no ack silences it. A
  pkgbase host with a leftover `freebsd-update` stage says so in its detail
  and does not count it.
- `coverage`: per domain (`packages`, `base`, `kernel`, `firmware`), the
  source's `capability` (`supported`, `partial`, `availability`,
  `unsupported`, `included`, `unknown`), its `method`, and this reading's
  `outcome` (`assessed`, `failed`, `availability_only`, `not_assessed`,
  `via_packages`, or the freshness when not current), plus whether a reboot
  can be determined at all (issue #64). A zero means something only inside a
  domain whose outcome is `assessed`: OpenBSD's syspatch covers base errata,
  never packages; NetBSD's package audit says nothing of base; Homebrew, IPS
  and the appliances report availability, not security. An unrecognised
  source is `unknown` everywhere.

`status` is derived by the *server*, not the collector, because staleness
depends on `patch_stale_hours` from the server config — a collector cannot know
the threshold it will be judged against. Collectors report facts
(`security`, `other`, `checked_at`, `source`) and the server decides.

Patch status deliberately **does not feed the overall host status**. Resource
pressure is live and self-clearing; pending patches sit amber for a week and
train you to ignore amber. It renders as its own badge, and the "needs
attention" count in the header stays a statement about CPU, memory and disk.

## Not a patch check: end of life

A separate question this file does not cover, handled server-side and described
in the README. A host can be fully patched and still be running something
upstream has abandoned — and it cannot tell you that about itself. TrueNAS CORE
is the case that made it obvious: it will never report a pending update again
because there will never be another one, so "0 pending" and "no longer
maintained" are indistinguishable from inside the machine.

The patch badge answers *are there fixes waiting?*; the EOL badge answers *will
there ever be any?*

## Verifying on a real host

Only the Debian path above has been run against real hardware. Everything else
is documentation, and this repository's history is mostly cases where the
documentation and the behaviour disagreed — `df -l` on NetBSD, `vm.uvmexp` on
OpenBSD, BusyBox `df` on Alpine.

`collectors/probe.sh` has a `patch status` section that dumps exactly what these
checks read. Run it on a host before trusting that host's badge:

```sh
sh collectors/probe.sh > probe-$(hostname).txt
```

Captures that disagree with the above belong in `tests/fixtures/` with a note in
its README, and this file should be corrected to match the host rather than the
manual.
