"""Which collector and patch-check builds this server ships, by content.

The version string is not enough to say a host runs the current code: every
build of a release carries the same NETDASH_VERSION, and two hosts on "0.5.1"
were found running a patch check that still had a bug fixed months earlier on
main (issue #53). So each script's sha256 is recorded here, in a file that
deploys with the server, and a host's reported checker hash is compared with
it. tests/run.sh fails when the file no longer matches the scripts.

    python3 server/manifest.py --write     # after changing a collector
"""

import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PATH = os.path.join(HERE, "collector-manifest.json")
PLATFORMS = ("bsd", "linux", "macos", "illumos")


def build(root=None):
    """{"patchcheck": {platform: sha256}, "collector": {...}} from the scripts."""
    root = root or os.path.join(HERE, "..", "collectors")
    out = {"patchcheck": {}, "collector": {}}
    for plat in PLATFORMS:
        for kind in out:
            f = os.path.join(root, plat, "netdash-%s.sh" % kind)
            if os.path.exists(f):
                with open(f, "rb") as fh:
                    out[kind][plat] = hashlib.sha256(fh.read()).hexdigest()
    return out


_CACHE = None


def load():
    """The shipped manifest, or an empty one when it is missing or unreadable:
    then every build reads as unverified rather than wrong."""
    global _CACHE
    if _CACHE is None:
        try:
            with open(PATH) as f:
                _CACHE = json.load(f)
        except (OSError, ValueError):
            _CACHE = {}
    return _CACHE


def checker_build(sha):
    """current: one of this server's patch-check builds. other: a different
    build (an older release, or a hand-edited copy). unreported: the check
    predates reporting its hash, or could not compute one. unverified: this
    server has no manifest to compare with."""
    if not sha:
        return "unreported"
    known = (load().get("patchcheck") or {}).values()
    if not known:
        return "unverified"
    return "current" if sha in known else "other"


if __name__ == "__main__":
    data = build()
    if "--write" in sys.argv:
        with open(PATH, "w") as f:
            json.dump(data, f, indent=2, sort_keys=True)
            f.write("\n")
        print("wrote %s" % PATH)
    else:
        print(json.dumps(data, indent=2, sort_keys=True))
