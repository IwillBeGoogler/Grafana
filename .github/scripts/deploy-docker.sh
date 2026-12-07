#!/usr/bin/env bash
# Monitoring stack rollout with plain docker run (no compose). Runs on the self-hosted runner on the server
# (label iwillbegoogler-prod, deploy user), next to the app containers on the docker network `iwillbegoogler`.
#
#   env: SRC                  checkout of this repo (config files are copied to DEPLOY_DIR and bind-mounted from there)
#        TELEGRAM_BOT_TOKEN   bot token for Alertmanager and Grafana alerts (GitHub environment secret)
#        DEPLOY_DIR           default /opt/monitoring
#   The passwords come from /run/iwillbegoogler/env (rendered from Vault by iwillbegoogler-secrets). Postgres and Redis: the read-only
#   monitoring user `grafana` (pg_monitor + read-only transactions / an ACL with INFO, PING, SLOWLOG, LATENCY, MEMORY only),
#   not the app credentials.
#
# Every service is replaced one by one: the old container is kept stopped until the new one runs, otherwise it is
# restored. Data lives in docker volumes (iwillbegoogler-monitoring-*), so a rollout never touches metrics, traces or logs.
# Networks: app containers live on `iwillbegoogler`; Loki, Tempo, Alertmanager, Grafana (and node-exporter) are on the separate
# monitoring network `iwillbegoogler-monitoring`; only Prometheus and the OTel collector are on both (see service_networks).
# Passwords and the bot token reach the containers as read-only files under $DEPLOY_DIR/secrets, not as env (docker inspect).
# All ports are bound to 127.0.0.1 only. Grafana is public at https://grafana.iwillbegoogler.uz (host nginx + Let's Encrypt, login
# required); the other UIs need an ssh tunnel: Grafana 3200, Prometheus 9091, Alertmanager 9093; Tempo has no public UI (traces are
# read in Grafana > Explore > Tempo; its API is on 127.0.0.1:3201).
set -euo pipefail
: "${SRC:?}" "${TELEGRAM_BOT_TOKEN:?}"
DEPLOY_DIR=${DEPLOY_DIR:-/opt/monitoring}
NETWORK=${DOCKER_NETWORK:-iwillbegoogler}                 # application network (app containers, host gateway 172.30.0.1)
MON_NETWORK=${MONITORING_NETWORK:-iwillbegoogler-monitoring} # monitoring-only network: Loki, Tempo, Alertmanager, Grafana
PG_HOST=${PG_HOST:-172.30.0.1}      # postgres and redis run on the host, reachable on the gateway of the docker network
REDIS_HOST=${REDIS_HOST:-172.30.0.1}
umask 022

# --- config files and secrets ---------------------------------------------------
set -a
# shellcheck disable=SC1091
. /run/iwillbegoogler/env
set +a
: "${GRAFANA_PG_PASSWORD:?}" "${GRAFANA_REDIS_PASSWORD:?}" "${EMQX_API_SECRET:?}" "${GRAFANA_ADMIN_PASSWORD:?}"

# The monitoring network is created once and reused (idempotent). Not --internal: Grafana and Alertmanager call api.telegram.org.
docker network inspect "$MON_NETWORK" >/dev/null 2>&1 || docker network create "$MON_NETWORK" >/dev/null \
	|| docker network inspect "$MON_NETWORK" >/dev/null

install -d "$DEPLOY_DIR" "$DEPLOY_DIR/secrets"
for d in prometheus alertmanager otel tempo loki grafana; do
	rsync -a --delete "$SRC/$d/" "$DEPLOY_DIR/$d/"
done
rm -f "$DEPLOY_DIR/alertmanager/alertmanager.yml.example"
# the containers run as nobody (65534:65534: prom/prometheus and prom/alertmanager, no --user flag), so these two files must be
# readable by that gid; the dir is not listable by others
install -d -m 0711 "$DEPLOY_DIR/secrets"
# write to a temp file and move it over: a plain redirect into the read-only file of the previous rollout would fail.
# write_secret FILE VALUE GID: GID is the runtime group of the one container that mounts the file.
# Preferred: root:GID 0440 (needs root or passwordless sudo, as chown to root does). Without either, fall back to 0444.
write_secret() {
	local f=$1 gid=$3 as_root=()
	rm -f "$f.new"
	(umask 077 && printf '%s' "$2" >"$f.new")
	if [ "$(id -u)" -eq 0 ]; then
		as_root=(env)
	elif sudo -n true 2>/dev/null; then
		as_root=(sudo -n)
	fi
	# chmod first: after the chown to root a non-root caller could no longer change the mode
	if [ "${#as_root[@]}" -gt 0 ] && chmod 0440 "$f.new" && "${as_root[@]}" chown "root:$gid" "$f.new"; then
		:
	else
		echo "warn: cannot chown $f to root:$gid, leaving it 0444" >&2
		chmod 0444 "$f.new"
	fi
	mv -f "$f.new" "$f"
}
# JSON string body of $1 (backslash and quote escaped); control characters cannot be represented here, so refuse them
json_escape() {
	case $1 in *[[:cntrl:]]*) echo "secret contains control characters, cannot be written as JSON" >&2; return 1 ;; esac
	local s=${1//\\/\\\\}
	printf '%s' "${s//\"/\\\"}"
}
# gid per consumer (checked against the Dockerfiles of the pinned images, USER lines):
#   65534 nobody: prom/prometheus, prom/alertmanager, postgres-exporter    59000: redis_exporter    0 (uid 472, gid 0): grafana
write_secret "$DEPLOY_DIR/secrets/emqx_secret" "$EMQX_API_SECRET" 65534
write_secret "$DEPLOY_DIR/secrets/telegram_token" "$TELEGRAM_BOT_TOKEN" 65534
write_secret "$DEPLOY_DIR/secrets/pg_password" "$GRAFANA_PG_PASSWORD" 65534
# redis_exporter's REDIS_PASSWORD_FILE is a JSON map {"<redis uri>": "<password>"}, not a plain password. The key is the address
# with the user inserted (REDIS_ADDR + REDIS_USER): redis://grafana@HOST:6379 (see lookupPasswordInPasswordMap in v1.74.0).
redis_pw=$(json_escape "$GRAFANA_REDIS_PASSWORD")
write_secret "$DEPLOY_DIR/secrets/redis_passwords.json" "{\"redis://grafana@${REDIS_HOST}:6379\":\"${redis_pw}\"}" 59000
write_secret "$DEPLOY_DIR/secrets/grafana_admin_password" "$GRAFANA_ADMIN_PASSWORD" 0
write_secret "$DEPLOY_DIR/secrets/grafana_telegram_token" "$TELEGRAM_BOT_TOKEN" 0

# --- replace one container ------------------------------------------------------
logopts=(--log-driver json-file --log-opt max-size=5m --log-opt max-file=2)
failed=()

# Networks per service: the first one is given at create time, the others are joined with `docker network connect` before the
# container starts (so it is never running half-attached). Every network gets the alias $svc, which the configs rely on.
#   app + monitoring  prometheus (scrapes app containers, talks to Alertmanager, receives Tempo's remote write),
#                     otel-collector (OTLP in from app containers, exports to Loki/Tempo)
#   app only          postgres-exporter, redis-exporter (reach postgres/redis on the host gateway of the app network)
#   monitoring only   everything else (loki, tempo, alertmanager, grafana, node-exporter); a new service defaults to this
service_networks() {
	case $1 in
	prometheus | otel-collector) echo "$NETWORK $MON_NETWORK" ;;
	postgres-exporter | redis-exporter) echo "$NETWORK" ;;
	*) echo "$MON_NETWORK" ;;
	esac
}
# in_network CONTAINER NETWORK: is the container attached to the network
in_network() { docker inspect -f '{{range $k, $_ := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$1" | grep -Fxq -- "$2"; }

# join_networks SVC CONTAINER NETWORK...: connect to every network but the first (that one is given to `docker create`)
join_networks() {
	local svc=$1 name=$2 n
	shift 3
	for n in "$@"; do docker network connect --alias "$svc" "$n" "$name" || return 1; done
}

# run NAME IMAGE MEMORY CPUS [docker run args...] [-- command args...]
run() {
	local svc=$1 name=iwillbegoogler-$1 image=$2 mem=$3 cpus=$4 nets n
	# shellcheck disable=SC2207
	nets=($(service_networks "$svc"))
	shift 4
	if docker inspect "$name" >/dev/null 2>&1; then
		docker rm -f "$name-old" >/dev/null 2>&1 || true
		docker rename "$name" "$name-old"
		docker stop -t 20 "$name-old" >/dev/null
	fi
	if docker create --name "$name" --network "${nets[0]}" --network-alias "$svc" --restart unless-stopped \
		--memory "$mem" --cpus "$cpus" "${logopts[@]}" "$@" >/dev/null 2>&1 \
		&& join_networks "$svc" "$name" "${nets[@]}" >/dev/null 2>&1 \
		&& docker start "$name" >/dev/null 2>&1 \
		&& sleep 6 && [ "$(docker inspect -f '{{.State.Status}}' "$name")" = running ]; then
		docker rm -f "$name-old" >/dev/null 2>&1 || true
		echo "ok   $svc ($image)"
	else
		echo "FAIL $svc" >&2
		docker logs --tail 15 "$name" >&2 || true
		docker rm -f "$name" >/dev/null 2>&1 || true
		if docker inspect "$name-old" >/dev/null 2>&1; then
			docker rename "$name-old" "$name"
			# the old container only knows the network it was started on (before the split: the app network). Join it to every
			# network of its role again, or the containers that moved to the monitoring network can no longer reach it.
			for n in "${nets[@]}"; do
				in_network "$name" "$n" || docker network connect --alias "$svc" "$n" "$name" >/dev/null 2>&1 \
					|| echo "warn: rollback of $svc could not join network $n" >&2
			done
			docker start "$name" >/dev/null
		fi
		failed+=("$svc")
	fi
}
vol() { echo "iwillbegoogler-monitoring-$1"; }

# Image tags come from docker-compose.yml (the file dependabot bumps), so configs and images never drift apart.
compose_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/docker-compose.yml"
img() {
	local ref
	ref=$(grep -oE "image: $1:[^[:space:]]+" "$compose_file" | head -1 | cut -d' ' -f2)
	[ -n "$ref" ] || { echo "no $1 image in $compose_file" >&2; exit 1; }
	echo "$ref"
}
PROM=$(img prom/prometheus)
AM=$(img prom/alertmanager)
OTEL=$(img otel/opentelemetry-collector-contrib)
LOKI=$(img grafana/loki)
TEMPO=$(img grafana/tempo)
GRAFANA=$(img grafana/grafana)
NODE=$(img prom/node-exporter)
PGX=$(img prometheuscommunity/postgres-exporter)
REDISX=$(img oliver006/redis_exporter)

for i in $PROM $AM $OTEL $LOKI $TEMPO $GRAFANA $NODE $PGX $REDISX; do docker pull -q "$i" >/dev/null; done

# datastores first, then the collector that feeds them, then Prometheus/Alertmanager, exporters, Grafana
run loki "$LOKI" 112m 0.3 -e GOMEMLIMIT=90MiB \
	-v "$DEPLOY_DIR/loki/loki.yml:/etc/loki/loki.yml:ro" -v "$(vol loki):/loki" \
	-v "$DEPLOY_DIR/loki/rules.yml:/loki/rules/fake/rules.yml:ro" \
	"$LOKI" -config.file=/etc/loki/loki.yml

# Tempo keeps traces on disk (volume iwillbegoogler-monitoring-tempo, 48h). The image runs as uid 10001: the volume takes
# its ownership from the image's /var/tempo on first use.
run tempo "$TEMPO" 256m 0.5 -e GOMEMLIMIT=200MiB -p 127.0.0.1:3201:3200 \
	-v "$DEPLOY_DIR/tempo/tempo.yml:/etc/tempo/tempo.yml:ro" -v "$(vol tempo):/var/tempo" \
	"$TEMPO" -config.file=/etc/tempo/tempo.yml

run otel-collector "$OTEL" 64m 0.3 -e GOMEMLIMIT=56MiB \
	-v "$DEPLOY_DIR/otel/config.yml:/etc/otelcol/config.yml:ro" \
	"$OTEL" --config=/etc/otelcol/config.yml

run prometheus "$PROM" 112m 0.5 -e GOMAXPROCS=1 -e GOMEMLIMIT=90MiB -p 127.0.0.1:9091:9090 \
	-v "$DEPLOY_DIR/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
	-v "$DEPLOY_DIR/prometheus/alerts.yml:/etc/prometheus/alerts.yml:ro" \
	-v "$DEPLOY_DIR/secrets/emqx_secret:/etc/prometheus/emqx_secret:ro" -v "$(vol prometheus):/prometheus" \
	"$PROM" --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.retention.time=2d \
	--storage.tsdb.retention.size=300MB --web.enable-remote-write-receiver

run alertmanager "$AM" 32m 0.1 -p 127.0.0.1:9093:9093 \
	-v "$DEPLOY_DIR/alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
	-v "$DEPLOY_DIR/alertmanager/templates:/etc/alertmanager/templates:ro" \
	-v "$DEPLOY_DIR/secrets/telegram_token:/etc/alertmanager/telegram_token:ro" -v "$(vol alertmanager):/alertmanager" \
	"$AM" --config.file=/etc/alertmanager/alertmanager.yml --storage.path=/alertmanager --data.retention=72h \
	--cluster.listen-address=

run node-exporter "$NODE" 24m 0.1 --pid host -v /:/host:ro \
	"$NODE" --path.rootfs=/host --collector.disable-defaults --collector.cpu --collector.meminfo \
	--collector.filesystem --collector.loadavg --collector.netdev --collector.diskstats --collector.uname

# postgres-exporter v0.17.1: DATA_SOURCE_URI + DATA_SOURCE_USER + DATA_SOURCE_PASS_FILE (the file wins over DATA_SOURCE_PASS; it is
# URL-escaped by the exporter). DATA_SOURCE_NAME must stay unset: it takes precedence over the three.
run postgres-exporter "$PGX" 24m 0.1 \
	-e "DATA_SOURCE_URI=${PG_HOST}:5432/blog?sslmode=disable" -e DATA_SOURCE_USER=grafana \
	-e DATA_SOURCE_PASS_FILE=/run/secrets/pg_password -v "$DEPLOY_DIR/secrets/pg_password:/run/secrets/pg_password:ro" \
	"$PGX" --no-collector.wal --no-collector.stat_bgwriter

# REDIS_PASSWORD must stay unset: the password file is only read when it is empty. REDIS_ADDR and REDIS_USER must match the key written
# into redis_passwords.json above.
run redis-exporter "$REDISX" 16m 0.1 -e "REDIS_ADDR=redis://${REDIS_HOST}:6379" -e REDIS_USER=grafana \
	-e REDIS_PASSWORD_FILE=/run/secrets/redis_passwords.json \
	-v "$DEPLOY_DIR/secrets/redis_passwords.json:/run/secrets/redis_passwords.json:ro" \
	"$REDISX"

run grafana "$GRAFANA" 160m 0.5 -p 127.0.0.1:3200:3000 \
	-e GF_SECURITY_ADMIN_PASSWORD__FILE=/run/secrets/grafana_admin_password -e GF_USERS_ALLOW_SIGN_UP=false \
	-e GF_SERVER_DOMAIN=grafana.iwillbegoogler.uz -e GF_SERVER_ROOT_URL=https://grafana.iwillbegoogler.uz \
	-e GF_SECURITY_COOKIE_SECURE=true -e GF_SECURITY_COOKIE_SAMESITE=lax -e GF_AUTH_ANONYMOUS_ENABLED=false \
	-e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_ANALYTICS_CHECK_FOR_UPDATES=false \
	-e GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false -e GF_PLUGINS_PREINSTALL_DISABLED=true \
	-e GF_NEWS_NEWS_FEED_ENABLED=false -e GF_UNIFIED_ALERTING_ENABLED=true -e GF_LOG_LEVEL=warn \
	-e GOMAXPROCS=1 -e GOMEMLIMIT=128MiB \
	-v "$DEPLOY_DIR/secrets/grafana_admin_password:/run/secrets/grafana_admin_password:ro" \
	-v "$DEPLOY_DIR/secrets/grafana_telegram_token:/run/secrets/telegram_token:ro" \
	-v "$DEPLOY_DIR/grafana/provisioning:/etc/grafana/provisioning:ro" \
	-v "$DEPLOY_DIR/grafana/dashboards:/var/lib/grafana/dashboards:ro" -v "$(vol grafana):/var/lib/grafana" \
	"$GRAFANA"

if [ "${#failed[@]}" -gt 0 ]; then
	echo "monitoring rollout failed: ${failed[*]}" >&2
	exit 1
fi
echo "monitoring deploy ok"
