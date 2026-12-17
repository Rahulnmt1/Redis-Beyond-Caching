#!/usr/bin/env bash
# श्री राधा
# Stops the containers that infra/up.sh starts, or removes them completely.
#   infra/down.sh              stop them; the cluster, data and settings are kept (infra/up.sh starts them again)
#   infra/down.sh --teardown   remove the containers, their volumes and the network. infra/up.sh recreates them and
#                              the app reseeds its demo data. Images are kept, so a rebuild needs no download.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source infra/common.sh; set +a
docker info >/dev/null 2>&1 || die "Docker is not running"
ALL="$GRAF $PROM $NODEX $RI $RS"
if [[ "${1:-}" == --teardown ]]; then
  for c in $ALL; do if exists "$c"; then docker rm -f -v "$c" >/dev/null; log "removed $c"; fi; done
  for v in $VOLUMES; do if docker volume rm "$v" >/dev/null 2>&1; then log "removed volume $v"; fi; done
  if docker network rm "$NET" >/dev/null 2>&1; then log "removed network $NET"; fi
else
  for c in $ALL; do if running "$c"; then docker stop "$c" >/dev/null; log "stopped $c"; fi; done
fi
if [[ -f infra/services.env ]]; then bash infra/write-access.sh; fi
