# श्री राधा
# Shared by infra/up.sh, infra/down.sh and infra/write-access.sh: names, pinned images, ports and helpers.
# Sourced with "set -a", so everything here is also visible to the Python parts of those scripts.
NET=beyond-caching                                   # Docker network the containers share
RS=Redis-Enterprise;                RS_IMG=redislabs/redis:8.0.20-44.23
RI=redisinsight-beyond-caching;     RI_IMG=redis/redisinsight:3.10.2     # Nov 2026 release; pin releases >= 2 weeks old
PROM=prometheus-beyond-caching;     PROM_IMG=prom/prometheus:v2.54.1
GRAF=grafana-beyond-caching;        GRAF_IMG=grafana/grafana:11.2.0
NODEX=node-exporter-beyond-caching; NODEX_IMG=prom/node-exporter:v1.8.2
VOLUMES="beyond-caching-redisinsight beyond-caching-prometheus beyond-caching-grafana"
CLUSTER_NAME=cluster.local
DB_NAME=beyond-caching; DB_MEMORY_BYTES=1073741824   # 1 GB, 1 shard, no replica, no persistence (demo data reseeds)
API=https://127.0.0.1:9443                           # cluster REST API (self-signed certificate)
RI_PORT=5540; PROM_PORT=9090; GRAF_PORT=3000         # all published on 127.0.0.1 only
DASH_UID=rs-beyond-caching
CACHE_DIR=infra/.cache                               # gitignored: last known cluster facts for ACCESS.md

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
exists() { docker container inspect "$1" >/dev/null 2>&1; }
running() { [[ "$(docker container inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }
state() { if ! exists "$1"; then echo gone; elif running "$1"; then echo running; else echo stopped; fi; }
load_env() {
  [[ -f infra/services.env ]] || die "missing infra/services.env: copy infra/services.env.example and fill it in (or run ./link-secrets.sh)"
  . infra/services.env
}
# py CODE [ARG...]: run a fixed Python snippet on the JSON read from stdin (as d); prints nothing if that fails
py() { python3 -c "import sys, json; d = json.loads(sys.stdin.read(), strict=False); $1" "${@:2}" 2>/dev/null || true; }

# rs_api PATH [JSON_BODY]: call the cluster REST API; prints the reply, then the HTTP status on a last line.
# The call runs inside the container against the API's plain-HTTP listener on the container's own loopback
# (127.0.0.1:8080), so nothing crosses a network and there is no self-signed certificate to trust. The login and
# the body reach curl as config on stdin: never on a command line, never in a file. RS_LOGIN=0 sends no login
# (before a cluster exists there is no user yet).
rs_api() {
  RS_PATH="$1" RS_BODY="${2:-}" RS_LOGIN="${RS_LOGIN:-1}" python3 -c '
import os
e = os.environ
q = lambda s: s.replace("\\", "\\\\").replace("\"", "\\\"")
print("url = \"http://127.0.0.1:8080%s\"" % q(e["RS_PATH"]))
if e["RS_LOGIN"] == "1":
    print("user = \"%s\"" % q(e["RS_ADMIN_USER"] + ":" + e["RS_ADMIN_PASSWORD"]))
if e["RS_BODY"]:
    print("header = \"Content-Type: application/json\"")
    print("data = \"%s\"" % q(e["RS_BODY"]))
' | docker exec -i "$RS" curl -s --max-time 30 -w '\n%{http_code}' -K -
}
rs_get() { local r; r=$(rs_api "$1" || true); [[ "${r##*$'\n'}" == 200 ]] && printf '%s\n' "${r%$'\n'*}"; }   # body only, if HTTP 200
