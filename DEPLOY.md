# Настройка отдельного узла копирования

Для демонстрации достаточно [README](README.md). Здесь описан пример для узла с systemd. Скрипты испытаны в ALT Container p11 на ARM64 с MySQL-клиентом 8.0.42 и сервером MySQL 8.4.13. Конфигурации systemd проверены через `systemd-analyze verify`. Реальный календарный запуск на отдельной машине и работа под Astra Linux не проверялись.

## 1. Пакеты и права

На узле копирования нужны Bash 5, MySQL-client, gzip, GNU coreutils, util-linux с flock, gawk, gnupg2 с поддержкой `--recipient-file` и net-snmp-clients. На приёмнике нужен net-snmp-snmptrapd. На сервер MySQL эти пакеты не устанавливаются. Список для контейнера см. в [Dockerfile](Dockerfile).

Создайте системную учётную запись `mysqlbackup` без интерактивного входа. Пример команд от администратора для новой установки из корня проекта.

```bash
useradd --system --user-group --home-dir /var/lib/mysql-backup --shell /sbin/nologin mysqlbackup
install -d -m 0755 /opt/mysql-backup/bin
install -m 0755 bin/backup.sh bin/notify.sh /opt/mysql-backup/bin/
install -d -m 0750 -o root -g mysqlbackup /etc/mysql-backup
install -m 0640 -o root -g mysqlbackup config/backup.env /etc/mysql-backup/
install -d -m 0755 -o mysqlbackup -g mysqlbackup /srv/backup/metrics
```

Смонтируйте отдельные хранилища в `/srv/backup/main` и `/srv/backup/copy`. На каждой смонтированной файловой системе создайте соответствующий маркер `.primary` или `.replica`. Создавайте их **после** проверки точки монтирования. Владельцем каталогов должен быть mysqlbackup, права 0700. Маркеры помогают заметить потерю монтирования, но не проверяют физическую независимость носителей.

```bash
mountpoint -q /srv/backup/main && mountpoint -q /srv/backup/copy || exit 1
chown mysqlbackup:mysqlbackup /srv/backup/{main,copy}
chmod 0700 /srv/backup/{main,copy}
touch /srv/backup/main/.primary /srv/backup/copy/.replica
```

## 2. Секреты и сеть

- По шаблону [mysql.cnf.example](config/mysql.cnf.example) подготовьте `/etc/mysql-backup/mysql.cnf`. Разрешите пользователю чтение своей прикладной схемы. Пример прав есть в [demo/init.sh](demo/init.sh). В рабочей сети замените `%` конкретным адресом. Установите доверенный сертификат CA.
- На изолированном узле восстановления создайте ключ OpenPGP, пригодный для шифрования. Экспортируйте только публичную часть командой `gpg2 --export ОТПЕЧАТОК > recipient.gpg`. Проверьте отпечаток по независимому каналу. Разместите файл в `/etc/mysql-backup/recipient.gpg` с владельцем root и группой mysqlbackup, режим 0640.
- Подготовьте `/etc/mysql-backup/snmp.conf` по [шаблону](config/snmp.conf.example). Задайте две разные случайные секретные строки. Для `mysql.cnf` и `snmp.conf` задайте владельца mysqlbackup и права 0400. Пароли в `backup.env` не записывайте.
- На стороне приёмника настройте пользователя `backup`, SHA-256 и AES по [snmptrapd.conf.example](config/snmptrapd.conf.example). На постоянном узле отделите создание пользователя в persistent-файле от правила `authUser` в обычном конфиге. Ограничьте входящий UDP адресом отправителя. Согласуйте порт, OID и имя хоста в [backup.env](config/backup.env). В стенде порт 1162, в примере для Linux 162.
- Дайте Nginx доступ только на чтение к `/srv/backup/metrics`. В [metrics.conf](config/metrics.conf) замените `/metrics/backup.prom` у директивы alias на `/srv/backup/metrics/backup.prom`. Снаружи публикуйте только защищённый путь `/metrics`. В [prometheus.yml](config/prometheus.yml) замените `pull:8080` адресом узла и настройте TLS. Поместите [rules.yml](config/rules.yml) рядом с конфигурацией Prometheus.

## 3. Пробный запуск и расписание

```bash
install -m 0644 config/mysql-*.service config/mysql-*.timer /etc/systemd/system/
systemctl daemon-reload
systemctl start mysql-backup.service
journalctl -u mysql-backup.service -n 25 --no-pager
cat /srv/backup/metrics/backup.prom
```

Проверьте обе копии и пробный импорт. После этого включите запуск в 02:00 по локальному времени и повторную отправку каждую минуту.

```bash
systemctl enable --now mysql-backup.timer mysql-notify.timer
systemctl list-timers 'mysql-*'
```

При изменении путей синхронизируйте `ReadWritePaths` в обоих юнитах. Порог 64 МиБ в `MIN_FREE_KIB` служит ранней проверкой. Он не гарантирует, что весь архив поместится. При работе с большими базами согласуйте `DUMP_TIMEOUT`, `TimeoutStartSec` и порог давности в правилах мониторинга.

## 4. Восстановление

На отдельной машине с MySQL-клиентом и GnuPG подготовьте пустую схему `recovery`. Права пользователя ограничьте этой схемой, см. `writer` в [demo/init.sh](demo/init.sh). Скопируйте туда [restore.sh](bin/restore.sh), подключите архив только для чтения. Передайте путь к клиентской конфигурации с правами 0400 и к каталогу закрытого ключа с правами 0700. Ключ должен быть доступен gpg-agent в момент восстановления.

```bash
GNUPGHOME=/secure/recovery-keyring RESTORE_CNF=/secure/recovery.cnf \
  bash bin/restore.sh /mnt/readonly/ИМЯ_КАТАЛОГА_КОПИИ
```

После импорта сверьте контрольные показатели приложения. Для тестовой таблицы пример расчёта есть в функции `snapshot` в [demo/run.sh](demo/run.sh). Сравнение со снимком источника корректно для неизменяемого набора данных стенда.

Описание параметров [mysqldump](https://dev.mysql.com/doc/refman/8.4/en/mysqldump.html), [получателя Net-SNMP](https://www.net-snmp.org/docs/man/snmptrapd.conf.html) и [демонстрационного PEN](https://www.rfc-editor.org/rfc/rfc5612.html).
