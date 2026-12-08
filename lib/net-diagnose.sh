#!/usr/bin/env bash
# lib/net-diagnose.sh — `vibe netcheck`: why are downloads slow or failing?
#
# Runs the checks an operator would otherwise paste one by one:
#   - the main network interface and its MTU, Docker's MTU;
#   - DNS for the registries and the Debian mirror;
#   - whether ghcr.io and Docker Hub answer;
#   - download speed from THIS SERVER and from INSIDE A CONTAINER
#     (image pulls and builds run in Docker's network, so a fast host with
#     slow containers points at Docker or the firewall, not the internet);
#   - a Tailscale exit node (all traffic through another machine) and the
#     Tailscale serve rules;
#   - the firewall.
# Then says which case it looks like and what to do.
#
# Read-only: changes nothing, and never downloads an image. The
# container test only runs if an image with wget is already on the box.
# Every probe has a hard time limit.
#
# Idempotency: read-only; run it as often as you like.
# Reverse: nothing to reverse.
#
# Tunables (tests): VIBE_NETCHECK_SECS (per download test, 15),
# VIBE_NETCHECK_BYTES (10000000), VIBE_NETCHECK_FAST_URL, VIBE_NETCHECK_DEBIAN_URL.

set -uo pipefail

SECS="${VIBE_NETCHECK_SECS:-15}"
BYTES="${VIBE_NETCHECK_BYTES:-10000000}"
FAST_URL="${VIBE_NETCHECK_FAST_URL:-https://speed.cloudflare.com/__down?bytes=${BYTES}}"
DEB_URL="${VIBE_NETCHECK_DEBIAN_URL:-http://deb.debian.org/debian/dists/bookworm/main/binary-amd64/Packages.xz}"
# Images that are on most appliances and have busybox wget.
PROBE_IMAGES="${VIBE_NETCHECK_IMAGES:-caddy:2-alpine redis:7-alpine}"

declare -a FINDINGS=()
finding() { FINDINGS+=("$1"); }
row() { printf '  %-34s %s\n' "$1" "$2"; }

# speed_text <bytes/sec> → "15.3 MB/s"
speed_text() {
  awk -v b="${1:-0}" 'BEGIN { if (b >= 1e6) printf "%.1f MB/s", b/1e6; else if (b >= 1e3) printf "%.0f KB/s", b/1e3; else printf "%d B/s", b }'
}

# --- interface + MTU ------------------------------------------------------
echo "Network"
iface="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
gw="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')"
if [[ -n "$iface" ]]; then
  mtu="$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || ip link show "$iface" 2>/dev/null | grep -o 'mtu [0-9]*' | awk '{print $2}')"
  row "Main interface" "${iface} via ${gw:-?}, MTU ${mtu:-?}"
  if [[ -n "${mtu:-}" && "$mtu" -lt 1500 ]]; then
    finding "MTU: the main interface uses MTU ${mtu}, below 1500. Docker assumes 1500 unless told otherwise, which can stall downloads inside containers. Fix: put {\"mtu\": ${mtu}} in /etc/docker/daemon.json, then sudo systemctl restart docker"
  fi
else
  row "Main interface" "NO DEFAULT ROUTE"
  finding "ROUTE: this server has no route to the internet. Check the network cable or VM network, then: ip route"
fi
dmtu="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("mtu",""))' /etc/docker/daemon.json 2>/dev/null || true)"
row "Docker MTU" "${dmtu:-default (1500)}"

# --- Tailscale ------------------------------------------------------------
exit_node=""
if command -v tailscale >/dev/null 2>&1; then
  tsjson="$(timeout 10 tailscale status --json 2>/dev/null || true)"
  exit_node="$(python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read() or "{}")
    e = d.get("ExitNodeStatus") or {}
    print(", ".join(e.get("TailscaleIPs") or []) or ("set" if e else ""))
except Exception:
    print("")' <<<"$tsjson" 2>/dev/null)"
  row "Tailscale exit node" "${exit_node:-none}"
  if [[ -n "$exit_node" ]]; then
    finding "EXIT NODE: all of this server's internet traffic goes through another Tailscale machine (${exit_node}). Its connection limits every download here. Fix: sudo tailscale set --exit-node="
  fi
  serve="$(timeout 10 tailscale serve status 2>/dev/null | grep -E '^https?://' | awk '{print $1}' | paste -sd' ' - || true)"
  row "Tailscale serve" "${serve:-none}"
else
  row "Tailscale" "not installed"
fi

# --- firewall ---------------------------------------------------------------
if command -v ufw >/dev/null 2>&1; then
  row "Firewall (ufw)" "$(ufw status 2>/dev/null | head -n1 | sed 's/^Status: //')"
fi

# --- DNS --------------------------------------------------------------------
echo
echo "Name lookups"
dns_bad=0
for h in ghcr.io registry-1.docker.io deb.debian.org; do
  ip="$(timeout 5 getent ahostsv4 "$h" 2>/dev/null | awk 'NR==1{print $1}')"
  if [[ -n "$ip" ]]; then row "$h" "$ip"; else row "$h" "FAILED"; dns_bad=1; fi
done
(( dns_bad )) && finding "DNS: some names do not resolve. Check: resolvectl status. Common fix: set a working DNS server in /etc/netplan/*.yaml, then sudo netplan apply"

# --- registries -------------------------------------------------------------
echo
echo "Registries (a 401 answer is normal: it means the registry is reachable)"
reg_bad=0
for u in https://ghcr.io/v2/ https://registry-1.docker.io/v2/; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$u" 2>/dev/null || true)"
  if [[ "$code" =~ ^(200|401)$ ]]; then row "$u" "answers (${code})"; else row "$u" "NO ANSWER (${code:-000})"; reg_bad=1; fi
done
(( reg_bad )) && finding "REGISTRY: a container registry does not answer. Check an outbound firewall (cloud provider firewall, office router) allows HTTPS (443) out."

# --- download speed -----------------------------------------------------------
echo
echo "Download speed (up to ${SECS}s each)"
host_speed() { curl -s -o /dev/null --max-time "$SECS" -w '%{speed_download}' "$1" 2>/dev/null | awk '{printf "%d", $1}'; }
h_fast="$(host_speed "$FAST_URL")"; h_fast="${h_fast:-0}"
h_deb="$(host_speed "$DEB_URL")";  h_deb="${h_deb:-0}"
row "This server → Cloudflare" "$(speed_text "$h_fast")"
row "This server → deb.debian.org" "$(speed_text "$h_deb")"

c_fast=""; c_img=""
if command -v docker >/dev/null 2>&1 && timeout 10 docker info >/dev/null 2>&1; then
  for img in $PROBE_IMAGES; do
    if docker image inspect "$img" >/dev/null 2>&1; then c_img="$img"; break; fi
  done
  if [[ -n "$c_img" ]]; then
    # Timed INSIDE the container (/proc/uptime, 1/100 s), so container
    # start-up on a slow box does not count against Docker's network.
    # Prints: <bytes> <start> <end>
    got="$(timeout $(( SECS + 30 )) docker run --rm --pull=never --entrypoint sh "$c_img" -c \
            "a=\$(cut -d' ' -f1 /proc/uptime); n=\$(timeout $SECS wget -q -O - '$FAST_URL' 2>/dev/null | wc -c); b=\$(cut -d' ' -f1 /proc/uptime); echo \"\$n \$a \$b\"" \
            2>/dev/null | tail -n1)"
    c_fast="$(awk -v l="$got" 'BEGIN { split(l, f, " "); d = f[3] - f[2]; if (d < 0.05) d = 0.05; printf "%d", f[1] / d }')"
    row "Inside a container → Cloudflare" "$(speed_text "$c_fast")  (using ${c_img})"
  else
    row "Inside a container" "skipped: no local image with wget (${PROBE_IMAGES})"
  fi
else
  row "Inside a container" "skipped: Docker is not answering"
fi

# --- verdict ------------------------------------------------------------------
SLOW=1000000   # 1 MB/s
if (( h_fast < SLOW )) && [[ -z "$exit_node" ]]; then
  finding "SLOW SERVER: this server itself downloads slowly ($(speed_text "$h_fast")). The problem is outside Docker: the server's network, the host or hypervisor, the router or the internet connection."
fi
if (( h_fast >= SLOW )) && (( h_deb > 0 && h_deb < SLOW )); then
  finding "DEBIAN MIRROR: deb.debian.org is slow from here ($(speed_text "$h_deb")) while the rest is fast. Image builds fetch from it. Usually temporary: retry later."
fi
if [[ -n "$c_fast" ]] && (( h_fast >= SLOW )) && (( c_fast * 4 < h_fast )); then
  finding "DOCKER NETWORK: containers download far slower ($(speed_text "$c_fast")) than this server ($(speed_text "$h_fast")). Look at Docker's MTU (above) and the firewall's DOCKER-USER rules: sudo iptables -S DOCKER-USER. Restarting Docker often clears a stuck bridge: sudo systemctl restart docker"
fi

echo
if (( ${#FINDINGS[@]} == 0 )); then
  echo "Result: nothing wrong found. Downloads from this server and from containers look normal."
  echo "If a pull or build still stalls, retry it: a registry hiccup is the usual cause."
  exit 0
fi
echo "Result: ${#FINDINGS[@]} thing(s) to look at:"
for f in "${FINDINGS[@]}"; do
  echo
  printf '  * %s\n' "$f" | fold -s -w 78 | sed '2,$s/^/    /'
done
exit 1
