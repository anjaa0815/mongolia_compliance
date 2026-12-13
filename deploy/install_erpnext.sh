#!/usr/bin/env bash
# Production install of Frappe v16 + ERPNext v16 + HRMS v16 + mongolia_compliance
# on a fresh Ubuntu 24.04 server (tested target: Oracle Cloud Always Free Ampere A1, ARM64).
#
# Usage (as the default "ubuntu" user):
#   curl -fsSL -o install_erpnext.sh https://raw.githubusercontent.com/anjaa0815/mongolia_compliance/main/deploy/install_erpnext.sh
#   sudo SITE_NAME=erp.example.mn LE_EMAIL=me@example.com bash install_erpnext.sh
#
# Variables (all optional):
#   SITE_NAME        Domain pointing to this server. Default: <public-ip-with-dashes>.sslip.io
#   LE_EMAIL         E-mail for Let's Encrypt. Empty = no HTTPS.
#   ADMIN_PASSWORD   ERPNext Administrator password. Default: random, printed at the end.
#   DB_ROOT_PASSWORD MariaDB root password. Default: random, saved in /root/erpnext-credentials.txt
#   APP_BRANCH       mongolia_compliance branch. Default: main
#   INSTALL_HRMS     1 = install HRMS (needed for Mongolia Payroll). Default: 1
#
# The script can be re-run: finished steps are skipped.

set -Eeuo pipefail
trap 'echo "!!! Алдаа гарлаа: мөр $LINENO. Дээрх мэдээллийг хуулж Claude-д илгээнэ үү." >&2' ERR

[[ $EUID -eq 0 ]] || { echo "sudo-гаар ажиллуулна уу: sudo bash $0"; exit 1; }

FRAPPE_USER=frappe
BENCH_DIR=/home/$FRAPPE_USER/frappe-bench
BRANCH=version-16
APP_REPO=https://github.com/anjaa0815/mongolia_compliance
APP_BRANCH=${APP_BRANCH:-main}
INSTALL_HRMS=${INSTALL_HRMS:-1}
CRED_FILE=/root/erpnext-credentials.txt

log() { echo -e "\n\033[1;32m==> $*\033[0m"; }

# ---------------------------------------------------------------- credentials
touch "$CRED_FILE"; chmod 600 "$CRED_FILE"
_site=${SITE_NAME:-}; _admin=${ADMIN_PASSWORD:-}; _db=${DB_ROOT_PASSWORD:-}
# shellcheck disable=SC1090
source "$CRED_FILE"
SITE_NAME=${_site:-${SITE_NAME:-}}; ADMIN_PASSWORD=${_admin:-${ADMIN_PASSWORD:-}}; DB_ROOT_PASSWORD=${_db:-${DB_ROOT_PASSWORD:-}}
gen() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20; }
DB_ROOT_PASSWORD=${DB_ROOT_PASSWORD:-$(gen)}
ADMIN_PASSWORD=${ADMIN_PASSWORD:-$(gen)}
if [[ -z "${SITE_NAME:-}" ]]; then
	PUBLIC_IP=$(curl -fsS https://api.ipify.org || curl -fsS https://ifconfig.me)
	SITE_NAME="${PUBLIC_IP//./-}.sslip.io"
fi
cat >"$CRED_FILE" <<EOF
SITE_NAME='$SITE_NAME'
DB_ROOT_PASSWORD='$DB_ROOT_PASSWORD'
ADMIN_PASSWORD='$ADMIN_PASSWORD'
EOF
log "Сайт: $SITE_NAME  (нууц үгс: $CRED_FILE)"

# ---------------------------------------------------------------- system
log "1/9 Системийн багцууд"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y git curl wget ca-certificates gnupg build-essential pkg-config \
	python3-dev python3-venv libmariadb-dev libffi-dev libssl-dev \
	redis-server nginx supervisor cron xvfb libfontconfig1 fontconfig \
	fonts-dejavu fonts-noto-core iptables-persistent certbot python3-certbot-nginx

# Swap helps the asset build on small machines.
if ! swapon --show | grep -q /swapfile; then
	log "Swap 4GB"
	[[ -f /swapfile ]] || { fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile; }
	swapon /swapfile
	grep -q /swapfile /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
fi

timedatectl set-timezone Asia/Ulaanbaatar || true

# ---------------------------------------------------------------- firewall
log "2/9 Ubuntu firewall: 80, 443 портыг нээх"
# Oracle's Ubuntu image ends INPUT with a REJECT rule: insert before it.
for p in 80 443; do
	if ! iptables -C INPUT -p tcp -m state --state NEW --dport $p -j ACCEPT 2>/dev/null; then
		pos=$(iptables -L INPUT --line-numbers -n | awk '$2=="REJECT"{print $1; exit}')
		iptables -I INPUT "${pos:-1}" -p tcp -m state --state NEW --dport $p -j ACCEPT
	fi
done
netfilter-persistent save

# ---------------------------------------------------------------- MariaDB
log "3/9 MariaDB 11.8"
if ! command -v mariadb >/dev/null || ! mariadb --version | grep -q "11\.8"; then
	curl -fsSL https://r.mariadb.com/downloads/mariadb_repo_setup | bash -s -- --mariadb-server-version=mariadb-11.8 ||
		echo "MariaDB 11.8 repo нэмж чадсангүй, Ubuntu-ийн MariaDB-г суулгана"
	apt-get update -y
	apt-get install -y mariadb-server mariadb-client
fi
cat >/etc/mysql/mariadb.conf.d/99-frappe.cnf <<'EOF'
[mysqld]
character-set-client-handshake = FALSE
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
innodb_buffer_pool_size = 1G
innodb_file_per_table = 1

[mysql]
default-character-set = utf8mb4
EOF
systemctl enable --now mariadb
systemctl restart mariadb
# Keep "sudo mariadb" working and add a password for bench.
mariadb -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('$DB_ROOT_PASSWORD'); FLUSH PRIVILEGES;" 2>/dev/null ||
	mariadb -uroot -p"$DB_ROOT_PASSWORD" -e "SELECT 1" >/dev/null

# ---------------------------------------------------------------- Node 24
log "4/9 Node.js 24, yarn"
if ! node --version 2>/dev/null | grep -q '^v24'; then
	curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
	apt-get install -y nodejs
fi
command -v yarn >/dev/null || npm install -g yarn

# ---------------------------------------------------------------- wkhtmltopdf (PDF)
log "5/9 wkhtmltopdf (PDF хэвлэх)"
if ! wkhtmltopdf --version 2>/dev/null | grep -q "with patched qt"; then
	ARCH=$(dpkg --print-architecture)
	tmp=$(mktemp -d)
	if wget -q -O "$tmp/wk.deb" "https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox_0.12.6.1-3.jammy_${ARCH}.deb"; then
		apt-get install -y "$tmp/wk.deb" || echo "АНХААР: wkhtmltopdf суусангүй, PDF хэвлэлт ажиллахгүй байж магадгүй"
	fi
	rm -rf "$tmp"
fi

# ---------------------------------------------------------------- frappe user, uv, Python 3.14, bench
log "6/9 '$FRAPPE_USER' хэрэглэгч, Python 3.14, bench"
id $FRAPPE_USER >/dev/null 2>&1 || adduser --disabled-password --gecos "" $FRAPPE_USER
chmod o+rx /home/$FRAPPE_USER

as_frappe() { sudo -u $FRAPPE_USER -H bash -lc "export PATH=\$HOME/.local/bin:\$PATH; $*"; }

as_frappe 'command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh'
as_frappe 'uv python install 3.14'
as_frappe 'command -v bench >/dev/null || uv tool install frappe-bench'
ln -sf /home/$FRAPPE_USER/.local/bin/bench /usr/local/bin/bench

if [[ ! -d $BENCH_DIR/apps/frappe ]]; then
	as_frappe "cd ~ && bench init --frappe-branch $BRANCH --python \"\$(uv python find 3.14)\" frappe-bench"
fi

# ---------------------------------------------------------------- apps and site
log "7/9 ERPNext, HRMS, Mongolia Compliance, сайт үүсгэх"
B="cd $BENCH_DIR &&"
as_frappe "$B [ -d apps/erpnext ] || bench get-app --branch $BRANCH erpnext"
[[ $INSTALL_HRMS == 1 ]] && as_frappe "$B [ -d apps/hrms ] || bench get-app --branch $BRANCH hrms"
as_frappe "$B [ -d apps/mongolia_compliance ] || bench get-app --branch $APP_BRANCH $APP_REPO"

if [[ ! -d $BENCH_DIR/sites/$SITE_NAME ]]; then
	as_frappe "$B bench new-site $SITE_NAME --db-root-username root --db-root-password '$DB_ROOT_PASSWORD' --admin-password '$ADMIN_PASSWORD'"
fi
installed=$(as_frappe "$B bench --site $SITE_NAME list-apps" || true)
for app in erpnext $([[ $INSTALL_HRMS == 1 ]] && echo hrms) mongolia_compliance; do
	grep -qw "$app" <<<"$installed" || as_frappe "$B bench --site $SITE_NAME install-app $app"
done
as_frappe "$B bench use $SITE_NAME && bench --site $SITE_NAME enable-scheduler && bench --site $SITE_NAME set-maintenance-mode off"
PROTO=http; [[ -n "${LE_EMAIL:-}" ]] && PROTO=https
as_frappe "$B bench --site $SITE_NAME set-config host_name $PROTO://$SITE_NAME"

# ---------------------------------------------------------------- nginx + supervisor
log "8/9 nginx, supervisor (үйлчилгээг автоматаар асаах)"
as_frappe "$B bench setup supervisor --user $FRAPPE_USER --yes"
ln -sf $BENCH_DIR/config/supervisor.conf /etc/supervisor/conf.d/frappe-bench.conf
as_frappe "$B bench setup nginx --yes"
ln -sf $BENCH_DIR/config/nginx.conf /etc/nginx/conf.d/frappe-bench.conf
rm -f /etc/nginx/sites-enabled/default
if grep -q "main;" $BENCH_DIR/config/nginx.conf && ! grep -rqs "log_format main" /etc/nginx/nginx.conf /etc/nginx/conf.d/00-log-format.conf; then
	echo "log_format main '\$remote_addr - \$remote_user [\$time_local] \"\$request\" \$status \$body_bytes_sent \"\$http_referer\" \"\$http_user_agent\"';" >/etc/nginx/conf.d/00-log-format.conf
fi
nginx -t
systemctl enable --now nginx supervisor
systemctl reload nginx
supervisorctl reread && supervisorctl update && supervisorctl restart all

if [[ -n "${LE_EMAIL:-}" ]]; then
	log "HTTPS (Let's Encrypt)"
	certbot --nginx -d "$SITE_NAME" --non-interactive --agree-tos -m "$LE_EMAIL" --redirect
fi

# ---------------------------------------------------------------- backups
log "9/9 Өдөр бүрийн нөөцлөлт (02:30, 14 хоног хадгална)"
mkdir -p /home/$FRAPPE_USER/backups && chown $FRAPPE_USER: /home/$FRAPPE_USER/backups
cat >/home/$FRAPPE_USER/backup.sh <<EOF
#!/usr/bin/env bash
set -e
export PATH=/home/$FRAPPE_USER/.local/bin:/usr/local/bin:/usr/bin:/bin
cd $BENCH_DIR
bench --site $SITE_NAME backup --with-files
d=/home/$FRAPPE_USER/backups/\$(date +%F)
mkdir -p "\$d"
find sites/$SITE_NAME/private/backups -type f -mmin -60 -exec cp {} "\$d"/ \;
find /home/$FRAPPE_USER/backups -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} +
EOF
chmod +x /home/$FRAPPE_USER/backup.sh && chown $FRAPPE_USER: /home/$FRAPPE_USER/backup.sh
echo "30 2 * * * $FRAPPE_USER /home/$FRAPPE_USER/backup.sh >> /home/$FRAPPE_USER/backups/backup.log 2>&1" >/etc/cron.d/erpnext-backup

cat <<EOF

=====================================================================
 ERPNext бэлэн боллоо
 Хаяг:        $PROTO://$SITE_NAME
 Нэвтрэх нэр: Administrator
 Нууц үг:     $ADMIN_PASSWORD
 (Нууц үгс:   sudo cat $CRED_FILE)
 Нөөц:        /home/$FRAPPE_USER/backups  (өдөр бүр 02:30)
=====================================================================
EOF
