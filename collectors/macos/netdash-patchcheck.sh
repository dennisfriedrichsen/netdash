#!/bin/sh
# netdash patch check -- macOS.
#
# Runs DAILY and once at every boot, not at collector cadence. Writes a small
# JSON file that netdash-collector reads back and inlines. The boot run matters
# because nothing else updates that file: after a patch-and-reboot the
# dashboard would otherwise keep reporting what was pending beforehand.
# See PATCH-CHECKS.md.
#
#   netdash-patchcheck.sh            # check, write the state file
#   netdash-patchcheck.sh --print    # check, print, write nothing
#
# `softwareupdate -l` is NOT run here by default: it triggers a full network
# scan that takes tens of seconds, and macOS already scans every six hours on
# its own. This reads the result the system cached from that scan.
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

PATH="$PATH:/usr/local/sbin:/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
export LC_ALL=C

CONF="${NETDASH_CONF:-/usr/local/etc/netdash/collector.conf}"
[ -f "$CONF" ] || CONF="/opt/homebrew/etc/netdash/collector.conf"
[ -f "$CONF" ] && . "$CONF"

# Under `brew services` this runs as the user, not root, so the state file goes
# in Homebrew's prefix rather than /var/lib.
if [ -z "${NETDASH_PATCH_STATE:-}" ]; then
  PREFIX=$(brew --prefix 2>/dev/null || echo /usr/local)
  STATE="$PREFIX/var/netdash/patches.json"
else
  STATE="$NETDASH_PATCH_STATE"
fi
REFRESH="${NETDASH_PATCH_REFRESH:-yes}"
NOW=$(date +%s)

SUPLIST=/Library/Preferences/com.apple.SoftwareUpdate

# World-readable, so this works without root. `defaults read` exits non-zero
# for a key that is not present -- which is the normal state for a Mac that has
# never found an update, and on macOS 26 is also the normal state for
# AutomaticCheckEnabled -- so every read is guarded.
sud() { defaults read "$SUPLIST" "$1" 2>/dev/null || true; }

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


# LastSuccessfulDate IS checked_at: the moment the system last completed a scan.
# macOS runs one every six hours on its own, so this is normally minutes to
# hours old, and it stops advancing the moment scanning stops -- which is what
# ages a neglected Mac into "unknown" on the dashboard.
read_su() {
  DATE=$(sud LastSuccessfulDate)
  CHECKED=""
  # `defaults` prints "2026-09-02 17:04:55 +0000"; BSD date parses it back.
  [ -n "$DATE" ] && CHECKED=$(date -j -f "%Y-%m-%d %H:%M:%S %z" "$DATE" +%s 2>/dev/null || true)
}
read_su

# The counts come from softwareupdate itself, NOT from the plist's
# LastUpdatesAvailable / LastRecommendedUpdatesAvailable integers.
#
# Those integers are unreliable. On the macOS 26 test host
# LastRecommendedUpdatesAvailable read 1 while:
#   * RecommendedUpdates was an empty array
#   * softwareupdate --list --no-scan said "No new software available"
#   * softwareupdate --list, a forced fresh scan, said the same
#   * and the integer STILL read 1 afterwards
# Nothing resets it. Trusting it pinned a fully patched Mac at "1 security"
# indefinitely, and a badge that cries wolf is a badge that gets ignored --
# which costs the real alert later.
#
# --no-scan reads the cache the system already refreshed, so this is cheap;
# the forced scan below is the only thing here that touches the network.
#
# 2>&1, not 2>/dev/null: softwareupdate splits its output across both streams.
# Only the "Software Update Tool" banner goes to stdout -- "No new software
# available." arrives on stderr, so discarding it left a lone banner, which is
# precisely the unparseable case. Verified on macOS 26: the check correctly
# refused to report a zero it could not justify, which is how this was found.
su_list() { softwareupdate --list --no-scan 2>&1 || true; }

# Whether to force a scan. `softwareupdate -l` costs tens of seconds and a
# network round trip, so it runs only when there is no usable cached answer.
#
# AutomaticCheckEnabled is checked but NOT relied on: it does not exist at all
# on macOS 26 (verified), where its absence says nothing either way. The
# durable signal is the age of the last successful scan -- if the system has
# not managed one in a day, something is stopping it, whatever the preference
# is called on that release, and this is the one case where the scan earns its
# cost.
AUTO=$(sud AutomaticCheckEnabled)
NEED_SCAN=0
[ "$AUTO" = "0" ] && NEED_SCAN=1
[ -z "$CHECKED" ] && NEED_SCAN=1
[ -n "$CHECKED" ] && [ $(( NOW - CHECKED )) -gt 86400 ] && NEED_SCAN=1

if [ "$NEED_SCAN" -eq 1 ] && [ "$REFRESH" = yes ]; then
  softwareupdate -l >/dev/null 2>&1 || true
  read_su
fi

if [ -z "$CHECKED" ]; then
  echo "netdash-patchcheck: no LastSuccessfulDate; has this Mac ever checked?" >&2
  exit 1
fi

# "Recommended: YES" is the closest thing macOS has to a security
# classification; Rapid Security Responses appear in the same list. Homebrew
# packages are counted further down. --include-config-data items (XProtect
# and friends) are deliberately not reported: macOS installs them silently and
# never shows them in the Software Update pane, and reporting something the
# user cannot act on would be noise.
LIST=$(su_list)
if printf '%s' "$LIST" | grep -q 'No new software available'; then
  SEC=0
  OTH=0
else
  # One line per update, and the PREFIX is the classification --
  # softwareupdate(8): recommended updates are "prefixed with a * character",
  # non-recommended ones "with a - character". Matching only '*' hides every
  # non-recommended update, which would have made `other` permanently 0.
  # Continuation lines (Title:, Version:, ...) are tab-indented, so anchoring
  # on the prefix cannot pick them up.
  TOT=$(printf '%s\n' "$LIST" | grep -c '^[*-][[:space:]]' || true)

  # Modern releases spell it "Recommended: YES"; older ones tag the title line
  # "[recommended]" instead.
  SEC=$(printf '%s\n' "$LIST" | grep -Ec 'Recommended:[[:space:]]*YES|\[recommended\]' || true)
  # Should a release carry neither marker, fall back to the prefix, which is
  # the documented classification. Safe when there are genuinely no recommended
  # updates: nothing is prefixed '*' and the fallback also yields zero.
  if [ "$SEC" -eq 0 ]; then
    SEC=$(printf '%s\n' "$LIST" | grep -c '^\*[[:space:]]' || true)
  fi
  [ "$SEC" -le "$TOT" ] || SEC=$TOT

  # Neither the all-clear string nor a single parseable entry: the output is
  # something this does not understand. Report nothing rather than zero --
  # zero here would paint an unexamined Mac green.
  if [ "$TOT" -eq 0 ]; then
    echo "netdash-patchcheck: could not parse softwareupdate output:" >&2
    printf '%s\n' "$LIST" | sed 's/^/  /' >&2
    exit 1
  fi
  OTH=$(( TOT - SEC )); [ "$OTH" -ge 0 ] || OTH=0
  # "* Label: macOS Sequoia 15.7.1-24G90" -> the label, which is what
  # softwareupdate itself takes on the command line.
  SECPKGS=$(printf '%s\n' "$LIST" | sed -n 's/^\*[[:space:]]*Label:[[:space:]]*//p' | join_names)
fi

DET=""
[ "$AUTO" = "0" ] && DET="automatic update checks are disabled on this Mac"
[ $(( NOW - CHECKED )) -gt 86400 ] && DET="${DET:+$DET; }last successful scan was over a day ago"

# ---- Homebrew ----
# Where Homebrew is installed, its outdated formulae and casks are pending
# updates too -- openssl, curl and every browser cask live there, not in
# softwareupdate. Homebrew publishes no security classification, so they are
# counted into `other` and never named: `packages` is the security list, and
# an acknowledgement against a brew name would be silencing an unclassified
# update as if someone had reviewed it.
SRC=softwareupdate
# NETDASH_BREW names the brew to use; set but empty means there is none. Only
# the tests need it: PATH above already reaches the standard prefixes, so a
# Mac with Homebrew finds the real one even when PATH holds nothing but shims.
if [ "${NETDASH_BREW+set}" = set ]; then
  BREW="$NETDASH_BREW"
else
  BREW=$(command -v brew 2>/dev/null || true)
fi
if [ -n "$BREW" ]; then
  # Homebrew refuses to run as root, and `sudo brew services start` makes this
  # a LaunchDaemon that does exactly that. Run it as whoever owns the prefix --
  # the account that installed it, whose cache and taps are the real ones.
  BREW_USER=""
  BREW_OK=1
  if [ "$(id -u)" -eq 0 ]; then
    BREW_USER=$(stat -f %Su "$("$BREW" --prefix 2>/dev/null)" 2>/dev/null || true)
    case "$BREW_USER" in ""|root) BREW_OK=0 ;; esac
  fi
  # NO_AUTO_UPDATE because the refresh below is the one place that is allowed
  # to reach the network, and it reports whether it worked.
  brew_() {
    if [ -n "$BREW_USER" ]; then
      sudo -u "$BREW_USER" -H env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 "$BREW" "$@"
    else
      env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 "$BREW" "$@"
    fi
  }

  if [ "$BREW_OK" -eq 0 ]; then
    DET="${DET:+$DET; }Homebrew not checked: cannot tell which user owns it"
  else
    BREW_FRESH=0
    if [ "$REFRESH" = yes ]; then
      brew_ update --quiet >/dev/null 2>&1 && BREW_FRESH=1
    fi

    # `brew outdated` exits 0 whether or not anything is outdated (it fails
    # only when given named packages), so a non-zero status is a real error,
    # and empty output from a successful run is a real zero.
    BOUT=""; rc=0
    BOUT=$(brew_ outdated --quiet 2>/dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then
      BN=$(printf '%s\n' "$BOUT" | grep -c . || true)
      OTH=$(( OTH + BN ))
      SRC=softwareupdate+brew
      [ "$BN" -gt 0 ] && DET="${DET:+$DET; }Homebrew: $BN outdated"

      # Without a refresh the list is only as current as Homebrew's metadata,
      # so checked_at must not claim otherwise -- the same rule as the Linux
      # check. The API cache is what `brew update` rewrites; FETCH_HEAD covers
      # a Homebrew installed with HOMEBREW_NO_INSTALL_FROM_API.
      if [ "$BREW_FRESH" -eq 0 ]; then
        BMETA=""
        for f in "$(brew_ --cache 2>/dev/null)/api/formula.jws.json" \
                 "$(brew_ --repository 2>/dev/null)/.git/FETCH_HEAD"; do
          [ -e "$f" ] && BMETA=$(stat -f %m "$f" 2>/dev/null || true)
          [ -n "$BMETA" ] && break
        done
        if [ -n "$BMETA" ]; then
          [ "$BMETA" -lt "$CHECKED" ] && CHECKED=$BMETA
        else
          DET="${DET:+$DET; }Homebrew metadata age unknown"
        fi
        [ "$REFRESH" = yes ] && DET="${DET:+$DET; }brew update failed"
      fi
    else
      DET="${DET:+$DET; }brew outdated failed; Homebrew packages not counted"
    fi
  fi
fi

# macOS installs its updates at reboot rather than leaving a booted system
# running stale code, so there is no equivalent state to report. Emitted as
# null for a consistent payload shape.
#
# audit is always ok here: every path that could not read softwareupdate's
# answer has already exited above, so a count that reaches this line is one.
JSON=$(printf '{"security":%s,"other":%s,"reboot_required":null,"checked_at":%d,"source":"%s","detail":"%s","packages":"%s","audit":"ok","checker":"%s","checker_sha256":"%s"}' \
  "$SEC" "$OTH" "$CHECKED" "$SRC" "$DET" "$SECPKGS" "$NETDASH_VERSION" "$CHECKER_SHA")

if [ "$MODE" = "--print" ]; then printf '%s\n' "$JSON"; exit 0; fi

mkdir -p "$(dirname "$STATE")"
printf '%s\n' "$JSON" > "$STATE.tmp"
mv "$STATE.tmp" "$STATE"
chmod 644 "$STATE"
