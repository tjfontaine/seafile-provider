#!/bin/bash
# Scratch Seafile for SeafileCore integration tests (127.0.0.1 only, throwaway).
# up: create secrets if missing, start, wait for /api2/ping/. stop: stop, keep data. down: stop and delete the volumes.
# env: prints the variables the integration tests read (SEAFILE_TEST_URL/USER/PASSWORD).
# Options to up (each remembered until its opposite is given):
#   --notify / --no-notify      also run the notification server (compose.notification.yaml)
#   --fork / --stock            the server forks this client is built for (compose.fork.yaml, fork/Dockerfile),
#                               as a separate instance (own volumes and secrets, port 8092); stop/down/env/logs
#                               act on whichever is selected
#   --fork-tag <tag>            with --fork: build the fork at <tag> from fork/pins/<tag>.env ("default" = 0010);
#                               remembered, one image per tag
#   --throttle / --no-throttle  limit uploads to SCRATCH_UPLOAD_KBPS KB/s (default 256) so one stays in
#                               flight long enough to cancel (compose.throttle.yaml); remembered per instance,
#                               so it applies to the stock or fork instance selected with it
# env with --fork also exports SEAFILE_TEST_EXPECTED_FILE_ID=1 (the fork has the expected_file_id extension).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
envdir=$HOME/.config/seafile-scratch
cmd=${1:-}; [ $# -gt 0 ] && shift
throttle=  # on/off from this command line, applied once the instance is known
while [ $# -gt 0 ]; do
  opt=$1; shift
  case "$opt" in
  --fork-tag) mkdir -p "$envdir"; t=${1:?--fork-tag needs a tag}; shift
    if [ "$t" = default ]; then rm -f "$envdir/fork-tag"
    else [ -f "$here/fork/pins/$t.env" ] || { echo "no pins for $t in fork/pins" >&2; exit 2; }; echo "$t" > "$envdir/fork-tag"; fi ;;
  --notify|--fork) mkdir -p "$envdir"; touch "$envdir/${opt#--}" ;;
  --throttle) throttle=on ;;
  --no-notify) rm -f "$envdir/notify" ;;
  --stock) rm -f "$envdir/fork" ;;
  --no-throttle) throttle=off ;;
  *) echo "unknown option $opt" >&2; exit 2 ;;
  esac
done
files=(-f "$here/compose.yaml")
pins=()
if [ -f "$envdir/fork" ]; then
  envf=$envdir/fork.env; port=8092; project=(-p seafile-scratch-fork)
  files+=(-f "$here/compose.fork.yaml")
  # the tag's pins as a second env file (sudo does not pass the shell's environment to compose)
  [ -f "$envdir/fork-tag" ] && pins=(--env-file "$here/fork/pins/$(cat "$envdir/fork-tag").env")
else
  envf=$envdir/env; port=8090; project=()
fi
# the throttle flag is per instance (throttle-stock, throttle-fork); an older shared "throttle" applied
# to both, so it becomes both
if [ -f "$envdir/fork" ]; then tflag=$envdir/throttle-fork; else tflag=$envdir/throttle-stock; fi
if [ -f "$envdir/throttle" ]; then touch "$envdir/throttle-stock" "$envdir/throttle-fork"; rm -f "$envdir/throttle"; fi
case "$throttle" in on) mkdir -p "$envdir"; touch "$tflag" ;; off) rm -f "$tflag" ;; esac
[ -f "$envdir/notify" ] && files+=(-f "$here/compose.notification.yaml")
[ -f "$tflag" ] && files+=(-f "$here/compose.throttle.yaml")
dc() { ${DOCKER:-sudo docker} compose ${project[@]+"${project[@]}"} --env-file "$envf" ${pins[@]+"${pins[@]}"} "${files[@]}" "$@"; }
rnd() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "${1:-32}"; }
case "$cmd" in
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
SCRATCH_PORT=$port
EOT
  fi
  [ -f "$envdir/fork" ] && dc build seafile  # first time: builds the fork fileserver and overlay (a few minutes)
  dc up -d --remove-orphans
  . "$envf"
  if [ -f "$tflag" ]; then
    SCRATCH_UPLOAD_KBPS=${SCRATCH_UPLOAD_KBPS:-256} dc run --rm throttle-setup
  fi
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
     # each switch also clears what the other instance set, so one shell can eval either in turn
     if [ -f "$envdir/notify" ]; then echo "export SEAFILE_TEST_NOTIFICATION=1"; else echo "unset SEAFILE_TEST_NOTIFICATION"; fi
     if [ -f "$envdir/fork" ]; then echo "export SEAFILE_TEST_EXPECTED_FILE_ID=1"; else echo "unset SEAFILE_TEST_EXPECTED_FILE_ID"; fi ;;
logs) dc logs --tail 100 seafile; [ -f "$envdir/notify" ] && dc logs --tail 50 notification-server; true ;;
*) echo "usage: $0 up [--notify|--no-notify] [--fork|--stock] [--fork-tag <tag>|default] [--throttle|--no-throttle]|stop|down|env|logs" >&2; exit 2 ;;
esac
