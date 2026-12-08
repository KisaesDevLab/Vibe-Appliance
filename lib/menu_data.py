#!/usr/bin/env python3
"""lib/menu_data.py — read-only data for the text menu (lib/menu.sh) and
`vibe apps`.

Manifest-driven (CLAUDE.md rule 3): the app list is every manifest in
console/manifests that this appliance installs itself. Units another
orchestrator owns (runtime other than "appliance", e.g. "sentinel") and
the "_appliance" settings manifest are left out, since `vibe enable`
does not manage them.

Never writes anything. Output is tab-separated, one row per line, so the
bash side can `IFS=$'\\t' read` it without jq (not installed on Ubuntu).

Usage:
  menu_data.py apps      slug, name, enabled (yes/no), status, update (yes/no),
                         single sign-on (yes/no), services
  menu_data.py summary   host, build, mode, enabled count, running count, standby (yes/no)
  menu_data.py table     human-readable table of apps (for `vibe apps`)

Paths come from VIBE_DIR / APPLIANCE_DIR (defaults /opt/vibe and
/opt/vibe/appliance), so tests point them at a fixture.
"""

import json
import os
import re
import socket
import subprocess
import sys

VIBE_DIR = os.environ.get("VIBE_DIR", "/opt/vibe")
APPLIANCE_DIR = os.environ.get("APPLIANCE_DIR", os.path.join(VIBE_DIR, "appliance"))
STATE = os.environ.get("VIBE_STATE_FILE", os.path.join(VIBE_DIR, "state.json"))
MANIFESTS = os.path.join(APPLIANCE_DIR, "console", "manifests")


def _clean(v):
    # Tabs and newlines would break the row format; manifests never need them.
    return re.sub(r"[\t\r\n]+", " ", str(v if v is not None else "")).strip()


def load_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            s = json.load(f)
        return s if isinstance(s, dict) else {}
    except (OSError, ValueError):
        return {}


def overlay_services(slug):
    """Service names in apps/<slug>.yml (two-space keys under services:)."""
    path = os.path.join(APPLIANCE_DIR, "apps", slug + ".yml")
    try:
        text = open(path, encoding="utf-8").read()
    except OSError:
        return []
    m = re.search(r"^services:\s*\n((?:[ \t#].*\n?|\n)*)", text, re.M)
    if not m:
        return []
    return re.findall(r"^  ([A-Za-z0-9][A-Za-z0-9_.-]*):\s*$", m.group(1), re.M)


def apps():
    state = load_state()
    sapps = state.get("apps") or {}
    rows = []
    try:
        names = sorted(os.listdir(MANIFESTS))
    except OSError:
        names = []
    for fname in names:
        if not fname.endswith(".json") or fname.startswith("_"):
            continue
        try:
            with open(os.path.join(MANIFESTS, fname), encoding="utf-8") as f:
                m = json.load(f)
        except (OSError, ValueError):
            continue
        if (m.get("runtime") or "appliance") != "appliance":
            continue
        slug = m.get("slug") or fname[:-5]
        e = sapps.get(slug) or {}
        enabled = bool(e.get("enabled"))
        status = e.get("status") or ("stopped" if enabled else "off")
        if not enabled and status in ("stopped", "disabled", "not-installed"):
            status = "off"
        rows.append({
            "slug": slug,
            "name": m.get("displayName") or slug,
            "enabled": enabled,
            "status": status,
            "update": bool(e.get("update_available")),
            "services": overlay_services(slug),
            "sso": bool((m.get("sso") or {}).get("capable")),
        })
    rows.sort(key=lambda r: r["name"].lower())
    return rows


def build():
    try:
        sha = subprocess.run(["git", "-C", APPLIANCE_DIR, "rev-parse", "--short", "HEAD"],
                             capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        sha = ""
    version = ""
    try:
        with open(os.path.join(APPLIANCE_DIR, "console", "package.json"), encoding="utf-8") as f:
            version = json.load(f).get("version") or ""
    except (OSError, ValueError):
        pass
    if version and sha:
        return "v%s (%s)" % (version, sha)
    return ("v" + version) if version else (sha or "unknown")


def summary():
    state = load_state()
    cfg = state.get("config") or {}
    rows = apps()
    enabled = [r for r in rows if r["enabled"]]
    running = [r for r in enabled if r["status"] == "running"]
    return {
        "host": socket.gethostname(),
        "build": build(),
        "mode": cfg.get("mode") or "unknown",
        "enabled": len(enabled),
        "running": len(running),
        "standby": cfg.get("standby_mode") is True,
    }


def main(argv):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(newline="\n")
    cmd = argv[0] if argv else ""
    if cmd == "apps":
        for r in apps():
            print("\t".join([_clean(r["slug"]), _clean(r["name"]),
                             "yes" if r["enabled"] else "no", _clean(r["status"]),
                             "yes" if r["update"] else "no", "yes" if r["sso"] else "no",
                             " ".join(r["services"])]))
        return 0
    if cmd == "summary":
        s = summary()
        print("\t".join([_clean(s["host"]), _clean(s["build"]), _clean(s["mode"]),
                         str(s["enabled"]), str(s["running"]), "yes" if s["standby"] else "no"]))
        return 0
    if cmd == "table":
        rows = apps()
        w = max([len(r["name"]) for r in rows] + [3])
        print("%-*s  %-22s  %-10s  %s" % (w, "App", "Name for commands", "Status", "Update"))
        for r in rows:
            print("%-*s  %-22s  %-10s  %s" % (w, r["name"], r["slug"], r["status"],
                                             "available" if r["update"] else ""))
        s = summary()
        print("\n%d of %d turned-on apps running.  Build %s." % (s["running"], s["enabled"], s["build"]))
        return 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
