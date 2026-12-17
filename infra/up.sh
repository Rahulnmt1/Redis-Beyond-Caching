#!/usr/bin/env bash
# श्री राधा
# Starts everything the app depends on, in Docker on this Mac, and recreates whatever is missing (for example after
# a Docker Desktop reset). Safe to run at the start of every session.
#   infra/up.sh                Redis Software cluster + database, Redis Insight, Prometheus, node_exporter, Grafana
#   infra/up.sh --no-monitor   cluster + database only
# Needs Docker Desktop running and infra/services.env (owner-only; see infra/services.env.example). Passwords reach
# Docker and the cluster through the environment or stdin: never on a command line, never in a temporary file.
# Then start the app:  npm run dev   (http://localhost:3004)
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source infra/common.sh; load_env; set +a
MONITOR=1; [[ "${1:-}" == --no-monitor ]] && MONITOR=0
docker info >/dev/null 2>&1 || die "Docker is not running: start Docker Desktop first"
umask 022                                             # files copied into containers must be readable there
W="$CACHE_DIR/tmp"; mkdir -p "$W/dashboards"          # work files, none of them secret; overwritten on every run

# bootstrap state of the node: "idle" (no cluster yet), "completed", or empty while the API is still starting
boot_state() {
  local s; s=$(rs_get /v1/bootstrap || true)
  [[ -n "$s" ]] || s=$(RS_LOGIN=0 rs_get /v1/bootstrap || true)
  echo "$s" | py 'print(d["bootstrap_status"]["state"])'
}
wait_http() { for _ in $(seq 1 60); do curl -sf -o /dev/null --max-time 3 "$1" && return 0; sleep 2; done; return 1; }

# ------------------------------------------------------------------ Redis Software: container, cluster, database
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
case $(state "$RS") in
  running) log "$RS: already running" ;;
  stopped) log "$RS: starting"; docker start "$RS" >/dev/null ;;
  gone)    log "$RS: creating from $RS_IMG"
           docker run -d --name "$RS" --hostname redis-enterprise --network "$NET" --network-alias redis-enterprise \
             --cap-add sys_resource -p 127.0.0.1:8443:8443 -p 127.0.0.1:9443:9443 -p "127.0.0.1:$DB_PORT:$DB_PORT" \
             "$RS_IMG" >/dev/null ;;
esac

STATE=""
for _ in $(seq 1 100); do STATE=$(boot_state); [[ -n "$STATE" ]] && break; sleep 3; done
[[ -n "$STATE" ]] || die "the cluster API did not answer in 5 minutes (docker logs $RS)"
if [[ "$STATE" == idle ]]; then
  log "cluster: creating $CLUSTER_NAME"
  BODY=$(python3 - <<'PY'
import json, os
print(json.dumps({"action": "create_cluster", "cluster": {"name": os.environ["CLUSTER_NAME"]},
                  "node": {"paths": {"persistent_path": "/var/opt/redislabs/persist", "ephemeral_path": "/var/opt/redislabs/tmp"}},
                  "credentials": {"username": os.environ["RS_ADMIN_USER"], "password": os.environ["RS_ADMIN_PASSWORD"]}}))
PY
)
  R=$(RS_LOGIN=0 rs_api /v1/bootstrap/create_cluster "$BODY" || true)
  [[ "${R##*$'\n'}" == 200 ]] || die "create_cluster returned HTTP ${R##*$'\n'}: $(echo "$R" | head -c 300)"
fi
for _ in $(seq 1 100); do STATE=$(boot_state); [[ "$STATE" == completed ]] && break; sleep 3; done
[[ "$STATE" == completed ]] || die "cluster bootstrap state is '${STATE:-unknown}', expected 'completed'"

BDBS=""
for _ in $(seq 1 60); do BDBS=$(rs_get /v1/bdbs || true); [[ "$BDBS" == \[* ]] && break; sleep 3; done
[[ "$BDBS" == \[* ]] || die "the cluster API did not list databases (wrong login in infra/services.env?)"
if [[ "$(echo "$BDBS" | py 'print(any(b["name"] == sys.argv[1] for b in d))' "$DB_NAME")" != True ]]; then
  log "database: creating $DB_NAME on port $DB_PORT (Search, JSON, TimeSeries, Bloom)"
  BODY=$(python3 - <<'PY'
import json, os
print(json.dumps({"name": os.environ["DB_NAME"], "type": "redis", "memory_size": int(os.environ["DB_MEMORY_BYTES"]),
                  "port": int(os.environ["DB_PORT"]), "authentication_redis_pass": os.environ["DB_PASSWORD"],
                  "replication": False, "sharding": False, "data_persistence": "disabled",
                  "module_list": [{"module_name": m, "module_args": ""} for m in ("search", "ReJSON", "timeseries", "bf")]}))
PY
)
  R=$(rs_api /v1/bdbs "$BODY" || true)
  [[ "${R##*$'\n'}" == 200 ]] || die "creating the database returned HTTP ${R##*$'\n'}: $(echo "$R" | head -c 300)"
fi
export REDISCLI_AUTH="$DB_PASSWORD"
PONG=""
for _ in $(seq 1 60); do
  PONG=$(docker exec -e REDISCLI_AUTH "$RS" redis-cli -p "$DB_PORT" PING 2>/dev/null | tr -d '\r' || true)
  [[ "$PONG" == PONG ]] && break; sleep 2
done
[[ "$PONG" == PONG ]] || die "database $DB_NAME does not answer PING on port $DB_PORT"
log "database: $DB_NAME answers on localhost:$DB_PORT"

# The dashboard title says exactly what is running; it is read from the cluster, not typed in.
rs_get /v1/nodes > "$W/nodes.json" || die "the cluster API did not list its nodes"
rs_get /v1/bdbs > "$W/bdbs.json" || die "the cluster API did not list its databases"
TITLE=$(python3 - "$W" <<'PY'
import json, os, sys
w = sys.argv[1]
nodes = json.loads(open(f"{w}/nodes.json").read(), strict=False)
b = next(x for x in json.loads(open(f"{w}/bdbs.json").read(), strict=False) if x["name"] == os.environ["DB_NAME"])
n = nodes[0]
tier = "RAM + flash (Flex)" if b.get("bigstore") else "RAM only"
print(f"Redis Software {n['software_version']} (Redis {b['version']}) | default config | "
      f"{len(nodes)} node on Docker Desktop ({n['cores']} vCPU, {n['total_memory'] / 2**30:.1f} GB) x {b['shards_count']} shard, "
      f"{'1 replica' if b['replication'] else 'no replica'}, {tier}, {b['memory_size'] / 2**30:g} GB limit | "
      f"local Mac | Redis Beyond Caching demo")
PY
)
echo "$TITLE" > "$CACHE_DIR/dashboard-title.txt"

if (( MONITOR )); then
  # ---------------------------------------------------------------- node_exporter, Prometheus, Grafana, Redis Insight
  case $(state "$NODEX") in
    running) ;;
    stopped) docker start "$NODEX" >/dev/null ;;
    gone)    log "$NODEX: creating from $NODEX_IMG"
             # no host mounts: CPU, memory, load and disk I/O come from /proc, which is the whole VM's
             docker run -d --name "$NODEX" --network "$NET" --network-alias node-exporter "$NODEX_IMG" >/dev/null ;;
  esac

  if [[ $(state "$PROM") == gone ]]; then
    log "$PROM: creating from $PROM_IMG"
    docker create --name "$PROM" --network "$NET" --network-alias prometheus -p "127.0.0.1:$PROM_PORT:9090" \
      -v beyond-caching-prometheus:/prometheus "$PROM_IMG" \
      --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.retention.time=15d >/dev/null
  fi
  docker cp -q infra/monitor/prometheus.yml "$PROM:/etc/prometheus/prometheus.yml"   # config is copied in, not mounted
  if running "$PROM"; then docker kill -s HUP "$PROM" >/dev/null; else docker start "$PROM" >/dev/null; fi

  if [[ $(state "$GRAF") == gone ]]; then
    log "$GRAF: creating from $GRAF_IMG"
    export GF_SECURITY_ADMIN_PASSWORD="$GRAFANA_ADMIN_PASSWORD"     # -e NAME takes the value from this environment
    docker create --name "$GRAF" --network "$NET" -p "127.0.0.1:$GRAF_PORT:3000" -e GF_SECURITY_ADMIN_PASSWORD \
      -e GF_AUTH_ANONYMOUS_ENABLED=false -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_ANALYTICS_CHECK_FOR_UPDATES=false \
      -v beyond-caching-grafana:/var/lib/grafana "$GRAF_IMG" >/dev/null
  fi
  docker cp -q infra/monitor/grafana/provisioning/. "$GRAF:/etc/grafana/provisioning/"
  docker cp -q "$W/dashboards" "$GRAF:/etc/grafana/"
  running "$GRAF" || docker start "$GRAF" >/dev/null

  case $(state "$RI") in
    running) ;;
    stopped) docker start "$RI" >/dev/null ;;
    gone)    log "$RI: creating from $RI_IMG"
             docker run -d --name "$RI" --network "$NET" -p "127.0.0.1:$RI_PORT:5540" -e RI_ENCRYPTION_KEY \
               -v beyond-caching-redisinsight:/data "$RI_IMG" >/dev/null ;;
  esac

  wait_http "http://127.0.0.1:$PROM_PORT/-/ready" || log "WARN: Prometheus is not ready on :$PROM_PORT (docker logs $PROM)"
  wait_http "http://127.0.0.1:$GRAF_PORT/api/health" || log "WARN: Grafana is not ready on :$GRAF_PORT (docker logs $GRAF)"
  wait_http "http://127.0.0.1:$RI_PORT/api/health/" || log "WARN: Redis Insight is not ready on :$RI_PORT (docker logs $RI)"

  # Dashboard: built from the series Prometheus has scraped from the cluster (both formats), then copied in.
  JOBS=0
  for _ in $(seq 1 30); do
    curl -s --max-time 10 -G "http://127.0.0.1:$PROM_PORT/api/v1/query" \
      --data-urlencode 'query=count by (__name__, job) ({job=~"redis-software|redis-software-v2|node"})' > "$W/names.json" || true
    JOBS=$(py 'print(len({r["metric"].get("job") for r in d["data"]["result"]} & {"redis-software", "redis-software-v2"}))' < "$W/names.json")
    [[ "$JOBS" == 2 ]] && break; sleep 3
  done
  curl -s --max-time 10 "http://127.0.0.1:$PROM_PORT/api/v1/targets/metadata" > "$W/meta.json" || true
  if [[ "$JOBS" == 2 ]]; then
    python3 infra/monitor/grafana_dashboard_rs.py --uid "$DASH_UID" --title "$TITLE" --names "$W/names.json" --meta "$W/meta.json" > "$W/dashboards/$DASH_UID.json"
    docker cp -q "$W/dashboards/$DASH_UID.json" "$GRAF:/etc/grafana/dashboards/$DASH_UID.json"
    log "dashboard '$TITLE': $(py 'print(sum(p["type"] == "row" for p in d["panels"]), "rows,", sum(len(p["panels"]) if p["type"] == "row" else 1 for p in d["panels"]), "panels")' < "$W/dashboards/$DASH_UID.json"); Grafana loads it within 30 s"
  else
    log "WARN: Prometheus has not scraped the cluster yet, dashboard not rebuilt (re-run infra/up.sh)"
  fi

  # Redis Insight: pre-add the database (reached over the Docker network, so the host is the container alias).
  RI_API="http://127.0.0.1:$RI_PORT/api"
  LIST=$(curl -s --max-time 10 "$RI_API/databases" || true)
  if [[ "$LIST" == \[* ]]; then
    if [[ "$(echo "$LIST" | py 'print(any(x.get("host") == "redis-enterprise" and str(x.get("port")) == sys.argv[1] for x in d))' "$DB_PORT")" == True ]]; then
      log "Redis Insight: database entry already present"
    else
      R=$(python3 - <<'PY' | curl -s --max-time 30 -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' --data @- "$RI_API/databases" || true
import json, os
print(json.dumps({"name": f"Redis Software | {os.environ['DB_NAME']} (local Docker)", "host": "redis-enterprise",
                  "port": int(os.environ["DB_PORT"]), "username": os.environ["DB_USER"], "password": os.environ["DB_PASSWORD"]}))
PY
)
      if [[ "${R##*$'\n'}" == 20* ]]; then log "Redis Insight: database entry added"
      else log "Redis Insight: could not add the database (HTTP ${R##*$'\n'}: $(echo "${R%$'\n'*}" | head -c 160)). Accept its first-run terms at http://localhost:$RI_PORT, then re-run infra/up.sh, or add it by hand: host redis-enterprise, port $DB_PORT, user $DB_USER (password in ACCESS.md)"; fi
    fi
  else
    log "Redis Insight: its API did not list databases; add host redis-enterprise, port $DB_PORT, user $DB_USER by hand (password in ACCESS.md)"
  fi
fi

bash infra/write-access.sh
echo
docker ps -a --filter "network=$NET" --format '  {{.Names}}: {{.Status}}'
if (( MONITOR )); then
  curl -s --max-time 10 "http://127.0.0.1:$PROM_PORT/api/v1/targets?state=active" | py '
ts = d["data"]["activeTargets"]
for j in sorted({t["labels"]["job"] for t in ts}):
    mine = [t for t in ts if t["labels"]["job"] == j]
    print("  scrape target " + j + ":", sum(t["health"] == "up" for t in mine), "of", len(mine), "up")'
fi
log "ready. App: npm run dev -> http://localhost:3004. URLs and logins: ACCESS.md"
