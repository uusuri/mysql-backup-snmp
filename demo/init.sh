#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ ! -e /cfg/mysql.cnf ]] || { echo 'Already initialized' >&2; exit 1; }
for dir in /cfg /state /primary /replica /traps /recovery; do
    chmod 700 "$dir"
done
touch /primary/.primary /replica/.replica
for dir in /source /target; do
    openssl rand -hex 24 >"$dir/root"
    chown -R 999:999 "$dir"
done
reader=$(openssl rand -hex 24)
writer=$(openssl rand -hex 24)
cat >/source/setup.sql <<SQL
CREATE DATABASE shop;
USE shop;
CREATE TABLE orders (id INT PRIMARY KEY, amount INT NOT NULL,
  status VARCHAR(16) NOT NULL) ENGINE=InnoDB;
SET SESSION cte_max_recursion_depth=10001;
INSERT INTO orders WITH RECURSIVE seq(n) AS
  (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<10000)
  SELECT n, (n*173)%20000+100, IF(n%3=0, 'pending','paid') FROM seq;
CREATE USER 'reader'@'%' IDENTIFIED BY '$reader' REQUIRE SSL;
GRANT SELECT, SHOW VIEW ON shop.* TO 'reader'@'%';
SQL
cat >/target/setup.sql <<SQL
CREATE DATABASE recovery;
CREATE USER 'writer'@'%' IDENTIFIED BY '$writer' REQUIRE SSL;
GRANT SELECT, CREATE, INSERT, ALTER, INDEX, LOCK TABLES, REFERENCES ON recovery.* TO 'writer'@'%';
SQL
chown 999:999 /source/setup.sql /target/setup.sql
printf '[client]\nhost=db\nuser=reader\npassword=%s\nssl-mode=REQUIRED\n' "$reader" >/cfg/mysql.cnf
printf '[client]\nhost=clean\nuser=writer\npassword=%s\nssl-mode=REQUIRED\n' "$writer" >/recovery/mysql.cnf
auth=$(openssl rand -hex 24)
priv=$(openssl rand -hex 24)
for pair in snmp.conf:/cfg/snmp.conf snmptrapd.conf:/traps/receiver.conf; do
    template=$(<"config/${pair%:*}.example")
    template=${template//AUTH_TOKEN/$auth}
    printf '%s\n' "${template//PRIV_TOKEN/$priv}" >"${pair#*:}"
done
export GNUPGHOME=/recovery/keys
mkdir -m 700 "$GNUPGHOME"
gpg2 --batch --pinentry-mode loopback --passphrase '' --quick-generate-key \
    'Lab Recovery <restore@example.invalid>' rsa3072 encr 0
gpg2 --batch --export restore@example.invalid >/cfg/recipient.gpg
gpgconf --kill all
chmod 755 /metrics
chown -R 1500:1500 /cfg /state /primary /replica /traps /metrics /recovery
