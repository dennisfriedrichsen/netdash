#!/bin/sh
# Deploy/refresh the netdash server on FreeBSD. Safe to re-run -- that is the
# upgrade path. Mirrors deploy.sh, but FreeBSD has no systemd and its base
# system has no useradd(8), so service management and account creation are
# rc.d/pw(8) here; everything else -- paths chosen, upgrade behaviour,
# ownership -- follows deploy.sh's Linux layout as closely as the platform
# allows.
set -eu
[ "$(id -u)" = "0" ] || { echo "run as root" >&2; exit 1; }
SRC=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

# The interpreter the rc script will actually run, not whatever `python3` is on
# PATH: a box with only a versioned python3.X has no `python3` at all, and is
# fine as long as rc.conf names the one it does have.
#
# Pinning a versioned path is also how this breaks. A pkg upgrade to the next
# Python removes the old binary, the running server carries on from memory,
# and nothing notices until the next restart fails. So a missing pin gets its
# own message: "pkg install python3" is wrong advice when python3 is already
# there and only rc.conf is out of date.
PY=$(sysrc -n netdash_python 2>/dev/null || echo /usr/local/bin/python3)
if [ ! -x "$PY" ]; then
  if [ "$PY" != /usr/local/bin/python3 ] && [ -x /usr/local/bin/python3 ]; then
    echo "rc.conf pins netdash_python=$PY, which no longer exists (removed by a" >&2
    echo "Python upgrade?) -- run: sysrc netdash_python=/usr/local/bin/python3" >&2
  else
    echo "$PY not found -- run: pkg install python3, or sysrc netdash_python=<path>" >&2
  fi
  exit 1
fi

# FreeBSD convention: third-party software and its config live under
# /usr/local (matching where the bsd collector already puts
# collector.conf), and variable data that isn't a package's own state goes
# under /var/db rather than Linux's /var/lib.
APP_DIR=/usr/local/netdash/server
CONF_DIR=/usr/local/etc/netdash
DATA_DIR=/var/db/netdash

pw groupadd netdash 2>/dev/null || true
id -u netdash >/dev/null 2>&1 ||
  pw useradd netdash -g netdash -c "netdash" -d /nonexistent -s /usr/sbin/nologin

install -d -m 755 /usr/local/netdash
rm -rf "$APP_DIR"
install -d -m 755 "$APP_DIR" "$APP_DIR/static"
install -m 644 "$SRC"/*.py "$SRC"/collector-manifest.json "$APP_DIR"/
install -m 644 "$SRC"/static/* "$APP_DIR/static"/
install -d -m 755 "$CONF_DIR"
install -d -o netdash -g netdash -m 750 "$DATA_DIR"

if [ ! -f "$CONF_DIR/server.json" ]; then
  # Same file as the Linux default, with the one path that differs by
  # platform rewritten -- everything else in it is OS-agnostic.
  sed 's#"db_path": "/var/lib/netdash/netdash.db"#"db_path": "/var/db/netdash/netdash.db"#' \
    "$SRC/config.example.json" > "$CONF_DIR/server.json"
  chown root:netdash "$CONF_DIR/server.json"
  chmod 640 "$CONF_DIR/server.json"
  echo "installed $CONF_DIR/server.json"
else
  echo "kept existing $CONF_DIR/server.json"
fi
chown -R netdash:netdash "$DATA_DIR"

install -m 555 "$SRC/netdash.rc" /usr/local/etc/rc.d/netdash
sysrc netdash_enable=YES >/dev/null

# restart, not `onestart`: onestart is a no-op when already running, which
# left the old code loaded in memory on a re-run of this script -- same
# reasoning as deploy.sh's `systemctl restart` over `enable --now`.
service netdash restart
sleep 1
service netdash status || true
