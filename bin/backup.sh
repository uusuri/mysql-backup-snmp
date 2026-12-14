#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
here=$(cd -- "$(dirname -- "$0")" && pwd)
cfg=${CONFIG_DIR:-/cfg}
state=${STATE_DIR:-/state}
metrics=${METRIC_DIR:-/metrics}
primary=${PRIMARY_DIR:-/primary}
replica=${REPLICA_DIR:-/replica}
schema=${SCHEMA:-shop}
deadline=${DUMP_TIMEOUT:-600}
start=$(date +%s%3N)
id=$(date -u +%Y%m%dT%H%M%SZ)-$(cat /proc/sys/kernel/random/uuid)
stage=setup
last=0
bytes=0
tmp=
mirror=
home=
locked=0

publish_metrics() {
    local m name value help
    m=$(mktemp "$metrics/.metrics.XXXXXXXX") || return 1
    while read -r name value help; do
        printf '# HELP mysql_backup_%s %s\n# TYPE mysql_backup_%s gauge\nmysql_backup_%s %s\n' \
            "$name" "$help" "$name" "$name" "$value" >>"$m" || return 1
    done <<VALUES
success $ok Whether the last completed backup succeeded.
duration_seconds $duration Runtime excluding notifications.
last_success_timestamp_seconds $last Unix time of the last successful publication or zero.
last_run_timestamp_seconds $now Unix time of the last completed attempt.
exit_code $rc Exit status of the backup job.
size_bytes $bytes Size of one encrypted archive or zero on failure.
VALUES
    chmod 644 "$m" && mv -fT "$m" "$metrics/backup.prom"
}

finish() {
    local rc=$? now end elapsed duration ok=0 event file
    trap - EXIT INT TERM HUP
    set +e
    [[ -z $tmp ]] || rm -rf -- "$tmp"
    [[ -z $mirror ]] || rm -rf -- "$mirror"
    [[ -z $home ]] || rm -rf -- "$home"
    end=$(date +%s%3N)
    now=$((end / 1000))
    elapsed=$((end-start))
    (( elapsed >= 0 )) || elapsed=0
    printf -v duration '%d.%03d' "$((elapsed/1000))" "$((elapsed%1000))"
    if (( rc == 0 )); then ok=1; else bytes=0; fi
    if (( locked )) && ! publish_metrics; then
        echo 'metrics_write_error' >&2
        if (( rc == 0 )); then stage=metrics; rc=74; ok=0; fi
    fi
    echo "run=$id stage=$stage exit=$rc success=$ok seconds=$duration bytes=$bytes"
    if (( rc != 0 )); then
        event="run=$id stage=$stage exit=$rc"
        if mkdir -p "$state/outbox" && file=$(mktemp "$state/outbox/.new.XXXXXXXX") &&
           printf '%s\n' "$event" >"$file" && mv -T "$file" "$state/outbox/$id.event"; then
            "$here/notify.sh" || echo 'SNMP pending' >&2
        else
            echo "queue_write_error $event" >&2
        fi
    fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
exec 9>"$state/backup.lock"
stage=lock
flock -n 9 || exit 75
locked=1
stage=state
if [[ -f $state/last ]]; then
    read -r last <"$state/last"
    [[ $last =~ ^[0-9]+$ ]] || { last=0; exit 65; }
fi

stage=config
[[ $schema =~ ^[a-zA-Z0-9_]{1,64}$ && $deadline =~ ^[1-9][0-9]{0,5}$ ]] || exit 64
case "${schema,,}" in mysql|sys|information_schema|performance_schema) exit 64 ;; esac
[[ $(stat -c '%u:%a' "$cfg/mysql.cnf") =~ ^$EUID:(400|600)$ ]] || exit 77
[[ -s $cfg/recipient.gpg ]] || exit 78
stage=storage
[[ -f $primary/.primary && -f $replica/.replica && ! $primary -ef $replica ]] || exit 73
for dir in "$primary" "$replica"; do
    free=$(df -Pk -- "$dir" | awk 'END {print $4}')
    [[ $free =~ ^[0-9]+$ && ${MIN_FREE_KIB:-65536} =~ ^[0-9]+$ ]] || exit 73
    (( free >= ${MIN_FREE_KIB:-65536} )) || exit 73
done
tmp=$(mktemp -d "$primary/.partial.XXXXXXXX")
home=$(mktemp -d)
export GNUPGHOME=$home
stage=dump
# Открытый SQL проходит только через канал. Ошибка любого звена отменяет публикацию.
timeout -k 5 "$deadline" mysqldump --defaults-file="$cfg/mysql.cnf" \
    --single-transaction --quick --no-tablespaces --set-gtid-purged=OFF \
    --hex-blob --skip-triggers --skip-add-drop-table --skip-lock-tables \
    --column-statistics=0 "$schema" |
    gzip -n -c |
    gpg2 --batch --no-options --no-autostart --compress-algo none \
      --recipient-file "$cfg/recipient.gpg" --encrypt >"$tmp/data.sql.gz.gpg"
stage=checksum
[[ -s $tmp/data.sql.gz.gpg ]] || exit 65
bytes=$(stat -c %s "$tmp/data.sql.gz.gpg")
(cd "$tmp" && sha256sum data.sql.gz.gpg >SHA256SUMS && sha256sum -c SHA256SUMS)
printf 'schema=%s\nrun=%s\n' "$schema" "$id" >"$tmp/info"
stage=replica
mirror=$(mktemp -d "$replica/.partial.XXXXXXXX")
cp -- "$tmp/"* "$mirror/"
(cd "$mirror" && sha256sum -c SHA256SUMS)
sync -f "$mirror"
sync -f "$tmp"
stage=commit
mv -T "$tmp" "$primary/$id"
tmp=
mv -T "$mirror" "$replica/$id"
mirror=
sync -f "$primary"
sync -f "$replica"
stage=state
date +%s >"$state/.last.new"
mv -T "$state/.last.new" "$state/last"
read -r last <"$state/last"
stage=complete
