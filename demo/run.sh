#!/usr/bin/env bash
# shellcheck disable=SC2016
# Каждый прогон живёт в собственном одноразовом Compose-проекте.
set -euo pipefail
cd "$(dirname "$0")/.."
# В одинарных кавычках ниже переменные раскрывает Bash внутри контейнера.
export COMPOSE_PROJECT_NAME
COMPOSE_PROJECT_NAME="c4-$(date +%s)-$$"
dc() { docker compose "$@"; }
worker() { dc run --rm -T worker "$@"; }
get_metrics() { dc exec -T pull curl -fsS --max-time 5 http://localhost:8080/metrics; }
check_scrape() {
    [[ ${WITH_PROMETHEUS:-0} == 1 ]] || return 0
    local reply i
    for ((i=0;i<55;i++)); do
        if reply=$(dc exec -T pull curl -fsS --max-time 3 \
            'http://prometheus:9090/api/v1/query?query=mysql_backup_success' 2>/dev/null) &&
            [[ $reply == *"\"$1\"]"* ]]; then
            echo "$reply"
            return 0
        fi
        sleep 1
    done
    echo "Prometheus did not observe success=$1" >&2
    return 1
}
paused=0
cleanup() {
    if (( paused )); then dc unpause db >&2 || true; fi
    if [[ ${KEEP_LAB:-0} == 1 ]]; then
        echo "export COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME"
    else
        dc --profile monitoring down -v --remove-orphans >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
expect_failure() {
    local expected=$1 code=0
    shift
    "$@" || code=$?
    [[ $code == "$expected" ]] || { echo "expected=$expected actual=$code" >&2; exit 1; }
}
snapshot() {
    local service=$1 cfg=$2 schema=$3
    dc run --rm -T "$service" bash -euo pipefail -c '
        client=(mysql --defaults-file="$1" -B -N "$2")
        "${client[@]}" -e "SELECT COUNT(*), SUM(amount) FROM orders"
        "${client[@]}" -e "SELECT id, amount, status FROM orders ORDER BY id" | sha256sum
    ' _ "$cfg" "$schema"
}
bash demo/start.sh >&2
echo '01 / Environment'
worker bash -ec 'cat /etc/altlinux-release; mysql --version; snmpinform -V 2>&1; mysql --defaults-file=/cfg/mysql.cnf -Nse "SELECT VERSION()"'
before=$(snapshot worker /cfg/mysql.cnf shop)
echo "$before"
[[ "$before" == 10000$'\t'* ]]
echo '02 / Backup'
success=$(worker)
echo "$success"
run=$(awk -F '[ =]' '/stage=complete/{print $2}' <<<"$success")
[[ $run =~ ^[0-9]{8}T[0-9]{6}Z-[a-f0-9-]{36}$ ]]
good=$(get_metrics)
echo "$good"
grep -qx 'mysql_backup_success 1' <<<"$good"
last=$(awk '/^mysql_backup_last_success_timestamp_seconds /{print $2}' <<<"$good")
[[ $last -gt 0 ]]
if [[ ${WITH_PROMETHEUS:-0} == 1 ]]; then
    dc --profile monitoring up -d prometheus >&2
    check_scrape 1
fi
echo '03 / Source offline'
dc stop db >&2
code=0
failure=$(worker 2>&1) || code=$?
echo "$failure"
[[ $code -ne 0 && $failure == *"stage=dump exit=$code success=0"* && $failure == *"ack=1"* ]]
incident=$(awk -F '[ =]' '/^run=/{print $2}' <<<"$failure")
failed=$(get_metrics)
echo "$failed"
grep -qx 'mysql_backup_success 0' <<<"$failed"
grep -qx "mysql_backup_last_success_timestamp_seconds $last" <<<"$failed"
check_scrape 0
dc logs --no-log-prefix receiver | grep -F "run=$incident stage=dump exit=$code"
worker bash -ec 'for d in /primary /replica; do
    shopt -s nullglob
    dirs=("$d"/2* "$d"/.partial.*)
    [[ ${#dirs[@]} == 1 && ${dirs[0]} == "$d/$1" ]]
    (cd "$d/$1" && sha256sum -c SHA256SUMS)
done' _ "$run"
echo '04 / Corrupt a scratch copy'
dc run --rm -T restore bash -ec '
    cp -R "/replica/$1" /tmp/broken
    printf x >> /tmp/broken/data.sql.gz.gpg
    if bin/restore.sh /tmp/broken; then exit 1; fi
    echo corrupt_archive_rejected=1
' _ "$run"
echo '05 / Restore from replica while db is stopped'
# Скрипт восстановления видит только второй том.
dc run --rm -T restore test ! -e /primary
dc run --rm -T restore bin/restore.sh "/replica/$run"
after=$(snapshot restore /recovery/mysql.cnf recovery)
echo "$after"
[[ $before == "$after" ]]
echo 'row_hash_match=1'
expect_failure 65 dc run --rm -T restore bin/restore.sh "/replica/$run"
echo 'nonempty_target_rejected=1'
echo '06 / No space reserve, system schema, concurrent run'
expect_failure 73 dc run --rm -T -e PRIMARY_DIR=/unmounted worker
expect_failure 73 dc run --rm -T -e MIN_FREE_KIB=999999999999 worker
for schema in mysql sys information_schema performance_schema; do
    expect_failure 64 dc run --rm -T -e SCHEMA="$schema" worker
done
prior=$(get_metrics)
expect_failure 75 worker flock /state/backup.lock bin/backup.sh
[[ $(get_metrics) == "$prior" ]]
echo '07 / Receiver offline and retry'
dc stop receiver >&2
expect_failure 64 dc run --rm -T -e SCHEMA=MYSQL worker 2>&1
worker bash -ec 'test -s /state/outbox/*.event'
dc start receiver >&2
worker bin/notify.sh
worker bash -ec 'test ! -e /state/outbox/*.event'
echo 'outbox_empty=1'
echo '08 / Stalled connection and recovery'
dc up -d --wait --wait-timeout 120 db >&2
paused=1
dc pause db >&2
expect_failure 124 dc run --rm -T -e DUMP_TIMEOUT=2 worker
dc unpause db >&2
paused=0
worker
get_metrics | grep -x 'mysql_backup_success 1'
worker bash -ec 'cd "/primary/$1" && sha256sum -c SHA256SUMS' _ "$run"
worker bash -ec 'shopt -s nullglob
for dir in /primary /replica; do
    files=("$dir"/2* "$dir"/.partial.*)
    [[ ${#files[@]} == 2 ]]
done'
check_scrape 1
echo 'PASS'
