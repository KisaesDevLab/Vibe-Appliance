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
  menu_data.py core      service, container, state, health, since, detail — one row
                         per core service in docker-compose.yml (plus the tunnel
                         add-on when it is set up). Docker down → state "unknown".
  menu_data.py services  human-readable table of the above (for `vibe services`)
  menu_data.py standby   a few plain lines about Vibe Standby (role, health, last
                         sync, data age). Only named fields; never the confirm
                         phrases or the pairing secrets the status API carries.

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


# ---- core services -------------------------------------------------------

def compose_services(path):
    """(service, container_name) pairs from a compose file, by regex: no
    YAML library on a bare Ubuntu host, and the file layout is ours."""
    try:
        text = open(path, encoding="utf-8").read()
    except OSError:
        return []
    m = re.search(r"^services:\s*\n", text, re.M)
    if not m:
        return []
    body = text[m.end():]
    end = re.search(r"^[A-Za-z]", body, re.M)
    body = body[:end.start()] if end else body
    out = []
    blocks = list(re.finditer(r"^  ([A-Za-z0-9][A-Za-z0-9_.-]*):\s*$", body, re.M))
    for i, b in enumerate(blocks):
        chunk = body[b.end():blocks[i + 1].start() if i + 1 < len(blocks) else len(body)]
        cn = re.search(r"^    container_name:\s*['\"]?([A-Za-z0-9_.-]+)", chunk, re.M)
        out.append((b.group(1), cn.group(1) if cn else "vibe-" + b.group(1)))
    return out


def core_services():
    pairs = compose_services(os.path.join(APPLIANCE_DIR, "docker-compose.yml"))
    tunnel = os.path.join(APPLIANCE_DIR, "infra", "cloudflared.yml")
    env = os.path.join(VIBE_DIR, "env", "appliance.env")
    try:
        tunnel_on = re.search(r"^CLOUDFLARE_TUNNEL_ENABLED=\s*['\"]?true", open(env, encoding="utf-8").read(), re.M | re.I)
    except OSError:
        tunnel_on = None
    if tunnel_on:
        pairs += compose_services(tunnel)
    return pairs


def standby_reason():
    """Why Vibe Standby keeps some services stopped, or '' when it does not."""
    cfg = load_state().get("config") or {}
    if cfg.get("standby_mode") is True:
        return "stopped on purpose: this box is a standby (Vibe Standby)"
    held = os.path.join(os.environ.get("VIBE_STANDBY_DIR", os.path.join(VIBE_DIR, "standby")), "boot-held.json")
    if os.path.exists(held):
        return "stopped on purpose: Vibe Standby is holding the apps at boot"
    return ""


def standby_stops():
    """Core compose services Vibe Standby stops on a standby or during a
    boot hold: everything not in lib/standby-host.sh's CORE_SERVICES (read
    from there, so the two cannot drift). Empty when Standby is not
    holding anything."""
    if not standby_reason():
        return set()
    try:
        text = open(os.path.join(APPLIANCE_DIR, "lib", "standby-host.sh"), encoding="utf-8").read()
        keep = set(re.search(r'^CORE_SERVICES="([^"]*)"', text, re.M).group(1).split())
    except (OSError, AttributeError):
        return set()
    return {svc for svc, _ in core_services()} - keep


def _ago(iso, now):
    """'5 minutes ago' from a Docker timestamp; '' for Docker's zero date."""
    if not iso or iso.startswith("0001-"):
        return ""
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)", iso)
    if not m:
        return ""
    import calendar
    t = calendar.timegm(tuple(int(x) for x in m.groups()) + (0, 0, 0))
    d = max(0, int(now - t))
    for size, word in ((86400, "day"), (3600, "hour"), (60, "minute")):
        if d >= size:
            n = d // size
            return "%d %s%s ago" % (n, word, "" if n == 1 else "s")
    return "just now"


def core():
    import time
    pairs = core_services()
    names = [c for _, c in pairs]
    info = {}
    docker_ok = True
    if names:
        try:
            r = subprocess.run(["docker", "inspect", "--format", "{{json .State}}\t{{.Name}}"] + names,
                               capture_output=True, text=True, timeout=20)
            for line in r.stdout.splitlines():
                st, _, nm = line.partition("\t")
                try:
                    info[nm.lstrip("/")] = json.loads(st)
                except ValueError:
                    pass
            if r.returncode != 0 and not info and "No such object" not in r.stderr:
                docker_ok = False
        except (OSError, subprocess.SubprocessError):
            docker_ok = False
    now = time.time()
    rows = []
    for svc, cname in pairs:
        st = info.get(cname)
        if not docker_ok:
            rows.append((svc, cname, "unknown", "", "", "Docker is not answering: sudo systemctl status docker"))
            continue
        if st is None:
            rows.append((svc, cname, "missing", "", "", "no container; re-run setup to create it"))
            continue
        state = st.get("Status") or "unknown"
        health = ((st.get("Health") or {}).get("Status")) or ""
        if state == "running":
            since = _ago(st.get("StartedAt"), now)
            detail = "" if health in ("", "healthy") else "health check: " + health
        else:
            since = _ago(st.get("FinishedAt"), now) or ("never started" if state == "created" else "")
            detail = (st.get("Error") or "").strip()
            if not detail and st.get("ExitCode") not in (None, 0):
                detail = "exited with code %s" % st.get("ExitCode")
        if state != "running" and svc in standby_stops():
            # Stopped on purpose: on a standby and during a boot hold, Vibe
            # Standby stops Redis and the tunnel connector (it is not live).
            # Not a problem, and not something to start again here.
            state = "standby-stopped"
            detail = standby_reason() or detail
        rows.append((svc, cname, state, health, since, detail))
    return rows


def services_table():
    rows = core()
    w = max([len(r[0]) for r in rows] + [7])
    lines = ["%-*s  %-10s  %-10s  %s" % (w, "Service", "State", "Health", "Since / problem")]
    bad = 0
    for svc, _, state, health, since, detail in rows:
        if state not in ("running", "standby-stopped") or health in ("unhealthy",):
            bad += 1
        tail = since + (("  " + detail) if detail else "")
        lines.append("%-*s  %-10s  %-10s  %s" % (w, svc, state, health or "-", tail))
    lines.append("")
    lines.append("All core services are running." if bad == 0 else
                 "%d core service(s) need attention. Restart one: sudo vibe restart <service>" % bad)
    return "\n".join(lines)


# ---- standby ----------------------------------------------------------------

def standby_lines():
    js = "fetch('http://127.0.0.1:' + (process.env.VIBE_STANDBY_PORT || 4010) + '/api/status')" \
         ".then(r => r.text()).then(t => process.stdout.write(t), e => { console.error(String(e)); process.exit(1); })"
    try:
        r = subprocess.run(["docker", "exec", "vibe-standby", "node", "-e", js],
                           capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return ["Could not ask Vibe Standby: Docker is not answering."]
    if r.returncode != 0:
        return ["Could not ask Vibe Standby (is the vibe-standby container running?).",
                "Check: Core services in this menu, or: sudo docker ps -a --filter name=vibe-standby"]
    try:
        s = json.loads(r.stdout)
    except ValueError:
        return ["Vibe Standby answered, but not with a status this menu understands."]
    roles = {"primary": "the live box (primary)", "standby": "the standby",
             "unpaired": "not paired", "replaced": "replaced (the other box was promoted)"}
    out = ["This box:      %s" % roles.get(s.get("role"), s.get("role") or "unknown"),
           "Health:        %s" % (s.get("health") or "unknown"),
           "Summary:       %s" % (s.get("summary") or "")]
    p = s.get("pairing") or {}
    if isinstance(p, dict) and p.get("mode"):
        out.append("Paired by:     %s" % {"direct": "direct link (LAN or Tailscale)", "bucket": "storage bucket"}.get(p["mode"], p["mode"]))
    ls = s.get("lastSync") or {}
    if isinstance(ls, dict) and ls.get("at"):
        out.append("Last sync:     %s, %s%s" % (ls.get("at"), "OK" if ls.get("ok") else "FAILED",
                                              (" (" + str(ls.get("error")) + ")") if ls.get("error") else ""))
    if s.get("dataAt"):
        age = s.get("dataAgeHours")
        out.append("Data copy:     made %s%s" % (s["dataAt"], (" (%s hours old)" % age) if age is not None else ""))
    if s.get("version"):
        out.append("Service:       Vibe Standby %s" % s["version"])
    out += ["", "Pair, test (drill), promote and switch over from the web console: Standby."]
    return [_clean(x) if x else "" for x in out]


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
    if cmd == "core":
        # "-" for an empty field: bash's `read` with IFS=tab merges empty
        # columns (tab is IFS whitespace), which would shift the rest.
        for r in core():
            print("\t".join(_clean(x) or "-" for x in r))
        return 0
    if cmd == "services":
        print(services_table())
        return 0
    if cmd == "standby":
        print("\n".join(standby_lines()))
        return 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
