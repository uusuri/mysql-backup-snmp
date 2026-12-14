#!/usr/bin/env bash
# Только на выделенном тестовом сервере, пользователь ограничен пустой схемой recovery.
set -euo pipefail
umask 077
cd -- "${1:?Укажите каталог копии}"
[[ -s data.sql.gz.gpg && ! -L data.sql.gz.gpg ]]
[[ $(<SHA256SUMS) =~ ^[[:xdigit:]]{64}[[:space:]]{2}data\.sql\.gz\.gpg$ ]]
sha256sum -c SHA256SUMS
cfg=${RESTORE_CNF:-/recovery/mysql.cnf}
export GNUPGHOME=${GNUPGHOME:-/recovery/keys}
client=(mysql --defaults-file="$cfg" --binary-mode --local-infile=0 -N -B recovery)
[[ $("${client[@]}" -e 'SHOW TABLES') == '' ]] || { echo 'recovery is not empty' >&2; exit 65; }
# Не отправляем SQL до успешной проверки OpenPGP и gzip.
gpg2 --batch --decrypt data.sql.gz.gpg | gzip -t
gpg2 --batch --decrypt data.sql.gz.gpg | gzip -dc | "${client[@]}"
echo 'restore=ok database=recovery'
