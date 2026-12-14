#!/usr/bin/env bash
# Один файл на инцидент. Удаляем его только после ответа на INFORM.
set -euo pipefail
umask 077
state=${STATE_DIR:-/state}
cfg=${CONFIG_DIR:-/cfg}
queue=$state/outbox
export MIBS="" SNMPCONFPATH="$cfg" SNMP_PERSISTENT_DIR="$state/snmp"
mkdir -p "$queue" "$SNMP_PERSISTENT_DIR"
exec 8>"$state/notify.lock"
flock -w 10 8 || exit 75
[[ $(stat -c '%u:%a' "$cfg/snmp.conf") =~ ^$EUID:(400|600)$ ]] || exit 77
# PEN 32473 зарезервирован для примеров. В организации нужен свой OID.
oid=${OID_BASE:-.1.3.6.1.4.1.32473.4}
target=${SNMP_TARGET:-udp:receiver:1162}
shopt -s nullglob
for path in "$queue"/*.event; do
    event=$(<"$path")
    if timeout -k 2 9 snmpinform -v3 -l authPriv -u backup -a SHA-256 -x AES \
        -r 2 -t 1 "$target" '' "$oid.0.1" "$oid.1.0" s "$event"; then
        rm -- "$path"
        echo "SNMPv3 INFORM ack=1 $event"
    else
        echo "SNMPv3 INFORM ack=0 queued=1 $event" >&2
        exit 1
    fi
done
