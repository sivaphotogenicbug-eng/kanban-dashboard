#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Blue-green deployment of kanban-dashboard on a single Docker host (EC2).
#
#   Internet :80 ──► kanban-proxy (nginx) ──► kanban-blue  :3000   (live)
#                                        └─► kanban-green :3000   (next)
#
# Commands (called by the Jenkinsfile, also usable by hand):
#   bluegreen.sh deploy <image-repo> <tag>  pull tag, start it as the idle colour,
#                                           wait for HEALTHCHECK, then switch the
#                                           proxy to it. Old colour keeps running.
#   bluegreen.sh verify <expected-tag>      check live traffic is served by
#                                           <expected-tag> and container is healthy
#   bluegreen.sh finalize                   stop + remove the old colour
#   bluegreen.sh rollback                   switch proxy back to the old colour and
#                                           remove the failed new one
#   bluegreen.sh status                     show what is running
# -----------------------------------------------------------------------------
set -Eeuo pipefail

APP=kanban
NET=kanban-net
APP_PORT=3000
STATE_DIR=${STATE_DIR:-/opt/kanban}
PROXY_DIR=$STATE_DIR/proxy
PROXY_NAME=$APP-proxy
PROXY_IMAGE=${PROXY_IMAGE:-nginxinc/nginx-unprivileged:stable-alpine}
PUBLIC_PORT=${PUBLIC_PORT:-80}

# Resource limits (see README "Resource limits" for the reasoning)
APP_MEMORY=${APP_MEMORY:-128m}
APP_CPUS=${APP_CPUS:-0.25}
PROXY_MEMORY=${PROXY_MEMORY:-64m}
PROXY_CPUS=${PROXY_CPUS:-0.25}

HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-60}   # seconds to wait for a new container
DRAIN_SECONDS=${DRAIN_SECONDS:-5}      # let in-flight requests finish on old colour

log() { echo "[bluegreen] $*"; }
die() { echo "[bluegreen] ERROR: $*" >&2; exit 1; }

other()       { [[ $1 == blue ]] && echo green || echo blue; }
get_state()   { cat "$STATE_DIR/$1" 2>/dev/null || true; }
set_state()   { echo "$2" > "$STATE_DIR/$1"; }
is_running()  { [[ -n $1 && "$(docker inspect -f '{{.State.Running}}' "$APP-$1" 2>/dev/null)" == true ]]; }

wait_healthy() {   # $1 = container name
  local name=$1 status i
  for ((i = 0; i < HEALTH_TIMEOUT; i += 2)); do
    status=$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$name" 2>/dev/null || echo missing/)
    case $status in
      running/healthy)   log "$name is healthy"; return 0 ;;
      running/unhealthy) log "$name reported UNHEALTHY"; return 1 ;;
      exited/*|dead/*|missing/*) log "$name is not running ($status)"; return 1 ;;
    esac
    sleep 2
  done
  log "$name not healthy after ${HEALTH_TIMEOUT}s (last: $status)"
  return 1
}

write_proxy_conf() {   # $1 = colour to send traffic to
  cat > "$PROXY_DIR/default.conf" <<EOF
# Managed by deploy/bluegreen.sh - do not edit by hand.
# Live colour: $1
upstream kanban_live { server $APP-$1:$APP_PORT; }

server {
    listen 8080;
    server_tokens off;

    location = /proxy-health { access_log off; default_type text/plain; return 200 "ok\n"; }

    location / {
        proxy_pass http://kanban_live;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        add_header X-Served-By "$1" always;
    }
}
EOF
}

reload_proxy() {
  if [[ "$(docker inspect -f '{{.State.Running}}' "$PROXY_NAME" 2>/dev/null)" == true ]]; then
    docker exec "$PROXY_NAME" nginx -t -q || return 1
    docker exec "$PROXY_NAME" nginx -s reload || return 1   # graceful: old workers finish in-flight requests
    log "proxy reloaded"
  else
    log "starting proxy on host port $PUBLIC_PORT"
    docker rm -f "$PROXY_NAME" >/dev/null 2>&1 || true
    docker run -d --name "$PROXY_NAME" --network "$NET" --restart unless-stopped \
      -p "$PUBLIC_PORT:8080" \
      -v "$PROXY_DIR:/etc/nginx/conf.d:ro" \
      --memory "$PROXY_MEMORY" --memory-swap "$PROXY_MEMORY" --cpus "$PROXY_CPUS" \
      --read-only --tmpfs /tmp:size=16m --cap-drop ALL --security-opt no-new-privileges \
      --health-cmd 'wget -qO- http://127.0.0.1:8080/proxy-health || exit 1' \
      --health-interval 10s --health-retries 3 \
      --log-opt max-size=10m --log-opt max-file=3 \
      --label app=$APP --label role=proxy \
      "$PROXY_IMAGE" >/dev/null || return 1
    wait_healthy "$PROXY_NAME" || return 1
  fi
}

cmd_deploy() {
  local repo=${1:?image repo required} tag=${2:?tag required}
  local image="$repo:$tag" cur new got

  mkdir -p "$PROXY_DIR"
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null

  # Always deploy exactly what is in the registry, not a local leftover
  docker image rm "$image" >/dev/null 2>&1 || true
  log "pulling $image"
  docker pull -q "$image"

  cur=$(get_state active)
  is_running "$cur" || cur=""
  if [[ -n $cur ]]; then new=$(other "$cur"); else new=blue; fi
  log "live colour: ${cur:-none} -> deploying $tag as $new"

  docker rm -f "$APP-$new" >/dev/null 2>&1 || true
  docker run -d --name "$APP-$new" --network "$NET" --restart unless-stopped \
    --memory "$APP_MEMORY" --memory-swap "$APP_MEMORY" --cpus "$APP_CPUS" --pids-limit 100 \
    --read-only --tmpfs /tmp:size=16m --cap-drop ALL --security-opt no-new-privileges \
    --log-opt max-size=10m --log-opt max-file=3 \
    --label app=$APP --label color="$new" --label version="$tag" \
    "$image" >/dev/null

  # 1) Docker HEALTHCHECK must pass  2) container must serve the version we built
  if ! wait_healthy "$APP-$new"; then
    log "--- last logs of $APP-$new ---"; docker logs --tail 50 "$APP-$new" 2>&1 || true
    docker rm -f "$APP-$new" >/dev/null
    die "new container failed its health check; live traffic untouched (${cur:-none})"
  fi
  got=$(docker exec "$APP-$new" wget -qO- "http://127.0.0.1:$APP_PORT/version.txt" | tr -d '[:space:]') || got=""
  if [[ $got != "$tag" ]]; then
    docker rm -f "$APP-$new" >/dev/null
    die "new container reports version '$got', expected '$tag'; live traffic untouched"
  fi

  # 3) Switch traffic. If the proxy rejects the config, put the old colour back.
  write_proxy_conf "$new"
  if ! reload_proxy; then
    [[ -n $cur ]] && { write_proxy_conf "$cur"; reload_proxy || true; }
    docker rm -f "$APP-$new" >/dev/null
    die "proxy switch failed; restored ${cur:-none}"
  fi

  set_state previous "$cur"
  set_state active "$new"
  echo "$(date -Is) $new $image" >> "$STATE_DIR/history"
  log "traffic now on $new ($image); old colour '${cur:-none}' still running until finalize"
}

cmd_verify() {
  local expected=${1:?expected tag required} live body i status
  live=$(get_state active)
  [[ -n $live ]] || die "no active deployment"

  status=$(docker inspect -f '{{.State.Status}}/{{.State.Health.Status}}' "$APP-$live" 2>/dev/null || echo missing)
  log "docker: $APP-$live is $status"
  [[ $status == running/healthy ]] || die "container $APP-$live is not running/healthy"

  for i in {1..10}; do
    body=$(curl -fsS -m 5 "http://127.0.0.1:$PUBLIC_PORT/version.txt" 2>/dev/null | tr -d '[:space:]') || body=""
    [[ $body == "$expected" ]] && break
    sleep 2
  done
  log "public endpoint reports version '$body' (expected '$expected')"
  [[ $body == "$expected" ]] || die "live version mismatch"

  curl -fsS -m 5 "http://127.0.0.1:$PUBLIC_PORT/" | grep -q 'id="root"' \
    || die "home page did not return the app shell"
  log "home page OK - deployment verified"
}

cmd_finalize() {
  local prev
  prev=$(get_state previous)
  if [[ -n $prev ]] && docker inspect "$APP-$prev" >/dev/null 2>&1; then
    log "draining $APP-$prev for ${DRAIN_SECONDS}s, then removing it"
    sleep "$DRAIN_SECONDS"
    docker stop -t 10 "$APP-$prev" >/dev/null && docker rm "$APP-$prev" >/dev/null
  fi
  set_state previous ""
  log "finalized; live colour: $(get_state active)"
}

cmd_rollback() {
  local cur prev
  cur=$(get_state active); prev=$(get_state previous)
  if [[ -z $prev ]] || ! is_running "$prev"; then
    log "nothing to roll back to (traffic was never switched, or no previous colour); live: ${cur:-none}"
    return 0
  fi
  log "rolling back: $cur -> $prev"
  write_proxy_conf "$prev"
  reload_proxy
  # Let requests already in flight to the failed colour finish before removing it
  # (removing it immediately makes those requests fail with 502 Bad Gateway).
  log "draining $APP-$cur for ${DRAIN_SECONDS}s before removing it"
  sleep "$DRAIN_SECONDS"
  docker logs --tail 30 "$APP-$cur" > "$STATE_DIR/failed-$cur-$(date +%s).log" 2>&1 || true
  docker rm -f "$APP-$cur" >/dev/null 2>&1 || true
  set_state active "$prev"
  set_state previous ""
  echo "$(date -Is) ROLLBACK to $prev" >> "$STATE_DIR/history"
  log "rolled back; live colour: $prev ($(docker inspect -f '{{index .Config.Labels "version"}}' "$APP-$prev"))"
}

cmd_status() {
  echo "active:   $(get_state active)"
  echo "previous: $(get_state previous)"
  docker ps -a --filter "label=app=$APP" \
    --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
  echo "--- recent history ---"; tail -n 5 "$STATE_DIR/history" 2>/dev/null || true
}

case ${1:-} in
  deploy)   shift; cmd_deploy "$@" ;;
  verify)   shift; cmd_verify "$@" ;;
  finalize) cmd_finalize ;;
  rollback) cmd_rollback ;;
  status)   cmd_status ;;
  *) sed -n '2,20p' "$0"; exit 1 ;;
esac
