FROM alt:p11
RUN apt-get update && apt-get install -y MySQL-client net-snmp-clients net-snmp-snmptrapd gnupg2 gzip util-linux coreutils gawk findutils openssl grep sed diffutils shellcheck && apt-get clean
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/tmp MIBS=""
WORKDIR /app
