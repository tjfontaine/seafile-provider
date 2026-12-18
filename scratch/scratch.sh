#!/bin/bash
# Scratch Seafile for SeafileCore integration tests (127.0.0.1 only, throwaway).
# up: create secrets if missing, start, wait for /api2/ping/. stop: stop, keep data. down: stop and delete the volumes.
# env: prints the variables the integration tests read (SEAFILE_TEST_URL/USER/PASSWORD).
# up --notify: also run the notification server (compose.notification.yaml); remembered until up --no-notify.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
envdir=$HOME/.config/seafile-scratch
envf=$envdir/env
case "${2:-}" in
--notify) mkdir -p "$envdir"; touch "$envdir/notify" ;;
--no-notify) rm -f "$envdir/notify" ;;
esac
files=(-f "$here/compose.yaml")
[ -f "$envdir/notify" ] && files+=(-f "$here/compose.notification.yaml")
dc() { ${DOCKER:-sudo docker} compose --env-file "$envf" "${files[@]}" "$@"; }
rnd() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "${1:-32}"; }
case "${1:-}" in
up)
  if [ ! -f "$envf" ]; then
    mkdir -p "$envdir"; chmod 700 "$envdir"; umask 077
    cat > "$envf" <<EOT
SEAFILE_MYSQL_ROOT_PASSWORD=$(rnd)
SEAFILE_MYSQL_DB_PASSWORD=$(rnd)
SEAFILE_REDIS_PASSWORD=$(rnd)
SEAFILE_JWT_PRIVATE_KEY=$(rnd 40)
SEAFILE_ADMIN_EMAIL=scratch-admin@example.invalid
SEAFILE_ADMIN_PASSWORD=$(rnd)
SCRATCH_PORT=8090
EOT
  fi
  dc up -d --remove-orphans
  . "$envf"
  for _ in $(seq 1 90); do
    if curl -fsS "http://127.0.0.1:$SCRATCH_PORT/api2/ping/" >/dev/null 2>&1; then
      [ -f "$envdir/notify" ] || { echo "scratch seafile up on 127.0.0.1:$SCRATCH_PORT"; exit 0; }
      # with --notify, also wait for the notification server through nginx
      curl -fsS "http://127.0.0.1:$SCRATCH_PORT/notification/ping" 2>/dev/null | grep -q pong &&
        { echo "scratch seafile up on 127.0.0.1:$SCRATCH_PORT (with notification server)"; exit 0; }
    fi
    sleep 5
  done
  echo "scratch seafile did not become ready in 450 s" >&2; exit 1 ;;
stop) dc stop ;;  # keep data and secrets; "up" starts it again
down) dc down -v; rm -f "$envf" ;;
env) . "$envf"; echo "export SEAFILE_TEST_URL=http://127.0.0.1:$SCRATCH_PORT SEAFILE_TEST_USER=$SEAFILE_ADMIN_EMAIL SEAFILE_TEST_PASSWORD=$SEAFILE_ADMIN_PASSWORD"
     [ -f "$envdir/notify" ] && echo "export SEAFILE_TEST_NOTIFICATION=1"; true ;;
logs) dc logs --tail 100 seafile; [ -f "$envdir/notify" ] && dc logs --tail 50 notification-server; true ;;
*) echo "usage: $0 up [--notify|--no-notify]|stop|down|env|logs" >&2; exit 2 ;;
esac
