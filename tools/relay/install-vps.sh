#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 OpenLF2 contributors
#
# Installs the OpenLF2 online relay on a Linux server with systemd (CentOS 7 and newer, Rocky,
# Alma, Ubuntu, Debian): Node.js, the relay as a service, and Caddy in front of it for HTTPS with
# a free certificate for <your-ip>.sslip.io (or your own domain). Run it as root:
#
#   curl -fsSL https://raw.githubusercontent.com/<you>/OpenLF2/main/tools/relay/install-vps.sh | bash
#
# Optional settings, put before "bash":   ... | DOMAIN=relay.example.com bash
#   DOMAIN            your own domain, already pointing at this server (default: <ip>.sslip.io)
#   ALLOWED_ORIGINS   only these game pages may use the relay, e.g. https://you.github.io
# Remove it again:   ... | bash -s -- --uninstall
#
# A web server that already runs on the machine is left alone: when another program (often
# Apache, "httpd") holds port 80, Caddy listens on port 443 only and gets its certificate through
# the TLS-ALPN challenge there. When port 443 is taken too, the script stops and explains.
#
# Sharing an existing Apache (httpd) website instead, when its owner agrees:
#   curl -fsSL .../install-vps.sh | APACHE_SITE=example.com bash
# puts the relay behind that site at https://example.com/lf2-relay/ (WebSocket: .../lf2-relay/relay).
# No Caddy then: one file, /etc/httpd/conf.d/lf2-relay.conf, with ProxyPass lines to 127.0.0.1; it is
# checked with "apachectl configtest", applied with a graceful reload, verified through Apache (HTTP,
# and two short games over the WebSocket) and at the address public DNS gives for the site, and
# removed again, with Apache reloaded as before and the relay stopped, if any step fails.
#
# It also keeps a copy of the original LF2 v2.0a installer (freeware, by Marti Wong and Starsky
# Wong; checked by SHA-256 as the game does), which the relay serves to the game page as
# /lf2-installer.data: players then need no download manager workaround, and the page falls back to
# archive.org when the copy is missing.
#
# Mods (game packs: a mod's whole game folder as a ZIP file) are uploaded on the relay's page
# /admin with the admin key this script makes (kept in /opt/lf2-relay/relay.env, shown at the end),
# and kept in /opt/lf2-relay/data/packs. With the same key, the page /hoc sets the XOI kit's
# reinforcement learning on many machines (hoc.js): the relay hands fighters out to the machines and
# keeps the small files they send back (in /opt/lf2-relay/data/packs/hoc); the machines do the learning.
# And the page /gemini keeps the owner's Gemini API key (in /opt/lf2-relay/data/packs/gemini, readable by the
# relay alone) for the game page's "Gemini plays along" (gemini.js): players use the access code it shows.
#
# Everything lives in /opt/lf2-relay plus two services, lf2-relay and lf2-caddy. The relay's own
# files are embedded below (update-installer.js writes them), so this file is all a server needs.
# Messages are Vietnamese without diacritics, so that every terminal shows them.
set -euo pipefail

INSTALLER_VERSION=20
CADDY_MODE=full # check_ports decides: full, tls-only, or apache (no Caddy)
HAVE_DATA=0     # install_game_data decides
PREFIX=${LF2_PREFIX:-/opt/lf2-relay}
APACHE_SITE=${APACHE_SITE:-}
APACHE_PATH=/lf2-relay
APACHE_CONF=${LF2_APACHE_CONF:-/etc/httpd/conf.d/lf2-relay.conf}
APACHE_SERVICE=${LF2_APACHE_SERVICE:-httpd}
HTTPD=${LF2_HTTPD:-httpd}
APACHECTL=${LF2_APACHECTL:-apachectl}
APACHE_ADDRESS=127.0.0.1 # apache_preflight decides, as the next three
SERVER_IP=""
SITE_ADDRESSES=""
SITE_HERE=0
SAVED_RELAY_PORT=""
SYSTEMD_DIR=${LF2_SYSTEMD_DIR:-/etc/systemd/system}
SYSTEMCTL=${LF2_SYSTEMCTL:-systemctl}
RELAY_PORT=${RELAY_PORT:-8787}
NODE_MAJOR=22
NODE_FALLBACK=v16.20.2 # the last official Node.js build that runs on glibc 2.17 (CentOS 7)
CADDY_VERSION=2.11.7
NODE_DIST=${NODE_DIST:-https://nodejs.org/dist}
NODE_UNOFFICIAL=${NODE_UNOFFICIAL:-https://unofficial-builds.nodejs.org/download/release}
CADDY_RELEASES=${CADDY_RELEASES:-https://github.com/caddyserver/caddy/releases/download}
# The LF2 v2.0a installer: the game's own checks (installer-store.js, the Flatpak manifest) use this size
# and SHA-256. Sources in order: lf2.net, its Internet Archive snapshot, the Internet Archive item.
LF2_DATA_SIZE=${LF2_DATA_SIZE:-29586263}
LF2_DATA_SHA256=${LF2_DATA_SHA256:-540c485547e234b0d09595f54d067aafd7176092c308aca61868f3cbc03030e1}
LF2_DATA_URLS=${LF2_DATA_URLS:-https://lf2.net/LF2_v2.0a.exe https://web.archive.org/web/20260921121026id_/https://lf2.net/LF2_v2.0a.exe https://archive.org/download/little-fighter-2_202404/Little%20Fighter%202.rar/Little%20Fighter%202%2FLF2Setup.exe}

say() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
fail() {
	printf '\n[LOI] %s\n' "$*" >&2
	exit 1
}

fetch() { # url file
	curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 900 -o "$2" "$1"
}

# True when version $1 >= version $2 (dotted numbers).
version_ge() {
	[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]
}

glibc_version() {
	if [ -n "${GLIBC_VERSION:-}" ]; then
		printf '%s\n' "$GLIBC_VERSION"
		return
	fi
	ldd --version 2>&1 | head -n 1 | grep -oE '[0-9]+\.[0-9]+' | tail -n 1 || true
}

# Reads the unofficial builds' index.json on stdin; prints the newest vMAJOR.x.y with a
# linux-x64-glibc-217 build (the index lists newest first, one object per release).
latest_glibc217() {
	tr -d '\n' | grep -oE "\"version\":\"v$1\.[0-9]+\.[0-9]+\"[^}]*\"linux-x64-glibc-217\"" |
		head -n 1 | grep -oE "v$1\.[0-9]+\.[0-9]+" | head -n 1 || true
}

# 203.0.113.5 -> 203-0-113-5.sslip.io (a public DNS name for that address, with no sign-up).
sslip_name() {
	printf '%s.sslip.io\n' "$(printf '%s' "$1" | tr . -)"
}

is_ipv4() {
	[[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

public_ip() {
	if [ -n "${PUBLIC_IP:-}" ]; then
		printf '%s\n' "$PUBLIC_IP"
		return
	fi
	local url ip
	for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
		ip=$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]') || continue
		if is_ipv4 "$ip"; then
			printf '%s\n' "$ip"
			return 0
		fi
	done
	return 0 # nothing printed: the caller explains
}

# Reads `ss -ltnp` on stdin; prints the process listening on TCP port $1 (empty when free).
port_owner() {
	awk -v port=":$1" '
		NR > 1 && substr($4, length($4) - length(port) + 1) == port {
			match($0, /users:\(\("[^"]*"/)
			owner = RSTART ? substr($0, RSTART + 9, RLENGTH - 10) : "unknown"
			print owner
			exit
		}'
}

# Picks "<base url> <file name>" of the Node.js build to install, newest first.
node_candidates() {
	local glibc=$1 arch=$2 version
	if [ "$arch" = x64 ] && [ -n "$glibc" ] && ! version_ge "$glibc" 2.28; then
		# Official Node.js 18+ needs glibc 2.28; CentOS 7 has 2.17. The Node.js project's
		# unofficial builds include ones made for glibc 2.17.
		version=$(curl -fsSL --max-time 60 "$NODE_UNOFFICIAL/index.json" 2>/dev/null | latest_glibc217 "$NODE_MAJOR" || true)
		if [ -n "$version" ]; then
			printf '%s %s\n' "$NODE_UNOFFICIAL/$version" "node-$version-linux-x64-glibc-217"
		fi
		printf '%s %s\n' "$NODE_DIST/$NODE_FALLBACK" "node-$NODE_FALLBACK-linux-x64"
	else
		printf '%s %s\n' "$NODE_DIST/latest-v$NODE_MAJOR.x" "LATEST"
	fi
}

# Downloads, checks (SHA-256) and unpacks one Node.js build into $PREFIX/node.
install_node_from() { # base name
	local base=$1 name=$2 work archive unpack
	work=$(mktemp -d)
	fetch "$base/SHASUMS256.txt" "$work/SHASUMS256.txt" || return 1
	if [ "$name" = LATEST ]; then
		name=$(grep -oE "node-v$NODE_MAJOR\.[0-9]+\.[0-9]+-linux-$NODE_ARCH\.tar\.gz" "$work/SHASUMS256.txt" | head -n 1 || true)
		name=${name%.tar.gz}
		[ -n "$name" ] || return 1
	fi
	# .tar.gz where there is one; .tar.xz needs the xz tool.
	if grep -q " $name.tar.gz\$" "$work/SHASUMS256.txt"; then
		archive="$name.tar.gz" unpack=-xzf
	elif grep -q " $name.tar.xz\$" "$work/SHASUMS256.txt" && command -v xz >/dev/null 2>&1; then
		archive="$name.tar.xz" unpack=-xJf
	else
		return 1
	fi
	info "Tai $archive"
	fetch "$base/$archive" "$work/$archive" || return 1
	(cd "$work" && grep " $archive\$" SHASUMS256.txt | sha256sum -c - >/dev/null) || return 1
	rm -rf "$PREFIX/node.new"
	mkdir -p "$PREFIX/node.new"
	tar "$unpack" "$work/$archive" -C "$PREFIX/node.new" --strip-components=1 || return 1
	rm -rf "$work"
	"$PREFIX/node.new/bin/node" --version >/dev/null 2>&1 || return 1
	rm -rf "$PREFIX/node"
	mv "$PREFIX/node.new" "$PREFIX/node"
}

install_node() {
	local glibc line
	glibc=$(glibc_version)
	info "glibc ${glibc:-(khong ro)}, kien truc $NODE_ARCH"
	while read -r line; do
		[ -n "$line" ] || continue
		# shellcheck disable=SC2086 # two words: base and name
		if install_node_from $line; then
			info "Node.js $("$PREFIX/node/bin/node" --version) da san sang"
			return 0
		fi
		info "Ban nay khong dung duoc, thu ban khac..."
	done < <(node_candidates "$glibc" "$NODE_ARCH")
	fail "Khong cai duoc Node.js. Gui thong bao nay cho nguoi huong dan ban."
}

install_app() {
	mkdir -p "$PREFIX/app"
	write_server_js "$PREFIX/app/server.js"
	write_room_input_js "$PREFIX/app/room-input.js"
	write_packs_js "$PREFIX/app/packs.js"
	write_hf_js "$PREFIX/app/hf.js"
	write_hf_room_js "$PREFIX/app/hf-room.js"
	write_hoc_js "$PREFIX/app/hoc.js"
	write_gemini_js "$PREFIX/app/gemini.js"
	write_package_json "$PREFIX/app/package.json"
	if [ -n "${LF2_NODE_MODULES_FROM:-}" ]; then
		rm -rf "$PREFIX/app/node_modules"
		cp -r "$LF2_NODE_MODULES_FROM" "$PREFIX/app/node_modules"
	else
		(cd "$PREFIX/app" && PATH="$PREFIX/node/bin:$PATH" npm install --omit=dev --no-audit --no-fund --loglevel=error </dev/null) ||
			fail "npm install loi. Kiem tra VPS co vao duoc Internet khong."
	fi
	chmod -R a+rX "$PREFIX/app"
}

data_ok() { # file
	[ -f "$1" ] && [ "$(stat -c %s "$1")" = "$LF2_DATA_SIZE" ] &&
		[ "$(sha256sum "$1" | cut -d ' ' -f 1)" = "$LF2_DATA_SHA256" ]
}

# Keeps the LF2 installer in $PREFIX/data for the relay to serve; HAVE_DATA=1 when it is there.
# Never fatal: without it the game page downloads from archive.org as before.
install_game_data() {
	local target=$PREFIX/data/lf2-installer.data url work
	HAVE_DATA=0
	mkdir -p "$PREFIX/data"
	if data_ok "$target"; then
		HAVE_DATA=1
		info "Du lieu game da co san"
		return 0
	fi
	work=$(mktemp -d)
	for url in $LF2_DATA_URLS; do
		info "Tai tu $(printf '%s' "$url" | cut -d / -f 3) ..."
		if fetch "$url" "$work/lf2" 2>/dev/null && data_ok "$work/lf2"; then
			install -m 0644 "$work/lf2" "$target"
			HAVE_DATA=1
			break
		fi
		info "  khong duoc, thu nguon khac"
		rm -f "$work/lf2"
	done
	rm -rf "$work"
	if [ "$HAVE_DATA" = 1 ]; then
		info "Du lieu game da luu tren VPS"
	else
		info "Chua tai duoc du lieu game; trang game se tai tu archive.org nhu truoc."
	fi
	chmod a+rx "$PREFIX/data"
}

install_caddy() {
	local work archive
	work=$(mktemp -d)
	archive="caddy_${CADDY_VERSION}_linux_${CADDY_ARCH}.tar.gz"
	info "Tai $archive"
	fetch "$CADDY_RELEASES/v$CADDY_VERSION/$archive" "$work/$archive" || fail "Khong tai duoc Caddy."
	fetch "$CADDY_RELEASES/v$CADDY_VERSION/caddy_${CADDY_VERSION}_checksums.txt" "$work/checksums.txt" ||
		fail "Khong tai duoc checksum cua Caddy."
	(cd "$work" && grep " $archive\$" checksums.txt | sha512sum -c - >/dev/null) || fail "Caddy tai ve bi loi (checksum sai)."
	tar -xzf "$work/$archive" -C "$work" caddy
	mkdir -p "$PREFIX/bin"
	install -m 0755 "$work/caddy" "$PREFIX/bin/caddy"
	rm -rf "$work"
	CADDY_USER=lf2caddy
	if ! command -v setcap >/dev/null 2>&1 || ! setcap 'cap_net_bind_service=+ep' "$PREFIX/bin/caddy" 2>/dev/null; then
		CADDY_USER=root # without setcap, only root may listen on ports 80 and 443
	fi
	mkdir -p "$PREFIX/caddy-data" "$PREFIX/caddy-config"
	[ "$CADDY_USER" = root ] || chown -R lf2caddy: "$PREFIX/caddy-data" "$PREFIX/caddy-config"
	write_caddyfile "$PREFIX/Caddyfile"
	info "Caddy $CADDY_VERSION da san sang (chay bang tai khoan $CADDY_USER)"
}

# Caddy's configuration for $DOMAIN in $CADDY_MODE. "full": ports 80 (redirects, HTTP challenge)
# and 443. "tls-only": port 443 alone, the certificate through the TLS-ALPN challenge, so another
# web server keeps port 80. Certificates come from Let's Encrypt; the tests set LF2_ACME_DIR and
# LF2_ACME_ROOT to use a local test CA instead.
write_caddyfile() { # file
	{
		printf '# Written by install-vps.sh (%s). HTTPS for the OpenLF2 relay; the certificate renews by itself.\n' "$CADDY_MODE"
		printf '{\n\tadmin off\n'
		[ "$CADDY_MODE" != tls-only ] || printf '\tauto_https disable_redirects\n'
		printf '}\n\n%s {\n\ttls {\n\t\tissuer acme {\n' "$DOMAIN"
		[ -z "${LF2_ACME_DIR:-}" ] || printf '\t\t\tdir %s\n' "$LF2_ACME_DIR"
		[ -z "${LF2_ACME_ROOT:-}" ] || printf '\t\t\ttrusted_roots %s\n' "$LF2_ACME_ROOT"
		[ "$CADDY_MODE" != tls-only ] || printf '\t\t\tdisable_http_challenge\n'
		printf '\t\t}\n\t}\n\treverse_proxy 127.0.0.1:%s\n}\n' "$RELAY_PORT"
	} >"$1"
}

ensure_user() { # name home
	if ! id -u "$1" >/dev/null 2>&1; then
		useradd --system --no-create-home --home-dir "$2" --shell /sbin/nologin "$1"
	fi
}

write_units() {
	write_relay_unit
	[ "$CADDY_MODE" = apache ] || write_caddy_unit
}

# The key for uploading mods at /admin: the one an earlier run made (or ADMIN_KEY=...), else a new one.
# It lives in $PREFIX/relay.env, readable by root only (the service reads it before dropping to lf2relay).
keep_admin_key() {
	if [ -z "${ADMIN_KEY:-}" ] && [ -f "$PREFIX/relay.env" ]; then
		ADMIN_KEY=$(sed -n 's/^ADMIN_KEY=//p' "$PREFIX/relay.env" | head -n 1 || true)
	fi
	if [ -z "${ADMIN_KEY:-}" ]; then
		ADMIN_KEY=$(od -An -N 12 -tx1 /dev/urandom | tr -d ' \n')
	fi
	case "$ADMIN_KEY" in
	*[!A-Za-z0-9._-]* | ?????? | ????? | ???? | ??? | ?? | ?) fail "ADMIN_KEY chi gom chu, so, dau . _ - va dai it nhat 7 ky tu." ;;
	esac
}

write_relay_env() {
	(umask 077 && printf 'ADMIN_KEY=%s\n' "$ADMIN_KEY" >"$PREFIX/relay.env")
	install -d -m 755 "$PREFIX/data"
	install -d -m 755 -o lf2relay -g lf2relay "$PREFIX/data/packs" 2>/dev/null || install -d -m 755 "$PREFIX/data/packs"
	chown lf2relay "$PREFIX/data/packs" 2>/dev/null || true
}

# A rerun keeps the game pages an earlier run allowed, unless it says otherwise (ALLOWED_ORIGINS= clears).
keep_allowed_origins() {
	[ -z "${ALLOWED_ORIGINS+set}" ] || return 0
	ALLOWED_ORIGINS=$(sed -n 's/^Environment="ALLOWED_ORIGINS=\(.*\)"$/\1/p' "$SYSTEMD_DIR/lf2-relay.service" 2>/dev/null | head -n 1 || true)
}

write_relay_unit() {
	cat >"$SYSTEMD_DIR/lf2-relay.service" <<EOF
# Written by install-vps.sh
[Unit]
Description=OpenLF2 online relay
After=network-online.target
Wants=network-online.target

[Service]
User=lf2relay
WorkingDirectory=$PREFIX/app
Environment="PORT=$RELAY_PORT"
Environment="HOST=127.0.0.1"
Environment="TRUST_PROXY=1"
Environment="ALLOWED_ORIGINS=${ALLOWED_ORIGINS:-}"
Environment="INSTALLER_FILE=$PREFIX/data/lf2-installer.data"
Environment="PACKS_DIR=$PREFIX/data/packs"
EnvironmentFile=-$PREFIX/relay.env
ExecStart=$PREFIX/node/bin/node $PREFIX/app/server.js
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}

write_caddy_unit() {
	cat >"$SYSTEMD_DIR/lf2-caddy.service" <<EOF
# Written by install-vps.sh
[Unit]
Description=HTTPS for the OpenLF2 relay (Caddy)
After=network-online.target lf2-relay.service
Wants=network-online.target

[Service]
User=$CADDY_USER
Environment="HOME=$PREFIX/caddy-data"
Environment="XDG_DATA_HOME=$PREFIX/caddy-data"
Environment="XDG_CONFIG_HOME=$PREFIX/caddy-config"
ExecStart=$PREFIX/bin/caddy run --config $PREFIX/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}

# The ports Caddy needs in $CADDY_MODE, as words for messages.
caddy_ports() {
	if [ "$CADDY_MODE" = tls-only ]; then printf 'cong 443'; else printf 'cong 80 va 443'; fi
}

open_firewall() {
	if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
		if [ "$CADDY_MODE" = tls-only ]; then
			firewall-cmd --quiet --permanent --add-service=https
		else
			firewall-cmd --quiet --permanent --add-service=http --add-service=https
		fi
		firewall-cmd --quiet --reload
		info "Da mo $(caddy_ports) tren firewalld"
	elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
		[ "$CADDY_MODE" = tls-only ] || ufw allow 80/tcp >/dev/null
		ufw allow 443/tcp >/dev/null
		info "Da mo $(caddy_ports) tren ufw"
	else
		info "Khong thay firewalld/ufw dang chay, bo qua"
	fi
}

wait_for() { # url seconds [extra curl options]
	local url=$1 seconds=$2 waited=0
	shift 2
	while [ "$waited" -lt "$seconds" ]; do
		if curl -fsS --max-time 5 "$@" -o /dev/null "$url" 2>/dev/null; then
			return 0
		fi
		sleep 3
		waited=$((waited + 3))
	done
	return 1
}

# The program holding TCP port $2 in the `ss -ltnp` output $1, unless it is this relay's own Caddy
# from an earlier run. Empty when the port is free.
other_owner() { # ss-output port
	local owner
	owner=$(printf '%s\n' "$1" | port_owner "$2" || true)
	if [ "$owner" = caddy ] && "$SYSTEMCTL" is-active --quiet lf2-caddy.service 2>/dev/null; then
		owner=""
	fi
	printf '%s' "$owner"
}

# Sets CADDY_MODE: "apache" with APACHE_SITE (behind that Apache website, no Caddy); otherwise "full"
# when ports 80 and 443 are free, "tls-only" when another program keeps port 80 (it is left alone).
# Stops with an explanation when port 443 is taken.
check_ports() {
	local listening="" owner80="" owner443=""
	CADDY_MODE=full
	if command -v ss >/dev/null 2>&1; then
		listening=$(ss -ltnp 2>/dev/null || true)
		owner80=$(other_owner "$listening" 80)
		owner443=$(other_owner "$listening" 443)
	fi
	if [ -n "$APACHE_SITE" ]; then
		APACHE_SITE=$(normalize_site "$APACHE_SITE")
		if ! [[ $APACHE_SITE =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || is_ipv4 "$APACHE_SITE"; then
			fail "APACHE_SITE=\"$APACHE_SITE\" khong phai ten mien (vi du dung: APACHE_SITE=example.com). Chua co gi bi thay doi."
		fi
		if [ -n "$listening" ] && [ "$owner443" != httpd ]; then
			fail "APACHE_SITE chi dung khi Apache (httpd) dang chay website o cong 443; o day cong 443 ${owner443:-chua co ai dung}. Chua co gi bi thay doi."
		fi
		CADDY_MODE=apache
		info "Di chung website https://$APACHE_SITE cua Apache (httpd), khong dong toi cac file cua website"
		return 0
	fi
	[ -z "$owner443" ] || port_443_taken "$owner443"
	if [ -n "$owner80" ]; then
		CADDY_MODE=tls-only
		info "Cong 80 dang do \"$owner80\" dung: giu nguyen, khong dong cham toi."
		info "Relay se chi dung cong 443."
	fi
}

port_443_taken() { # owner
	local example=""
	{
		printf '\n[LOI] Cong 443 (HTTPS) dang duoc chuong trinh "%s" dung.\n' "$1"
		printf '      Relay can rieng cong 443, nen chua cai duoc. Chua co gi bi thay doi.\n'
		if [ "$1" = httpd ] && command -v "$HTTPD" >/dev/null 2>&1; then
			printf '      Website ma httpd dang chay:\n'
			"$HTTPD" -S 2>/dev/null | grep -oE '(namevhost|default server) [^ ]+' | awk '{print "         " $NF}' | sort -u || true
			example=$("$HTTPD" -S 2>/dev/null | apache_https_names | grep -vE '^[0-9.]+$' | head -n 1 || true)
			printf '      - Neu chu website dong y cho relay di chung website (qua Apache, khong sua\n'
			printf '        file nao cua website): chay lai lenh cai dat voi APACHE_SITE=<ten website>\n'
			printf '        dat truoc chu bash, vi du:  ... | APACHE_SITE=%s bash\n' "${example:-ten-website.com}"
		fi
		case "$1" in
		httpd | nginx | apache2)
			printf '      - Neu ban KHONG dung website nay, tat no bang 2 lenh:\n'
			printf '            systemctl stop %s\n' "$1"
			printf '            systemctl disable %s\n' "$1"
			printf '        roi chay lai lenh cai dat.\n'
			printf '      - Neu ban CO dung: gui toan bo thong bao nay cho nguoi huong dan ban.\n'
			;;
		*) printf '      Gui toan bo thong bao nay cho nguoi huong dan ban.\n' ;;
		esac
	} >&2
	exit 1
}

# --- Behind an existing Apache website (CADDY_MODE=apache) -------------------------------------------

# True when Apache serves HTTPS for $1, reading `httpd -S` on stdin (names, aliases, default servers).
apache_serves_https() { # site
	awk -v site="$1" '
		$1 ~ /:443$/ { in443 = 1; if ($2 == site) found = 1; next }
		$1 ~ /:[0-9]+$/ { in443 = 0; next }
		in443 && $1 == "port" && $2 == "443" && $3 == "namevhost" && $4 == site { found = 1 }
		in443 && $1 == "default" && $2 == "server" && $3 == site { found = 1 }
		in443 && $1 == "alias" && $2 == site { found = 1 }
		END { exit found ? 0 : 1 }'
}

# The names Apache serves over HTTPS, from `httpd -S` on stdin.
apache_https_names() {
	awk '
		$1 ~ /:443$/ { in443 = 1; if ($2 != "is") print $2; next }
		$1 ~ /:[0-9]+$/ { in443 = 0; next }
		in443 && $1 == "port" && $3 == "namevhost" { print $4 }
		in443 && $1 == "alias" { print $2 }' | sort -u
}

# True when `httpd -M` on stdin lists module $1.
apache_has_module() { # module
	grep -qE "^[[:space:]]*$1[[:space:]]"
}

# Where to reach Apache's port 443 from this machine, from `ss -ltn(p)` output: 127.0.0.1 when it
# listens on every address (the usual "Listen 443"), else the first IPv4 address it listens on.
apache_listen_address() { # ss-output
	printf '%s\n' "$1" | awk '
		NR > 1 && $4 ~ /:443$/ {
			address = substr($4, 1, length($4) - 4)
			if (address == "*" || address == "0.0.0.0" || address == "::" || address == ":::" || address == "[::]") { wildcard = 1 }
			else if (first == "" && address ~ /^[0-9.]+$/) { first = address }
		}
		END { print (wildcard || first == "") ? "127.0.0.1" : first }'
}

# A free local port for the relay behind Apache, from `ss -ltnp` output. With SELinux enforcing,
# Apache may connect only to ports labelled http_port_t; 8008 and 8009 are, and are rarely used.
pick_relay_port() { # ss-output
	local candidates="8787 8008 8009 18787" port
	[ "$(getenforce 2>/dev/null || true)" != Enforcing ] || candidates="8008 8009"
	for port in $candidates; do
		if [ -z "$(printf '%s\n' "$1" | port_owner "$port" || true)" ]; then
			printf '%s' "$port"
			return 0
		fi
	done
	return 1
}

# "https://Example.com/x" -> "example.com": the site name as Apache knows it, however it was pasted.
normalize_site() { # site
	local site=${1#*://}
	site=${site%%/*}
	site=${site%%:*}
	printf '%s' "$site" | tr 'A-Z' 'a-z'
}

# The IPv4 addresses that players' browsers get for name $1, one per line (none when it has none):
# from public DNS over HTTPS (Google, then Cloudflare), else dig, else this machine's resolver.
site_addresses() { # name
	local answer address
	if [ -n "${LF2_SITE_ADDRESSES+set}" ]; then # tests
		for address in $LF2_SITE_ADDRESSES; do printf '%s\n' "$address"; done
		return 0
	fi
	answer=$(curl -fsS --max-time 10 "https://dns.google/resolve?name=$1&type=A" 2>/dev/null ||
		curl -fsS --max-time 10 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$1&type=A" 2>/dev/null ||
		true)
	case "$answer" in
	*'"Status"'*)
		printf '%s' "$answer" | grep -oE '"data": *"[0-9]+(\.[0-9]+){3}"' | grep -oE '[0-9]+(\.[0-9]+){3}' | sort -u || true
		return 0
		;;
	esac
	if command -v dig >/dev/null 2>&1; then
		dig +short A "$1" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u || true
		return 0
	fi
	getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u || true
}

# This machine's IPv4 addresses, one per line: its public one ($1) and its network interfaces'.
own_addresses() { # public-ip
	{
		[ -z "$1" ] || printf '%s\n' "$1"
		if command -v ip >/dev/null 2>&1; then
			ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d / -f 1
		else
			hostname -I 2>/dev/null | tr ' ' '\n'
		fi
	} | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u || true
}

# Reads the site and port a previous installation in Apache mode used, so a rerun keeps them.
load_apache_state() {
	local key value
	[ -f "$PREFIX/apache-site" ] || return 0
	while IFS='=' read -r key value; do
		case "$key" in
		APACHE_SITE) [ -n "$APACHE_SITE" ] || APACHE_SITE=$value ;;
		RELAY_PORT) SAVED_RELAY_PORT=$value ;;
		esac
	done <"$PREFIX/apache-site"
}

save_apache_state() {
	printf 'APACHE_SITE=%s\nRELAY_PORT=%s\n' "$APACHE_SITE" "$RELAY_PORT" >"$PREFIX/apache-site"
}

# Checks everything before anything is installed: the site, Apache's modules, our file, a port.
apache_preflight() {
	local vhosts modules module listening owner own address
	command -v "$HTTPD" >/dev/null 2>&1 || fail "Khong tim thay Apache (lenh $HTTPD) tren may nay. Chua co gi bi thay doi."
	[ -d "$(dirname "$APACHE_CONF")" ] || fail "Khong thay thu muc cau hinh $(dirname "$APACHE_CONF") cua Apache. Chua co gi bi thay doi."
	vhosts=$("$HTTPD" -S 2>/dev/null || true)
	if ! printf '%s\n' "$vhosts" | apache_serves_https "$APACHE_SITE"; then
		{
			printf '\n[LOI] Apache khong co website HTTPS ten "%s". Chua co gi bi thay doi.\n' "$APACHE_SITE"
			printf '      Cac website HTTPS cua Apache:\n'
			printf '%s\n' "$vhosts" | apache_https_names | sed 's/^/         /'
			printf '      Chay lai lenh voi APACHE_SITE= mot ten o tren (ten mien, khong phai so IP).\n'
		} >&2
		exit 1
	fi
	modules=$("$HTTPD" -M 2>/dev/null || true)
	for module in proxy_module proxy_http_module proxy_wstunnel_module; do
		printf '%s\n' "$modules" | apache_has_module "$module" ||
			fail "Apache chua bat module $module, ma relay can. Chua co gi bi thay doi. Gui thong bao nay cho nguoi huong dan ban."
	done
	if [ -f "$APACHE_CONF" ] && ! grep -q 'Written by install-vps.sh' "$APACHE_CONF"; then
		fail "Da co file $APACHE_CONF khong do trinh cai dat nay tao; khong ghi de. Chua co gi bi thay doi."
	fi
	listening=$(ss -ltnp 2>/dev/null || true)
	if [ -n "$SAVED_RELAY_PORT" ]; then
		owner=$(printf '%s\n' "$listening" | port_owner "$SAVED_RELAY_PORT" || true)
		case "$owner" in "" | node) RELAY_PORT=$SAVED_RELAY_PORT ;; *) SAVED_RELAY_PORT="" ;; esac
	fi
	if [ -z "$SAVED_RELAY_PORT" ]; then
		RELAY_PORT=$(pick_relay_port "$listening") ||
			fail "Khong con cong trong cho relay (8008, 8009...). Chua co gi bi thay doi. Gui thong bao nay cho nguoi huong dan ban."
	fi
	APACHE_ADDRESS=$(apache_listen_address "$listening")
	# Where players' browsers will go for the site: this server, or (through a CDN) maybe not.
	SERVER_IP=$(public_ip || true)
	SITE_ADDRESSES=$(site_addresses "$APACHE_SITE" | tr '\n' ' ' | sed 's/ *$//')
	[ -n "$SITE_ADDRESSES" ] ||
		fail "Ten mien $APACHE_SITE chua tro ve dia chi IP nao (khong tim thay ban ghi DNS). Chua co gi bi thay doi."
	own=$(own_addresses "$SERVER_IP")
	SITE_HERE=0
	for address in $SITE_ADDRESSES; do
		if printf '%s\n' "$own" | grep -qxF "$address"; then SITE_HERE=1; fi
	done
	if [ "$SITE_HERE" = 1 ]; then
		info "Ten mien $APACHE_SITE tro ve VPS nay ($SITE_ADDRESSES)"
	else
		info "Ten mien $APACHE_SITE tro toi $SITE_ADDRESSES, khong phai IP cua VPS nay (${SERVER_IP:-khong ro});"
		info "co the qua CDN (vi du Cloudflare): se kiem tra lai sau khi noi relay."
	fi
	info "Relay se o 127.0.0.1:$RELAY_PORT, Apache chuyen https://$APACHE_SITE$APACHE_PATH/ toi do"
}

apache_conf_text() {
	cat <<EOF
# Written by install-vps.sh for the OpenLF2 relay (service lf2-relay).
# https://$APACHE_SITE$APACHE_PATH/ (the same path on this server's other sites too) goes to the relay on
# 127.0.0.1:$RELAY_PORT; its WebSocket is $APACHE_PATH/relay. Nothing else of the sites changes.
# To undo: delete this file and run "systemctl reload $APACHE_SERVICE", or run the installer with --uninstall.
# disablereuse: Apache 2.4.6 (CentOS 7) would otherwise keep a finished WebSocket's connection open and
# send the next player's handshake down it.
<IfModule mod_proxy.c>
	ProxyPass "$APACHE_PATH/relay" "ws://127.0.0.1:$RELAY_PORT/relay" retry=0 disablereuse=On
	ProxyPass "$APACHE_PATH/" "http://127.0.0.1:$RELAY_PORT/" retry=0 disablereuse=On
	ProxyPassReverse "$APACHE_PATH/" "http://127.0.0.1:$RELAY_PORT/"
</IfModule>
EOF
}

# Plays two short rounds through the relay's WebSocket at $1 (wss://site/path/relay), reached at
# address $2 (the TLS name stays the URL's), as a page from origin $3 (may be empty), in rooms $4 and
# $4+1: a host and a guest pair, bytes pass both ways, the guest leaves and the host is told. Two rounds,
# because a web server that reuses a finished WebSocket's connection fails only the second. Prints what
# went wrong, if anything.
ws_check() { # url address origin room
	NODE_PATH="$PREFIX/app/node_modules" "$PREFIX/node/bin/node" -e '
		const WebSocket = require("ws");
		const [base, address, origin, firstRoom] = process.argv.slice(1);
		const family = address.includes(":") ? 6 : 4;
		const lookup = (host, options, callback) =>
			options && options.all ? callback(null, [{ address, family }]) : callback(null, address, family);
		const options = { lookup, rejectUnauthorized: false, handshakeTimeout: 10000 };
		if (origin) options.origin = origin;
		const fail = (problem) => { console.log(problem); process.exit(1); };
		setTimeout(() => fail("timeout"), 40000);
		function open(role, room) {
			const ws = new WebSocket(base + "?role=" + role + "&room=" + room, options);
			const got = { texts: [], bytes: 0, close: "" };
			ws.on("message", (data, binary) => {
				if (binary) { got.bytes += data.length; return; }
				let message = {};
				try { message = JSON.parse(String(data)); } catch (error) { message.t = "? " + String(data).slice(0, 60); }
				got.texts.push(message.t);
			});
			ws.on("unexpected-response", (request, response) => fail(role + ": HTTP " + response.statusCode));
			ws.on("close", (code, reason) => { got.close = code + " " + String(reason || ""); });
			ws.on("error", (error) => fail(role + ": " + error.message));
			return { ws, got };
		}
		const until = (problem, test) => new Promise((resolve) => {
			const started = Date.now();
			const tick = () => (test() ? resolve() : Date.now() - started > 8000 ? fail(problem) : setTimeout(tick, 20));
			tick();
		});
		async function round(room) {
			const host = open("host", room);
			await until("host: no answer", () => host.got.texts.length || host.got.close);
			if (host.got.texts[0] !== "waiting") fail("host: " + (host.got.close ? "closed " + host.got.close : host.got.texts[0]));
			const guest = open("join", room);
			await until("no pairing", () => host.got.texts.includes("paired") && guest.got.texts.includes("paired"));
			host.ws.send(Buffer.from([1, 2, 3, 4]));
			guest.ws.send(Buffer.from([5, 6, 7]));
			await until("bytes did not pass", () => guest.got.bytes === 4 && host.got.bytes === 3);
			guest.ws.close();
			await until("host not told that the guest left", () => host.got.close);
			if (host.got.close.indexOf("4006") !== 0) fail("host closed " + host.got.close);
		}
		(async () => {
			await round(firstRoom);
			await round(String(Number(firstRoom) + 1));
			process.exit(0);
		})();
	' "$1" "$2" "${3:-}" "$4"
}

# Checks the relay through Apache (HTTP, then WebSocket). Prints what went wrong, if anything.
apache_verify() {
	local base="https://$APACHE_SITE$APACHE_PATH" body="" waited=0 room reason origin
	# -k: the check is about the route through Apache; the site's own certificate is not our business,
	# and an old CA bundle on this machine may not know its issuer.
	while [ "$waited" -lt 20 ]; do
		body=$(curl -sS --max-time 5 -k --noproxy '*' --resolve "$APACHE_SITE:443:$APACHE_ADDRESS" "$base/healthz" 2>&1 || true)
		case "$body" in *'"ok":true'*) break ;; esac
		sleep 2
		waited=$((waited + 2))
	done
	case "$body" in
	*'"ok":true'*) ;;
	*)
		printf '%s/healthz tra ve: %s' "$base" "$(printf '%s' "$body" | head -c 200 | tr '\n' ' ')"
		return 1
		;;
	esac
	room=$(printf '9%011d' "$((RANDOM * 32768 + RANDOM))")
	# With ALLOWED_ORIGINS the relay only answers those pages, so the check comes as the first of them.
	origin=$(printf '%s' "${ALLOWED_ORIGINS:-}" | cut -d , -f 1 | tr -d '[:space:]')
	if ! reason=$(ws_check "wss://$APACHE_SITE$APACHE_PATH/relay" "$APACHE_ADDRESS" "$origin" "$room"); then
		printf 'WebSocket qua Apache khong chay (%s)' "$reason"
		return 1
	fi
}

# Checks the relay the way players reach it: $APACHE_SITE at each address public DNS gives for it.
# Prints what went wrong, if anything.
apache_public_check() {
	local address work status server port=${LF2_PUBLIC_PORT:-443}
	work=$(mktemp -d)
	for address in $SITE_ADDRESSES; do
		status=$(curl -sS --connect-timeout 5 --max-time 10 -k --noproxy '*' --resolve "$APACHE_SITE:$port:$address" \
			-D "$work/headers" -o "$work/body" -w '%{http_code}' "https://$APACHE_SITE:$port$APACHE_PATH/healthz" 2>"$work/error" || true)
		if grep -q '"ok":true' "$work/body" 2>/dev/null; then continue; fi
		server=$(grep -i '^server:' "$work/headers" 2>/dev/null | head -n 1 | cut -d : -f 2- | tr -d '\r' | sed 's/^ *//' || true)
		if [ "${status:-000}" = 000 ]; then
			printf '%s: %s' "$address" "$(head -c 160 "$work/error" | tr '\n' ' ')"
		else
			printf '%s tra ve HTTP %s%s' "$address" "$status" "${server:+, may chu: $server}"
		fi
		rm -rf "$work"
		return 1
	done
	rm -rf "$work"
}

apache_reload() {
	"$SYSTEMCTL" reload "$APACHE_SERVICE"
}

# Puts the relay behind Apache: writes $APACHE_CONF, checks Apache's whole configuration, reloads it
# gracefully, and checks the relay through it. On any failure the file is removed (or the previous one
# restored) and Apache reloaded as it was, so the websites keep running as before.
apache_apply() {
	local previous="" log problem=""
	log=$(mktemp)
	if [ -f "$APACHE_CONF" ]; then
		previous=$(mktemp)
		cp "$APACHE_CONF" "$previous"
	fi
	apache_conf_text >"$APACHE_CONF"
	chmod 0644 "$APACHE_CONF"
	if ! "$APACHECTL" configtest >"$log" 2>&1; then
		apache_undo "$previous" 0
		{
			printf '\n[LOI] Apache bao loi cau hinh; da go file vua them, website khong bi anh huong.\n'
			sed 's/^/      /' "$log"
			printf '      Gui toan bo thong bao nay cho nguoi huong dan ban.\n'
		} >&2
		rm -f "$log"
		exit 1
	fi
	if ! apache_reload >"$log" 2>&1; then
		apache_undo "$previous" 1
		{
			printf '\n[LOI] Apache khong nap lai duoc; da go file vua them.\n'
			sed 's/^/      /' "$log"
			printf '      Gui toan bo thong bao nay cho nguoi huong dan ban.\n'
		} >&2
		rm -f "$log"
		exit 1
	fi
	rm -f "$log"
	info "Apache da nap them file $APACHE_CONF (nap lai nhe, website van chay)"
	problem=$(apache_verify) || true
	if [ -n "$problem" ]; then
		apache_undo "$previous" 1
		{
			printf '\n[LOI] Relay chua di qua Apache duoc: %s\n' "$problem"
			printf '      Da go file vua them va nap lai cau hinh cu; website khong bi anh huong.\n'
			if [ "$(getenforce 2>/dev/null || true)" = Enforcing ]; then
				printf '      (SELinux dang bat.)\n'
			fi
			printf '      Gui toan bo thong bao nay cho nguoi huong dan ban.\n'
		} >&2
		exit 1
	fi
	info "Da kiem tra: https://$APACHE_SITE$APACHE_PATH/ chuyen toi relay (ca HTTP va WebSocket)"
	if ! problem=$(apache_public_check); then
		if [ "$SITE_HERE" = 1 ]; then
			# The name leads here; this machine may just not reach itself by its public address.
			info "Ghi chu: tu VPS chua mo duoc relay qua dia chi cong khai ($problem);"
			info "hay mo https://$APACHE_SITE$APACHE_PATH/healthz tren trinh duyet cua ban de kiem tra."
		else
			apache_undo "$previous" 1
			{
				printf '\n[LOI] Ten mien %s dang tro toi may chu khac (%s), khong phai VPS nay (%s).\n' \
					"$APACHE_SITE" "$SITE_ADDRESSES" "${SERVER_IP:-khong ro IP}"
				printf '      Nguoi choi mo %s se vao may chu kia, khong toi duoc relay tren VPS nay.\n' "$APACHE_SITE"
				printf '      (%s)\n' "$problem"
				printf '      Da go file vua them va nap lai cau hinh cu; website khong bi anh huong.\n'
				printf '      Gui toan bo thong bao nay cho nguoi huong dan ban.\n'
			} >&2
			exit 1
		fi
	elif [ "$SITE_HERE" = 0 ]; then
		info "Da kiem tra qua dia chi cong khai cua $APACHE_SITE ($SITE_ADDRESSES): relay tra loi dung"
	fi
	rm -f "${previous:-/nonexistent}"
}

# Undoes apache_apply after a failure: the previous file back (or ours removed), Apache reloaded when it
# had loaded ours, and on a first installation the relay stopped again, so the server is as it was.
apache_undo() { # previous-copy reloaded(0/1)
	apache_restore "$1"
	[ "$2" = 0 ] || apache_reload >/dev/null 2>&1 || true
	if [ -z "$1" ]; then
		"$SYSTEMCTL" stop lf2-relay.service >/dev/null 2>&1 || true
		"$SYSTEMCTL" disable lf2-relay.service >/dev/null 2>&1 || true
	fi
}

apache_restore() { # copy of the previous file, or empty when there was none
	if [ -n "$1" ]; then
		cp "$1" "$APACHE_CONF"
		rm -f "$1"
	else
		rm -f "$APACHE_CONF"
	fi
}

# Removes the relay's Apache file, if this installer wrote one, and reloads Apache.
apache_unconfigure() {
	[ -f "$APACHE_CONF" ] && grep -q 'Written by install-vps.sh' "$APACHE_CONF" || return 0
	rm -f "$APACHE_CONF"
	if "$APACHECTL" configtest >/dev/null 2>&1 && apache_reload >/dev/null 2>&1; then
		info "Da go $APACHE_CONF khoi Apache va nap lai"
	else
		info "Da xoa $APACHE_CONF; hay chay: systemctl reload $APACHE_SERVICE"
	fi
}

uninstall() {
	say "Go relay"
	apache_unconfigure
	"$SYSTEMCTL" stop lf2-caddy.service lf2-relay.service 2>/dev/null || true
	"$SYSTEMCTL" disable lf2-caddy.service lf2-relay.service >/dev/null 2>&1 || true
	rm -f "$SYSTEMD_DIR/lf2-caddy.service" "$SYSTEMD_DIR/lf2-relay.service"
	"$SYSTEMCTL" daemon-reload || true
	rm -rf "$PREFIX"
	userdel lf2relay 2>/dev/null || true
	userdel lf2caddy 2>/dev/null || true
	info "Xong. (Cong 80 va 443 tren tuong lua van mo; dong lai neu ban muon.)"
}

main() {
	if [ "${1:-}" = --uninstall ]; then
		[ "$(id -u)" -eq 0 ] || fail "Hay chay bang tai khoan root."
		uninstall
		return
	fi

	say "Kiem tra may chu (trinh cai dat phien ban $INSTALLER_VERSION)"
	[ "$(id -u)" -eq 0 ] || fail "Hay chay bang tai khoan root (dang nhap root, hoac: ... | sudo bash)."
	[ -d /run/systemd/system ] || [ -n "${LF2_TEST_MODE:-}" ] || fail "May chu nay khong dung systemd."
	local os="Linux"
	if [ -r /etc/os-release ]; then
		os=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-Linux}")
	fi
	info "He dieu hanh: $os"
	case "$(uname -m)" in
	x86_64 | amd64) NODE_ARCH=x64 CADDY_ARCH=amd64 ;;
	aarch64 | arm64) NODE_ARCH=arm64 CADDY_ARCH=arm64 ;;
	*) fail "Kien truc $(uname -m) chua duoc ho tro." ;;
	esac
	load_apache_state
	check_ports
	keep_allowed_origins
	[ -z "$ALLOWED_ORIGINS" ] || info "Chi trang game o $ALLOWED_ORIGINS duoc dung relay"
	keep_admin_key

	if [ "$CADDY_MODE" = apache ]; then
		apache_preflight
	elif [ -z "${DOMAIN:-}" ]; then
		local ip
		ip=$(public_ip || true)
		[ -n "$ip" ] || fail "Khong tim duoc dia chi IP cong khai cua VPS. Thu lai, hoac chay voi DOMAIN=ten-mien-cua-ban."
		DOMAIN=$(sslip_name "$ip")
		info "IP cong khai: $ip  ->  ten mien: $DOMAIN"
	else
		info "Ten mien: $DOMAIN"
	fi

	say "Cai Node.js"
	mkdir -p "$PREFIX"
	install_node

	say "Cai relay"
	ensure_user lf2relay "$PREFIX/app"
	[ "$CADDY_MODE" = apache ] || ensure_user lf2caddy "$PREFIX/caddy-data"
	install_app
	write_relay_env
	info "Relay da cai vao $PREFIX/app"

	say "Luu du lieu game LF2 tren VPS (khoang 30 MB)"
	install_game_data

	if [ "$CADDY_MODE" != apache ]; then
		say "Cai Caddy (HTTPS)"
		install_caddy

		say "Mo $(caddy_ports)"
		open_firewall
	fi

	say "Khoi dong dich vu"
	write_units
	"$SYSTEMCTL" daemon-reload
	if [ "$CADDY_MODE" = apache ]; then
		"$SYSTEMCTL" enable lf2-relay.service >/dev/null 2>&1 ||
			fail "Khong bat duoc dich vu. Gui thong bao nay cho nguoi huong dan ban."
	else
		"$SYSTEMCTL" enable lf2-relay.service lf2-caddy.service >/dev/null 2>&1 ||
			fail "Khong bat duoc dich vu. Gui thong bao nay cho nguoi huong dan ban."
	fi
	"$SYSTEMCTL" restart lf2-relay.service
	wait_for "http://127.0.0.1:$RELAY_PORT/healthz" 30 --noproxy '*' ||
		fail "Relay khong chay. Xem loi bang lenh: journalctl -u lf2-relay -n 30 --no-pager"
	info "Relay dang chay"

	if [ "$CADDY_MODE" = apache ]; then
		say "Noi relay vao website $APACHE_SITE (Apache)"
		apache_apply
		save_apache_state
		finish_apache
		return 0
	fi
	"$SYSTEMCTL" restart lf2-caddy.service
	info "Dang lay chung chi HTTPS cho $DOMAIN (co the mat 1-2 phut)..."
	# (bash 4.2 on CentOS 7 treats an empty array as unset under set -u, so no array here)
	local strict=--fail
	[ -z "${LF2_TEST_MODE:-}" ] || strict=-k
	if ! wait_for "https://$DOMAIN/healthz" 150 "$strict"; then
		if wait_for "https://$DOMAIN/healthz" 6 -k; then
			info "HTTPS da chay, nhung may chu nay (he dieu hanh cu) chua tin chung chi moi."
			info "Hay mo https://$DOMAIN/healthz tren trinh duyet cua ban de kiem tra."
		else
			{
				printf '\n[LOI] Chua lay duoc chung chi HTTPS cho %s.\n' "$DOMAIN"
				printf '      Thuong la do tuong lua cua nha cung cap VPS chan %s:\n' "$(caddy_ports)"
				printf '      vao trang quan ly VPS, mo %s (TCP), roi chay lai lenh cai dat.\n' "$(caddy_ports)"
				printf '      Neu van loi, gui toan bo thong bao nay cho nguoi huong dan ban.\n'
				caddy_errors
			} >&2
			exit 1
		fi
	fi

	cat <<EOF

============================================================
  XONG! Dia chi relay cua ban:

      wss://$DOMAIN/relay

  Dan dia chi nay vao o "Relay" trong khung "Online play"
  tren trang game. Kiem tra nhanh: mo https://$DOMAIN/healthz
  tren trinh duyet, thay {"ok":true,...} la dung.

  Tai ban mod len relay:  https://$DOMAIN/admin
  Hoc tang cuong nhieu may: https://$DOMAIN/hoc
  Gemini choi cung:        https://$DOMAIN/gemini
  Ma quan tri (ADMIN_KEY): $ADMIN_KEY
  (xem lai ma: cat $PREFIX/relay.env)
============================================================
EOF
	if [ "$CADDY_MODE" = tls-only ]; then
		info "Ghi chu: website dang chay o cong 80 van giu nguyen; relay chi dung cong 443."
	fi
	if [ "$HAVE_DATA" = 1 ]; then
		info "Du lieu game: trang game tai tu VPS nay, khong can IDM hay chon file."
	fi
}

finish_apache() {
	cat <<EOF

============================================================
  XONG! Dia chi relay cua ban:

      wss://$APACHE_SITE$APACHE_PATH/relay

  Dan dia chi nay vao o "Relay" trong khung "Online play"
  (hoac o "Relay address" khi build trang game).
  Kiem tra nhanh: mo https://$APACHE_SITE$APACHE_PATH/healthz
  tren trinh duyet, thay {"ok":true,...} la dung.

  Tai ban mod len relay:  https://$APACHE_SITE$APACHE_PATH/admin
  Hoc tang cuong nhieu may: https://$APACHE_SITE$APACHE_PATH/hoc
  Gemini choi cung:        https://$APACHE_SITE$APACHE_PATH/gemini
  Ma quan tri (ADMIN_KEY): $ADMIN_KEY
  (xem lai ma: cat $PREFIX/relay.env)
============================================================
EOF
	info "Website $APACHE_SITE van chay nhu cu; relay chi dung duong dan $APACHE_PATH/."
	info "Da them file $APACHE_CONF (go bo: chay lai lenh voi --uninstall)."
	if [ "$HAVE_DATA" = 1 ]; then
		info "Du lieu game: trang game tai tu VPS nay, khong can IDM hay chon file."
	fi
}

# The last errors Caddy logged, to send along with a failure message.
caddy_errors() {
	command -v journalctl >/dev/null 2>&1 || return 0
	local lines
	lines=$(journalctl -u lf2-caddy.service -n 200 --no-pager 2>/dev/null | grep -E '"level":"error"' | tail -n 3 | cut -c 1-400 || true)
	[ -z "$lines" ] || printf '      Loi gan nhat cua Caddy:\n%s\n' "$lines"
}

# >>> generated by update-installer.js: the relay's files, base64 (do not edit by hand)
write_server_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
IyEvdXNyL2Jpbi9lbnYgbm9kZQovLyBTUERYLUxpY2Vuc2UtSWRlbnRpZmllcjogTUlUCi8vCi8v
IE9wZW5MRjIgb25saW5lIHJlbGF5LgovLwovLyBCcm93c2VycyBjYW5ub3Qgb3BlbiByYXcgVENQ
IHNvY2tldHMsIHNvIE9wZW5MRjIncyB3ZWIgYnVpbGQgcGxheXMgb3ZlciBhIFdlYlNvY2tldCB0
byB0aGlzIHJlbGF5Ci8vIGluc3RlYWQuIFBsYXllcnMgbWVldCBpbiBhIHJvb20gbmFtZWQgYnkg
YSBudW1lcmljIGNvZGUuIFRoZSByZWxheSBzcGVha3MgdHdvIHByb3RvY29sczoKLy8KLy8gUHJv
dG9jb2wgMiwgcm9vbXMgb2YgdXAgdG8gOCBwbGF5ZXJzICh0aGUgd2ViIGJ1aWxkJ3Mgb3duOyBz
ZWUgIlJvb21zIiBiZWxvdyk6Ci8vICAgd3Mocyk6Ly88c2VydmVyPi9yZWxheT92PTImcm9sZT1o
b3N0JnJvb209NDgyOTEzICAgTmV0d29yayBHYW1lID4gSG9zdAovLyAgIHdzKHMpOi8vPHNlcnZl
cj4vcmVsYXk/dj0yJnJvbGU9am9pbiZyb29tPTQ4MjkxMyAgIE5ldHdvcmsgR2FtZSA+IENvbm5l
Y3QsIHJvb20gY29kZSBhcyB0aGUgYWRkcmVzcwovLyBFdmVyeSAzMyAxLzMgbXMgdGhlIHJlbGF5
IHNlbmRzIGVhY2ggcGxheWVyIHRoZSBzYW1lIGZyYW1lLCBkcmFpbmluZyBlYWNoIGlucHV0IHF1
ZXVlIGluIG9yZGVyLgovLyBBIHNsb3cgY29ubmVjdGlvbiBkb2VzIG5vdCBob2xkIHVwIHRoZSBi
ZWF0LgovLwovLyBQcm90b2NvbCAxLCB0d28gcGxheWVycyAob2xkZXIgZ2FtZSBwYWdlcyk6IHRo
ZSByZWxheSBwYWlycyBob3N0IGFuZCBndWVzdCBhbmQgY29waWVzIGJpbmFyeSBmcmFtZXMKLy8g
ZnJvbSBvbmUgdG8gdGhlIG90aGVyIHVuY2hhbmdlZC4gVGhlIGdhbWUncyBvd24gbG9ja3N0ZXAg
cHJvdG9jb2wgKGhhbmRzaGFrZSwgcmFuZG9tIHRhYmxlLCBvbmUKLy8gMjItYnl0ZSBpbnB1dCBw
YWNrZXQgcGVyIGZyYW1lKSBydW5zIG9uIHRvcDsgdGhlIHJlbGF5IG5ldmVyIHBhcnNlcyBvciBz
dG9yZXMgaXQuCi8vICAgd3Mocyk6Ly88c2VydmVyPi9yZWxheT9yb2xlPWhvc3Qmcm9vbT00ODI5
MTMKLy8gICB3cyhzKTovLzxzZXJ2ZXI+L3JlbGF5P3JvbGU9am9pbiZyb29tPTQ4MjkxMwovLyBF
aXRoZXIgc2lkZSBtYXkgYXJyaXZlIGZpcnN0LiBTZXJ2ZXItdG8tY2xpZW50IGNvbnRyb2wgbWVz
c2FnZXMgYXJlIEpTT04gdGV4dCBmcmFtZXM6Ci8vICAgeyJ0Ijoid2FpdGluZyIsInJvb20iOiI0
ODI5MTMifSAgIHJlZ2lzdGVyZWQsIHdhaXRpbmcgZm9yIHRoZSBvdGhlciBwbGF5ZXIKLy8gICB7
InQiOiJwYWlyZWQifSAgICAgICAgICAgICAgICAgICAgYm90aCBwbGF5ZXJzIGFyZSBwcmVzZW50
OyBiaW5hcnkgZnJhbWVzIG5vdyBmbG93Ci8vCi8vIFByb2JsZW1zIGNsb3NlIHRoZSBzb2NrZXQg
d2l0aCBhIDR4eHggY29kZSBhbmQgYSBzaG9ydCBBU0NJSSByZWFzb24sIHdoaWNoIHRoZSBnYW1l
IHNob3dzLgovLwovLyBXaXRoIElOU1RBTExFUl9GSUxFIHNldCAoaW5zdGFsbC12cHMuc2ggZG9l
cyksIHRoZSByZWxheSBhbHNvIHNlcnZlcyBpdHMgY29weSBvZiB0aGUgb3JpZ2luYWwgTEYyCi8v
IHYyLjBhIGluc3RhbGxlciBhdCAvbGYyLWluc3RhbGxlci5kYXRhLCB3aGljaCB0aGUgZ2FtZSBw
YWdlIGRvd25sb2FkcyBiZWZvcmUgdHJ5aW5nIGFyY2hpdmUub3JnOgovLyBkb3dubG9hZCBtYW5h
Z2VycyBzdWNoIGFzIElETSBsZXQgdGhhdCBuYW1lIHRocm91Z2gsIHdoaWxlIHRoZXkgdGFrZSBv
dmVyIHRoZSAuZXhlIGZyb20gYXJjaGl2ZS5vcmcuCi8vIFdpdGggUEFDS1NfRElSIHNldCwgaXQg
YWxzbyBrZWVwcyBnYW1lIHBhY2tzIChtb2RzIHBsYXllZCBpbnN0ZWFkIG9mIHRoZSBvcmlnaW5h
bCBnYW1lLCBzZWUKLy8gcGFja3MuanMpLCB3aGljaCB3aG9ldmVyIGhvbGRzIEFETUlOX0tFWSB1
cGxvYWRzIGF0IC9hZG1pbi4KLy8KLy8gSGVybyBGaWdodGVyIHYwLjcrICh0aGUgcGFnZSBydW5z
IGl0IGluIFJ1ZmZsZSkgcGxheXMgaGVyZSB0b286IGl0cyByb29tcyBvbiB0aGUgc2FtZSBXZWJT
b2NrZXQgcGF0aCwKLy8gICB3cyhzKTovLzxzZXJ2ZXI+L3JlbGF5P2dhbWU9aGYmcm9vbT0xCi8v
IGFuZCBzdGFuZC1pbnMgZm9yIGhlcm9maWdodGVyLmNvbSdzIHdlYiBzZXJ2aWNlcyAoYWNjb3Vu
dHMsIHJvb20gbGlzdCkgdW5kZXIgL2hmLyAoc2VlIGhmLmpzKS4KLy8KLy8gVGhlIFhPSSBraXQn
cyByZWluZm9yY2VtZW50IGxlYXJuaW5nIG9uIG1hbnkgbWFjaGluZXMgbWVldHMgaGVyZSBhcyB3
ZWxsIChob2MuanMsIHBhZ2UgL2hvYyk6IHRoZSByZWxheSBoYW5kcwovLyB0aGUgZmlnaHRlcnMg
b2YgYSBqb2Igb3V0IHRvIHRoZSBtYWNoaW5lcyB0aGF0IGFzayBhbmQga2VlcHMgdGhlIHNtYWxs
IGZpbGVzIHRoZXkgc2VuZCBiYWNrOyBpdCBsZWFybnMgbm90aGluZy4KLy8KLy8gQW5kIEdlbWlu
aSBwbGF5cyBhbG9uZyAoZ2VtaW5pLmpzLCBwYWdlIC9nZW1pbmkpOiB0aGUgZ2FtZSBwYWdlIHNl
bmRzIHdoYXQgYSBtYXRjaCBsb29rcyBsaWtlLCB0aGUgcmVsYXkgYXNrcwovLyBHb29nbGUncyBH
ZW1pbmkgd2l0aCB0aGUgb3duZXIncyBBUEkga2V5IChrZXB0IGhlcmUsIG5ldmVyIHNlbnQgdG8g
dGhlIHBhZ2UpIGFuZCBoYW5kcyB0aGUgYW5zd2VyIGJhY2suCid1c2Ugc3RyaWN0JzsKCmNvbnN0
IGZzID0gcmVxdWlyZSgnbm9kZTpmcycpOwpjb25zdCBodHRwID0gcmVxdWlyZSgnbm9kZTpodHRw
Jyk7CmNvbnN0IHsgV2ViU29ja2V0U2VydmVyLCBXZWJTb2NrZXQgfSA9IHJlcXVpcmUoJ3dzJyk7
CmNvbnN0IFJvb21JbnB1dFF1ZXVlID0gcmVxdWlyZSgnLi9yb29tLWlucHV0LmpzJyk7CmNvbnN0
IHsgY3JlYXRlUGFja3MgfSA9IHJlcXVpcmUoJy4vcGFja3MuanMnKTsKY29uc3QgeyBjcmVhdGVI
ZiB9ID0gcmVxdWlyZSgnLi9oZi5qcycpOwpjb25zdCB7IGNyZWF0ZUhvYyB9ID0gcmVxdWlyZSgn
Li9ob2MuanMnKTsKY29uc3QgeyBjcmVhdGVHZW1pbmkgfSA9IHJlcXVpcmUoJy4vZ2VtaW5pLmpz
Jyk7Cgpjb25zdCBJTlNUQUxMRVJfUEFUSCA9ICcvbGYyLWluc3RhbGxlci5kYXRhJzsKCmNvbnN0
IFJPT01fUEFUVEVSTiA9IC9eXGR7NCwxMn0kLzsKCi8vIENsb3NlIGNvZGVzIGFyZSBwYXJ0IG9m
IHRoZSBjb250cmFjdCB3aXRoIG9ubGluZS5qcyAoaXQgbWFwcyB0aGVtIHRvIG1lc3NhZ2VzIHRv
bykuCmNvbnN0IENMT1NFID0gT2JqZWN0LmZyZWV6ZSh7CiAgYmFkUmVxdWVzdDogWzQwMDAsICdS
ZWxheTogYmFkIHJlcXVlc3QnXSwKICBvcmlnaW5EZW5pZWQ6IFs0MDAxLCAnUmVsYXk6IHRoaXMg
d2Vic2l0ZSBtYXkgbm90IHVzZSB0aGUgcmVsYXknXSwKICB0b29NYW55Q29ubmVjdGlvbnM6IFs0
MDAyLCAnUmVsYXk6IHRvbyBtYW55IGNvbm5lY3Rpb25zIGZyb20geW91ciBuZXR3b3JrJ10sCiAg
c2VydmVyRnVsbDogWzQwMDMsICdSZWxheTogc2VydmVyIGlzIGZ1bGwnXSwKICBob3N0VGFrZW46
IFs0MDA0LCAnUmVsYXk6IHJvb20gYWxyZWFkeSBoYXMgYSBob3N0J10sCiAgZ3Vlc3RUYWtlbjog
WzQwMDQsICdSZWxheTogcm9vbSBhbHJlYWR5IGhhcyBhIGd1ZXN0J10sCiAgdGltZW91dDogWzQw
MDUsICdSZWxheTogbm9ib2R5IGpvaW5lZCBpbiB0aW1lJ10sCiAgcGVlckxlZnQ6IFs0MDA2LCAn
UmVsYXk6IHRoZSBvdGhlciBwbGF5ZXIgbGVmdCddLAogIHJhdGVMaW1pdGVkOiBbNDAwNywgJ1Jl
bGF5OiB0b28gbXVjaCB0cmFmZmljJ10sCiAgc2xvd1BlZXI6IFs0MDA4LCAnUmVsYXk6IHRoZSBv
dGhlciBwbGF5ZXIgc3RvcHBlZCByZWFkaW5nJ10sCiAgZWFybHlEYXRhOiBbNDAwOSwgJ1JlbGF5
OiBkYXRhIHNlbnQgYmVmb3JlIHBhaXJpbmcnXSwKICAvLyBQcm90b2NvbCAyIHJvb21zLgogIHJv
b21GdWxsOiBbNDAxMCwgJ1JlbGF5OiB0aGUgcm9vbSBpcyBmdWxsJ10sCiAgc3RhcnRlZDogWzQw
MTEsICdSZWxheTogdGhlIGdhbWUgaW4gdGhpcyByb29tIGhhcyBhbHJlYWR5IHN0YXJ0ZWQnXSwK
ICBtaXNtYXRjaDogWzQwMTIsICdSZWxheTogdGhpcyByb29tIHBsYXlzIGFub3RoZXIgZ2FtZSB2
ZXJzaW9uIG9yIG1vZCddLAogIGhvc3RMZWZ0OiBbNDAxMywgJ1JlbGF5OiB0aGUgaG9zdCBsZWZ0
IHRoZSByb29tJ10sCiAgbm90U3RhcnRlZDogWzQwMTQsICdSZWxheTogdGhlIGhvc3QgZGlkIG5v
dCBzdGFydCB0aGUgZ2FtZSBpbiB0aW1lJ10sCiAgcHJvdG9jb2w6IFs0MDE1LCAnUmVsYXk6IHVu
ZXhwZWN0ZWQgbWVzc2FnZSBmcm9tIHRoZSBnYW1lJ10sCiAgc2xvd0NsaWVudDogWzQwMTYsICdS
ZWxheTogeW91ciBjb25uZWN0aW9uIGlzIHRvbyBzbG93IGZvciB0aGUgZ2FtZSddLAogIGNvZGVJ
blVzZTogWzQwMTcsICdSZWxheTogdGhpcyByb29tIGNvZGUgaXMgaW4gdXNlIGJ5IGFuIG9sZGVy
IGdhbWUgcGFnZSddLAogIG5ld2VyUm9vbTogWzQwMTcsICdSZWxheTogdGhpcyByb29tIGlzIGZv
ciBhIG5ld2VyIGdhbWUgcGFnZSAocmVsb2FkIHRoZSBwYWdlKSddLAogIHNodXRkb3duOiBbMTAw
MSwgJ1JlbGF5OiBzZXJ2ZXIgaXMgcmVzdGFydGluZyddLAp9KTsKCi8vIFByb3RvY29sIDIgbWVz
c2FnZSBraW5kcyAoc2VlICJSb29tcyIgYmVsb3cpLgpjb25zdCBLSU5EID0gT2JqZWN0LmZyZWV6
ZSh7CiAgaGVsbG86IDB4MDEsIHN0YXJ0OiAweDAyLCBpbnB1dDogMHgwMywgcmVhZHk6IDB4MDQs
IGNoZWNrOiAweDA1LAogIHdlbGNvbWU6IDB4ODEsIGxvYmJ5OiAweDgyLCBzdGFydGVkOiAweDgz
LCBmcmFtZTogMHg4NCwgY2hlY2tlZDogMHg4NSwgbGVmdDogMHg4NiwKfSk7CmNvbnN0IFJPT01f
TElNSVRTID0gT2JqZWN0LmZyZWV6ZSh7IHBsYXllcnM6IDgsIHByb2ZpbGU6IDIwMCwgaW5mbzog
NjQsIGlucHV0OiAxNiwgc2V0dXA6IDgxOTIsIHF1ZXVlOiA2NCB9KTsKLy8gVGhlIGxhcmdlc3Qg
dGV4dCBtZXNzYWdlIGEgcGFnZSBtYXkgc2VuZCAoYSBkaXJlY3QgY29ubmVjdGlvbidzIG9mZmVy
IG9yIGFuc3dlcikuCmNvbnN0IFNJR05BTF9MSU1JVCA9IDE2Mzg0OwoKZnVuY3Rpb24gcmVhZENv
bmZpZyhlbnYgPSBwcm9jZXNzLmVudikgewogIGNvbnN0IG51bWJlciA9IChuYW1lLCBmYWxsYmFj
aykgPT4gewogICAgY29uc3QgcmF3ID0gZW52W25hbWVdOwogICAgY29uc3QgdmFsdWUgPSByYXcg
PT09IHVuZGVmaW5lZCB8fCByYXcgPT09ICcnID8gZmFsbGJhY2sgOiBOdW1iZXIocmF3KTsKICAg
IGlmICghTnVtYmVyLmlzRmluaXRlKHZhbHVlKSB8fCB2YWx1ZSA8IDApIHRocm93IG5ldyBFcnJv
cihgJHtuYW1lfSBtdXN0IGJlIGEgbm9uLW5lZ2F0aXZlIG51bWJlcmApOwogICAgcmV0dXJuIHZh
bHVlOwogIH07CiAgcmV0dXJuIHsKICAgIHBvcnQ6IG51bWJlcignUE9SVCcsIDg3ODcpLAogICAg
aG9zdDogZW52LkhPU1QgfHwgJzAuMC4wLjAnLAogICAgcGF0aDogZW52LlJFTEFZX1BBVEggfHwg
Jy9yZWxheScsCiAgICAvLyBDb21tYS1zZXBhcmF0ZWQgcGFnZSBvcmlnaW5zIGFsbG93ZWQgdG8g
Y29ubmVjdCwgZS5nLiAiaHR0cHM6Ly95b3UuZ2l0aHViLmlvIi4gRW1wdHkgYWxsb3dzIGFueS4K
ICAgIGFsbG93ZWRPcmlnaW5zOiAoZW52LkFMTE9XRURfT1JJR0lOUyB8fCAnJykuc3BsaXQoJywn
KS5tYXAobm9ybWFsaXplT3JpZ2luKS5maWx0ZXIoQm9vbGVhbiksCiAgICAvLyBCZWhpbmQgYSBy
ZXZlcnNlIHByb3h5IChDYWRkeSwgbmdpbngsIENsb3VkZmxhcmUpLCB0YWtlIHRoZSBjbGllbnQg
YWRkcmVzcyBmcm9tIFgtRm9yd2FyZGVkLUZvci4KICAgIHRydXN0UHJveHk6IGVudi5UUlVTVF9Q
Uk9YWSA9PT0gJzEnIHx8IGVudi5UUlVTVF9QUk9YWSA9PT0gJ3RydWUnLAogICAgbWF4Um9vbXM6
IG51bWJlcignTUFYX1JPT01TJywgNTAwKSwgLy8gMCA9IHVubGltaXRlZAogICAgbWF4Q29ubmVj
dGlvbnNQZXJJcDogbnVtYmVyKCdNQVhfQ09OTkVDVElPTlNfUEVSX0lQJywgOCksIC8vIDAgPSB1
bmxpbWl0ZWQKICAgIHJvb21XYWl0TXM6IG51bWJlcignUk9PTV9XQUlUX01TJywgMTIwMDAwKSwK
ICAgIHBpbmdJbnRlcnZhbE1zOiBudW1iZXIoJ1BJTkdfSU5URVJWQUxfTVMnLCAxNTAwMCksCiAg
ICBtYXhNZXNzYWdlQnl0ZXM6IG51bWJlcignTUFYX01FU1NBR0VfQllURVMnLCA2NTUzNiksIC8v
IHRoZSBnYW1lIHF1ZXVlcyBhdCBtb3N0IDY0IEtpQgogICAgbWVzc2FnZXNQZXJTZWNvbmQ6IG51
bWJlcignTUVTU0FHRVNfUEVSX1NFQ09ORCcsIDI0MCksIC8vIHRoZSBnYW1lIHNlbmRzIH4zMCBw
ZXIgc2Vjb25kOyAwID0gdW5saW1pdGVkCiAgICBieXRlc1BlclNlY29uZDogbnVtYmVyKCdCWVRF
U19QRVJfU0VDT05EJywgMTMxMDcyKSwgLy8gMCA9IHVubGltaXRlZAogICAgbWF4QnVmZmVyZWRC
eXRlczogbnVtYmVyKCdNQVhfQlVGRkVSRURfQllURVMnLCAxMDQ4NTc2KSwKICAgIC8vIFRlc3Rp
bmcgYWlkOiBob2xkIGV2ZXJ5IGZvcndhcmRlZCBmcmFtZSB0aGlzIGxvbmcsIHRvIGZlZWwgaG93
IGEgZGlzdGFudCByZWxheSB3b3VsZCBwbGF5LgogICAgZm9yd2FyZERlbGF5TXM6IG51bWJlcign
Rk9SV0FSRF9ERUxBWV9NUycsIDApLAogICAgLy8gUHJvdG9jb2wgMiByb29tczogbW9zdCBwbGF5
ZXJzIGluIGEgcm9vbSAoYXQgbW9zdCA4LCB0aGUgZ2FtZSdzIHBsYXllciBzbG90cyksIHRoZSBi
ZWF0LCBob3cKICAgIC8vIGxvbmcgYSByb29tIG1heSB3YWl0IGZvciBpdHMgaG9zdCB0byBwcmVz
cyBzdGFydCwgaG93IGxvbmcgdGhlIHJlbGF5IHdhaXRzIGZvciBldmVyeSBnYW1lIHRvCiAgICAv
LyBiZSByZWFkeSBhZnRlciB0aGUgc3RhcnQsIGFuZCBhZnRlciBob3cgbWFueSBiZWF0cyB3aXRo
b3V0IG5ld3MgYSBwbGF5ZXIncyBrZXlzIGNvdW50IGFzIHJlbGVhc2VkLgogICAgcm9vbVBsYXll
cnM6IE1hdGgubWluKFJPT01fTElNSVRTLnBsYXllcnMsIE1hdGgubWF4KDIsIG51bWJlcignUk9P
TV9QTEFZRVJTJywgUk9PTV9MSU1JVFMucGxheWVycykpKSwKICAgIC8vIDMzIDEvMyBtczogMzAg
YmVhdHMgcGVyIHNlY29uZCwgdHdvIHJlZnJlc2hlcyBvZiBhIDYwIEh6IGRpc3BsYXkgZWFjaCAo
d2hvbGUgdGhpcmRzIG9mIGEgbXMgb25seSkuCiAgICB0aWNrTXM6IE1hdGgubWF4KDEsIE1hdGgu
cm91bmQobnVtYmVyKCdUSUNLX01TJywgMTAwIC8gMykgKiAzKSAvIDMpLAogICAgbG9iYnlXYWl0
TXM6IG51bWJlcignTE9CQllfV0FJVF9NUycsIDE4MDAwMDApLAogICAgc3RhcnRHcmFjZU1zOiBu
dW1iZXIoJ1NUQVJUX0dSQUNFX01TJywgNTAwMCksCiAgICByZXBlYXRMaW1pdDogbnVtYmVyKCdS
RVBFQVRfTElNSVQnLCAxNSksCiAgICAvLyBUaGUgTEYyIGluc3RhbGxlciBzZXJ2ZWQgYXQgL2xm
Mi1pbnN0YWxsZXIuZGF0YSAoZW1wdHk6IG5vdCBzZXJ2ZWQpLCBhbmQgaG93IG9mdGVuIG9uZSBj
bGllbnQKICAgIC8vIGFkZHJlc3MgbWF5IGRvd25sb2FkIGl0IChhYm91dCAzMCBNQiBlYWNoIHRp
bWU7IGJyb3dzZXJzIGtlZXAgaXQgYWZ0ZXIgdGhlIGZpcnN0IHRpbWUpLgogICAgaW5zdGFsbGVy
RmlsZTogZW52LklOU1RBTExFUl9GSUxFIHx8ICcnLAogICAgaW5zdGFsbGVyRG93bmxvYWRzUGVy
SG91cjogbnVtYmVyKCdJTlNUQUxMRVJfRE9XTkxPQURTX1BFUl9IT1VSJywgMjApLCAvLyAwID0g
dW5saW1pdGVkCiAgICAvLyBHYW1lIHBhY2tzIChwYWNrcy5qcyk6IHdoZXJlIHRoZXkgYXJlIGtl
cHQgKGVtcHR5OiBub25lKSwgdGhlIGtleSBmb3IgdXBsb2FkaW5nIHRoZW0gYXQgL2FkbWluCiAg
ICAvLyAoZW1wdHk6IG5vIHVwbG9hZHMpLCB0aGVpciBsYXJnZXN0IHNpemUsIGFuZCBob3cgb2Z0
ZW4gb25lIGNsaWVudCBhZGRyZXNzIG1heSBkb3dubG9hZCBvbmUuCiAgICBwYWNrc0RpcjogZW52
LlBBQ0tTX0RJUiB8fCAnJywKICAgIGFkbWluS2V5OiBlbnYuQURNSU5fS0VZIHx8ICcnLAogICAg
bWF4UGFja0J5dGVzOiBudW1iZXIoJ01BWF9QQUNLX0JZVEVTJywgMTAyNCAqIDEwMjQgKiAxMDI0
KSwKICAgIHBhY2tEb3dubG9hZHNQZXJIb3VyOiBudW1iZXIoJ1BBQ0tfRE9XTkxPQURTX1BFUl9I
T1VSJywgMjApLCAvLyAwID0gdW5saW1pdGVkCiAgICAvLyBIZXJvIEZpZ2h0ZXIgKGhmLmpzKTog
aG93IG1hbnkgcm9vbXMsIHRoZWlyIGRlc2NyaXB0aW9uIGluIHRoZSBnYW1lJ3Mgcm9vbSBsaXN0
LCBhbmQgd2hlcmUgdGhlCiAgICAvLyBhY2NvdW50cyBhcmUga2VwdCAoZW1wdHk6IGluIDxQQUNL
U19ESVI+L2hmLCBvciBvbmx5IGluIG1lbW9yeSB3aXRob3V0IFBBQ0tTX0RJUikuCiAgICBoZlJv
b21zOiBudW1iZXIoJ0hGX1JPT01TJywgNCksCiAgICBoZlJvb21EZXNjcmlwdGlvbjogZW52LkhG
X1JPT01fREVTQ1JJUFRJT04gfHwgJ09wZW5MRjIgcmVsYXknLAogICAgaGZEaXI6IGVudi5IRl9E
SVIgfHwgJycsCiAgICAvLyBSZWluZm9yY2VtZW50IGxlYXJuaW5nIG9uIG1hbnkgbWFjaGluZXMg
KGhvYy5qcyk6IHdoZXJlIHRoZSBqb2IgYW5kIHRoZSBtYWNoaW5lcycgcmVzdWx0cyBhcmUga2Vw
dAogICAgLy8gKGVtcHR5OiBpbiA8UEFDS1NfRElSPi9ob2MsIG9yIG5vd2hlcmUgd2l0aG91dCBQ
QUNLU19ESVIpLgogICAgaG9jRGlyOiBlbnYuSE9DX0RJUiB8fCAnJywKICAgIC8vIEdlbWluaSBw
bGF5cyBhbG9uZyAoZ2VtaW5pLmpzKTogd2hlcmUgdGhlIG93bmVyJ3MgR2VtaW5pIEFQSSBrZXkg
YW5kIHRoZSBzZXR0aW5ncyBvZiB0aGUgcGFnZSAvZ2VtaW5pIGFyZSBrZXB0CiAgICAvLyAoZW1w
dHk6IGluIDxQQUNLU19ESVI+L2dlbWluaSwgb3Igb25seSBpbiBtZW1vcnkgd2l0aG91dCBQQUNL
U19ESVIpOyBHRU1JTklfQVBJX0JBU0UgZm9yIHRlc3RzLgogICAgZ2VtaW5pRGlyOiBlbnYuR0VN
SU5JX0RJUiB8fCAnJywKICAgIGdlbWluaUFwaUJhc2U6IGVudi5HRU1JTklfQVBJX0JBU0UgfHwg
JycsCiAgICBxdWlldDogZW52LlFVSUVUID09PSAnMScgfHwgZW52LlFVSUVUID09PSAndHJ1ZScs
CiAgfTsKfQoKZnVuY3Rpb24gbm9ybWFsaXplT3JpZ2luKHZhbHVlKSB7CiAgcmV0dXJuIFN0cmlu
Zyh2YWx1ZSB8fCAnJykudHJpbSgpLnJlcGxhY2UoL1wvKyQvLCAnJykudG9Mb3dlckNhc2UoKTsK
fQoKLy8gVG9rZW4gYnVja2V0OiBgcmF0ZWAgdW5pdHMgcGVyIHNlY29uZCwgYnVyc3RzIHVwIHRv
IGBjYXBhY2l0eWAuIEEgcmF0ZSBvZiAwIGRpc2FibGVzIHRoZSBsaW1pdC4KY2xhc3MgQnVja2V0
IHsKICBjb25zdHJ1Y3RvcihyYXRlLCBjYXBhY2l0eSkgewogICAgdGhpcy5yYXRlID0gcmF0ZTsK
ICAgIHRoaXMuY2FwYWNpdHkgPSBNYXRoLm1heChjYXBhY2l0eSwgcmF0ZSk7CiAgICB0aGlzLnRv
a2VucyA9IHRoaXMuY2FwYWNpdHk7CiAgICB0aGlzLmxhc3QgPSBEYXRlLm5vdygpOwogIH0KICB0
YWtlKGFtb3VudCkgewogICAgaWYgKHRoaXMucmF0ZSA9PT0gMCkgcmV0dXJuIHRydWU7CiAgICBj
b25zdCBub3cgPSBEYXRlLm5vdygpOwogICAgdGhpcy50b2tlbnMgPSBNYXRoLm1pbih0aGlzLmNh
cGFjaXR5LCB0aGlzLnRva2VucyArICgobm93IC0gdGhpcy5sYXN0KSAqIHRoaXMucmF0ZSkgLyAx
MDAwKTsKICAgIHRoaXMubGFzdCA9IG5vdzsKICAgIGlmICh0aGlzLnRva2VucyA8IGFtb3VudCkg
cmV0dXJuIGZhbHNlOwogICAgdGhpcy50b2tlbnMgLT0gYW1vdW50OwogICAgcmV0dXJuIHRydWU7
CiAgfQp9CgpmdW5jdGlvbiBjcmVhdGVSZWxheShvdmVycmlkZXMgPSB7fSkgewogIGNvbnN0IGNv
bmZpZyA9IHsgLi4ucmVhZENvbmZpZyh7fSksIC4uLm92ZXJyaWRlcyB9OwogIGNvbnN0IHJvb21z
ID0gbmV3IE1hcCgpOyAvLyBwcm90b2NvbCAxOiBjb2RlIC0+IHsgY29kZSwgaG9zdCwgam9pbiwg
dGltZXIgfQogIGNvbnN0IGdyb3VwcyA9IG5ldyBNYXAoKTsgLy8gcHJvdG9jb2wgMjogY29kZSAt
PiByb29tIChzZWUgIlJvb21zIiBiZWxvdykKICBjb25zdCBjb25uZWN0aW9uc1BlcklwID0gbmV3
IE1hcCgpOwogIGNvbnN0IGxvZyA9ICguLi5wYXJ0cykgPT4geyBpZiAoIWNvbmZpZy5xdWlldCkg
Y29uc29sZS5sb2cobmV3IERhdGUoKS50b0lTT1N0cmluZygpLCAuLi5wYXJ0cyk7IH07CgogIGNv
bnN0IGluc3RhbGxlckRvd25sb2FkcyA9IG5ldyBNYXAoKTsgLy8gY2xpZW50IGFkZHJlc3MgLT4g
eyBjb3VudCwgdW50aWwgfQogIGNvbnN0IGluc3RhbGxlclBhdGhzID0gbmV3IFNldChbSU5TVEFM
TEVSX1BBVEgsIGNvbmZpZy5wYXRoLnJlcGxhY2UoL1teL10qJC8sIElOU1RBTExFUl9QQVRILnNs
aWNlKDEpKV0pOwogIC8vIEJlc2lkZSB0aGUgV2ViU29ja2V0IHBhdGgsIGFzIHRoZSBpbnN0YWxs
ZXIgY29weTogL3gvcmVsYXkgLT4gL3gvbGYyLXBhY2tzLmpzb24gYW5kIC94L2FkbWluLgogIGNv
bnN0IHJlbGF5Rm9sZGVyID0gY29uZmlnLnBhdGgucmVwbGFjZSgvW14vXSokLywgJycpOwogIGNv
bnN0IHBhY2tzID0gY3JlYXRlUGFja3MoY29uZmlnLCB7IGxvZywgY2xpZW50QWRkcmVzczogKHJl
cSkgPT4gY2xpZW50QWRkcmVzcyhyZXEpLCBhbGxvd09yaWdpbjogKHJlcSkgPT4gYWxsb3dPcmln
aW4ocmVxKSwKICAgIGhmSm91cm5hbDogKCkgPT4gaGYuam91cm5hbCgpLAogICAgaGZBY2NvdW50
czogeyBsaXN0OiAoKSA9PiBoZi5hY2NvdW50cy5saXN0KCksIHNldFByZW1pdW06IChpZCwgb24p
ID0+IGhmLmFjY291bnRzLnNldFByZW1pdW0oaWQsIG9uKSB9IH0pOwogIGNvbnN0IGhmID0gY3Jl
YXRlSGYoY29uZmlnLCB7CiAgICBsb2csIGNsaWVudEFkZHJlc3M6IChyZXEpID0+IGNsaWVudEFk
ZHJlc3MocmVxKSwgYWxsb3dPcmlnaW46IChyZXEpID0+IGFsbG93T3JpZ2luKHJlcSksCiAgICBi
dWRnZXQ6ICh3cywgYnl0ZXMpID0+IHdzLm1lc3NhZ2VCdWRnZXQudGFrZSgxKSAmJiB3cy5ieXRl
QnVkZ2V0LnRha2UoYnl0ZXMpLAogIH0pOwogIGNvbnN0IGhvYyA9IGNyZWF0ZUhvYyhjb25maWcs
IHsgbG9nLCBjbGllbnRBZGRyZXNzOiAocmVxKSA9PiBjbGllbnRBZGRyZXNzKHJlcSkgfSk7CiAg
Y29uc3QgZ2VtaW5pID0gY3JlYXRlR2VtaW5pKGNvbmZpZywgeyBsb2csIGNsaWVudEFkZHJlc3M6
IChyZXEpID0+IGNsaWVudEFkZHJlc3MocmVxKSwgYWxsb3dPcmlnaW46IChyZXEpID0+IGFsbG93
T3JpZ2luKHJlcSkgfSk7CgogIGNvbnN0IHNlcnZlciA9IGh0dHAuY3JlYXRlU2VydmVyKChyZXEs
IHJlcykgPT4gewogICAgY29uc3QgeyBwYXRobmFtZSB9ID0gbmV3IFVSTChyZXEudXJsLCAnaHR0
cDovL3JlbGF5LmludmFsaWQnKTsKICAgIGlmIChwYXRobmFtZSA9PT0gJy9oZWFsdGh6Jykgewog
ICAgICAvLyBSZWFkYWJsZSBmcm9tIHRoZSBnYW1lIHBhZ2UgKGFub3RoZXIgb3JpZ2luKSBzbyBp
dHMgT25saW5lIHBhbmVsIGNhbiBzaG93ICJyZWxheSBPSyIuCiAgICAgIHJlcy53cml0ZUhlYWQo
MjAwLCB7CiAgICAgICAgJ2NvbnRlbnQtdHlwZSc6ICdhcHBsaWNhdGlvbi9qc29uJywKICAgICAg
ICAnY2FjaGUtY29udHJvbCc6ICduby1zdG9yZScsCiAgICAgICAgJ2FjY2Vzcy1jb250cm9sLWFs
bG93LW9yaWdpbic6ICcqJywKICAgICAgfSk7CiAgICAgIHJlcy5lbmQoSlNPTi5zdHJpbmdpZnko
ewogICAgICAgIG9rOiB0cnVlLCByb29tczogcm9vbXMuc2l6ZSArIGdyb3Vwcy5zaXplLCBjbGll
bnRzOiB3c3MuY2xpZW50cy5zaXplLCBpbnN0YWxsZXI6IGluc3RhbGxlclNpemUoKSA+IDAsCiAg
ICAgICAgcHJvdG9jb2xzOiBbMSwgMl0sIHBsYXllcnM6IGNvbmZpZy5yb29tUGxheWVycywgcGFj
a3M6IEJvb2xlYW4oY29uZmlnLnBhY2tzRGlyKSwgaGY6IGhmLmRlc2NyaWJlKCksIGRpcmVjdDog
dHJ1ZSwKICAgICAgfSkpOwogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAoaW5zdGFsbGVyUGF0
aHMuaGFzKHBhdGhuYW1lKSkgewogICAgICBzZXJ2ZUluc3RhbGxlcihyZXEsIHJlcyk7CiAgICAg
IHJldHVybjsKICAgIH0KICAgIGNvbnN0IGxvY2FsID0gcmVsYXlGb2xkZXIgIT09ICcvJyAmJiBw
YXRobmFtZS5zdGFydHNXaXRoKHJlbGF5Rm9sZGVyKSA/IHBhdGhuYW1lLnNsaWNlKHJlbGF5Rm9s
ZGVyLmxlbmd0aCAtIDEpIDogcGF0aG5hbWU7CiAgICBpZiAocGFja3MuaGFuZGxlKHJlcSwgcmVz
LCBsb2NhbCkpIHJldHVybjsKICAgIGlmIChoZi5oYW5kbGUocmVxLCByZXMsIGxvY2FsKSkgcmV0
dXJuOwogICAgaWYgKGhvYy5oYW5kbGUocmVxLCByZXMsIGxvY2FsKSkgcmV0dXJuOwogICAgaWYg
KGdlbWluaS5oYW5kbGUocmVxLCByZXMsIGxvY2FsKSkgcmV0dXJuOwogICAgaWYgKHBhdGhuYW1l
ID09PSAnLycgfHwgcGF0aG5hbWUgPT09IGNvbmZpZy5wYXRoKSB7CiAgICAgIHJlcy53cml0ZUhl
YWQoMjAwLCB7ICdjb250ZW50LXR5cGUnOiAndGV4dC9wbGFpbjsgY2hhcnNldD11dGYtOCcgfSk7
CiAgICAgIHJlcy5lbmQoYE9wZW5MRjIgcmVsYXkgaXMgcnVubmluZy4gQ29ubmVjdCB3aXRoIGEg
V2ViU29ja2V0IHRvICR7Y29uZmlnLnBhdGh9XG5gKTsKICAgICAgcmV0dXJuOwogICAgfQogICAg
cmVzLndyaXRlSGVhZCg0MDQsIHsgJ2NvbnRlbnQtdHlwZSc6ICd0ZXh0L3BsYWluOyBjaGFyc2V0
PXV0Zi04JyB9KTsKICAgIHJlcy5lbmQoJ05vdCBmb3VuZFxuJyk7CiAgfSk7CgogIC8vIFVwbG9h
ZGluZyBhIGdhbWUgcGFjayBmcm9tIGEgc2xvdyBsaW5lIG1heSB0YWtlIGEgd2hpbGUgKE5vZGUn
cyBkZWZhdWx0IGdpdmVzIHVwIGFmdGVyIDUgbWludXRlcykuCiAgc2VydmVyLnJlcXVlc3RUaW1l
b3V0ID0gMiAqIDM2MDAgKiAxMDAwOwoKICBjb25zdCB3c3MgPSBuZXcgV2ViU29ja2V0U2VydmVy
KHsKICAgIG5vU2VydmVyOiB0cnVlLAogICAgbWF4UGF5bG9hZDogY29uZmlnLm1heE1lc3NhZ2VC
eXRlcywKICAgIHBlck1lc3NhZ2VEZWZsYXRlOiBmYWxzZSwgLy8gMjItYnl0ZSBwYWNrZXRzOiBj
b21wcmVzc2lvbiBvbmx5IGFkZHMgbGF0ZW5jeQogIH0pOwoKICBzZXJ2ZXIub24oJ3VwZ3JhZGUn
LCAocmVxLCBzb2NrZXQsIGhlYWQpID0+IHsKICAgIGNvbnN0IHVybCA9IG5ldyBVUkwocmVxLnVy
bCwgJ2h0dHA6Ly9yZWxheS5pbnZhbGlkJyk7CiAgICBpZiAodXJsLnBhdGhuYW1lICE9PSBjb25m
aWcucGF0aCAmJiB1cmwucGF0aG5hbWUgIT09ICcvJykgewogICAgICBzb2NrZXQuZW5kKCdIVFRQ
LzEuMSA0MDQgTm90IEZvdW5kXHJcbkNvbm5lY3Rpb246IGNsb3NlXHJcblxyXG4nKTsKICAgICAg
cmV0dXJuOwogICAgfQogICAgLy8gUmVxdWVzdHMgYXJlIHZhbGlkYXRlZCBhZnRlciB0aGUgdXBn
cmFkZSwgc28gdGhlIGJyb3dzZXIgcmVjZWl2ZXMgYSBjbG9zZSBjb2RlIGFuZCByZWFzb24KICAg
IC8vIGluc3RlYWQgb2YgYW4gYW5vbnltb3VzIGNvbm5lY3Rpb24gZXJyb3IuCiAgICB3c3MuaGFu
ZGxlVXBncmFkZShyZXEsIHNvY2tldCwgaGVhZCwgKHdzKSA9PiB3c3MuZW1pdCgnY29ubmVjdGlv
bicsIHdzLCByZXEsIHVybCkpOwogIH0pOwoKICB3c3Mub24oJ2Nvbm5lY3Rpb24nLCAod3MsIHJl
cSwgdXJsKSA9PiB7CiAgICB3cy5pc0FsaXZlID0gdHJ1ZTsKICAgIHdzLm9uKCdwb25nJywgKCkg
PT4geyB3cy5pc0FsaXZlID0gdHJ1ZTsgfSk7CiAgICB3cy5vbignZXJyb3InLCAoKSA9PiB7fSk7
IC8vIGEgJ2Nsb3NlJyBldmVudCBhbHdheXMgZm9sbG93cwoKICAgIGlmIChjb25maWcuYWxsb3dl
ZE9yaWdpbnMubGVuZ3RoICYmICFjb25maWcuYWxsb3dlZE9yaWdpbnMuaW5jbHVkZXMobm9ybWFs
aXplT3JpZ2luKHJlcS5oZWFkZXJzLm9yaWdpbikpKSB7CiAgICAgIHJldHVybiBjbG9zZVdpdGgo
d3MsIENMT1NFLm9yaWdpbkRlbmllZCk7CiAgICB9CiAgICBjb25zdCByb2xlID0gdXJsLnNlYXJj
aFBhcmFtcy5nZXQoJ3JvbGUnKTsKICAgIGNvbnN0IGNvZGUgPSB1cmwuc2VhcmNoUGFyYW1zLmdl
dCgncm9vbScpIHx8ICcnOwogICAgY29uc3QgaGVyb0ZpZ2h0ZXIgPSB1cmwuc2VhcmNoUGFyYW1z
LmdldCgnZ2FtZScpID09PSAnaGYnOyAvLyBhIEhlcm8gRmlnaHRlciByb29tIChoZi5qcykKICAg
IGlmICghaGVyb0ZpZ2h0ZXIgJiYgKChyb2xlICE9PSAnaG9zdCcgJiYgcm9sZSAhPT0gJ2pvaW4n
KSB8fCAhUk9PTV9QQVRURVJOLnRlc3QoY29kZSkpKSB7CiAgICAgIHJldHVybiBjbG9zZVdpdGgo
d3MsIENMT1NFLmJhZFJlcXVlc3QpOwogICAgfQoKICAgIGNvbnN0IGFkZHJlc3MgPSBjbGllbnRB
ZGRyZXNzKHJlcSk7CiAgICBjb25zdCBjb3VudCA9IGNvbm5lY3Rpb25zUGVySXAuZ2V0KGFkZHJl
c3MpIHx8IDA7CiAgICBpZiAoY29uZmlnLm1heENvbm5lY3Rpb25zUGVySXAgJiYgY291bnQgPj0g
Y29uZmlnLm1heENvbm5lY3Rpb25zUGVySXApIHsKICAgICAgcmV0dXJuIGNsb3NlV2l0aCh3cywg
Q0xPU0UudG9vTWFueUNvbm5lY3Rpb25zKTsKICAgIH0KICAgIGNvbm5lY3Rpb25zUGVySXAuc2V0
KGFkZHJlc3MsIGNvdW50ICsgMSk7CiAgICB3cy5vbmNlKCdjbG9zZScsICgpID0+IHsKICAgICAg
Y29uc3QgbGVmdCA9IChjb25uZWN0aW9uc1BlcklwLmdldChhZGRyZXNzKSB8fCAxKSAtIDE7CiAg
ICAgIGlmIChsZWZ0ID4gMCkgY29ubmVjdGlvbnNQZXJJcC5zZXQoYWRkcmVzcywgbGVmdCk7CiAg
ICAgIGVsc2UgY29ubmVjdGlvbnNQZXJJcC5kZWxldGUoYWRkcmVzcyk7CiAgICB9KTsKICAgIHdz
Lm1lc3NhZ2VCdWRnZXQgPSBuZXcgQnVja2V0KGNvbmZpZy5tZXNzYWdlc1BlclNlY29uZCwgY29u
ZmlnLm1lc3NhZ2VzUGVyU2Vjb25kICogMik7CiAgICB3cy5ieXRlQnVkZ2V0ID0gbmV3IEJ1Y2tl
dChjb25maWcuYnl0ZXNQZXJTZWNvbmQsIE1hdGgubWF4KGNvbmZpZy5ieXRlc1BlclNlY29uZCwg
Y29uZmlnLm1heE1lc3NhZ2VCeXRlcykgKiAyKTsKICAgIGlmIChoZXJvRmlnaHRlcikgcmV0dXJu
IGhmLmNvbm5lY3Qod3MsIHJlcSwgdXJsKTsKCiAgICBjb25zdCB2ZXJzaW9uID0gdXJsLnNlYXJj
aFBhcmFtcy5nZXQoJ3YnKTsKICAgIGlmICh2ZXJzaW9uID09PSAnMicpIHJldHVybiBqb2luR3Jv
dXAod3MsIHJvbGUsIGNvZGUpOwogICAgaWYgKHZlcnNpb24gIT09IG51bGwgJiYgdmVyc2lvbiAh
PT0gJzEnKSByZXR1cm4gY2xvc2VXaXRoKHdzLCBDTE9TRS5iYWRSZXF1ZXN0KTsKICAgIGlmIChn
cm91cHMuaGFzKGNvZGUpKSByZXR1cm4gY2xvc2VXaXRoKHdzLCBDTE9TRS5uZXdlclJvb20pOwoK
ICAgIGxldCByb29tID0gcm9vbXMuZ2V0KGNvZGUpOwogICAgaWYgKCFyb29tKSB7CiAgICAgIGlm
IChjb25maWcubWF4Um9vbXMgJiYgcm9vbXMuc2l6ZSArIGdyb3Vwcy5zaXplID49IGNvbmZpZy5t
YXhSb29tcykgcmV0dXJuIGNsb3NlV2l0aCh3cywgQ0xPU0Uuc2VydmVyRnVsbCk7CiAgICAgIHJv
b20gPSB7IGNvZGUsIGhvc3Q6IG51bGwsIGpvaW46IG51bGwsIHRpbWVyOiBudWxsIH07CiAgICAg
IHJvb21zLnNldChjb2RlLCByb29tKTsKICAgIH0KICAgIGlmIChyb29tW3JvbGVdKSByZXR1cm4g
Y2xvc2VXaXRoKHdzLCByb2xlID09PSAnaG9zdCcgPyBDTE9TRS5ob3N0VGFrZW4gOiBDTE9TRS5n
dWVzdFRha2VuKTsKCiAgICByb29tW3JvbGVdID0gd3M7CiAgICB3cy5yb29tID0gcm9vbTsKICAg
IHdzLnJvbGUgPSByb2xlOwogICAgd3MucGVlciA9IG51bGw7CiAgICB3cy5vbignbWVzc2FnZScs
IChkYXRhLCBpc0JpbmFyeSkgPT4gb25NZXNzYWdlKHdzLCBkYXRhLCBpc0JpbmFyeSkpOwogICAg
d3Mub24oJ2Nsb3NlJywgKCkgPT4gb25DbG9zZSh3cykpOwoKICAgIGNvbnN0IG90aGVyID0gcm9v
bVtyb2xlID09PSAnaG9zdCcgPyAnam9pbicgOiAnaG9zdCddOwogICAgaWYgKG90aGVyKSB7CiAg
ICAgIGNsZWFyVGltZW91dChyb29tLnRpbWVyKTsKICAgICAgcm9vbS50aW1lciA9IG51bGw7CiAg
ICAgIHdzLnBlZXIgPSBvdGhlcjsKICAgICAgb3RoZXIucGVlciA9IHdzOwogICAgICAvLyBCb3Ro
IHBlZXJzIGFyZSBsaW5rZWQgYmVmb3JlIGVpdGhlciBsZWFybnMgYWJvdXQgaXQsIHNvIGFueSBk
YXRhIHRoYXQgZm9sbG93cyBoYXMgYSBkZXN0aW5hdGlvbi4KICAgICAgc2VuZENvbnRyb2wob3Ro
ZXIsIHsgdDogJ3BhaXJlZCcgfSk7CiAgICAgIHNlbmRDb250cm9sKHdzLCB7IHQ6ICdwYWlyZWQn
IH0pOwogICAgICBsb2coYHJvb20gJHtjb2RlfTogcGFpcmVkYCk7CiAgICB9IGVsc2UgewogICAg
ICBzZW5kQ29udHJvbCh3cywgeyB0OiAnd2FpdGluZycsIHJvb206IGNvZGUgfSk7CiAgICAgIHJv
b20udGltZXIgPSBzZXRUaW1lb3V0KCgpID0+IHsKICAgICAgICBpZiAocm9vbVtyb2xlXSA9PT0g
d3MgJiYgIXdzLnBlZXIpIGNsb3NlV2l0aCh3cywgQ0xPU0UudGltZW91dCk7CiAgICAgIH0sIGNv
bmZpZy5yb29tV2FpdE1zKTsKICAgICAgbG9nKGByb29tICR7Y29kZX06ICR7cm9sZX0gd2FpdGlu
Z2ApOwogICAgfQogIH0pOwoKICBmdW5jdGlvbiBvbk1lc3NhZ2Uod3MsIGRhdGEsIGlzQmluYXJ5
KSB7CiAgICBpZiAoIWlzQmluYXJ5KSByZXR1cm47IC8vIG9ubHkgdGhlIHJlbGF5IHNwZWFrcyB0
ZXh0OyBjbGllbnRzIHNlbmQgZ2FtZSBieXRlcyBhcyBiaW5hcnkgZnJhbWVzCiAgICBpZiAoIXdz
LnBlZXIpIHJldHVybiBjbG9zZVdpdGgod3MsIENMT1NFLmVhcmx5RGF0YSk7CiAgICBpZiAoIXdz
Lm1lc3NhZ2VCdWRnZXQudGFrZSgxKSB8fCAhd3MuYnl0ZUJ1ZGdldC50YWtlKGRhdGEubGVuZ3Ro
KSkgewogICAgICBsb2coYHJvb20gJHt3cy5yb29tLmNvZGV9OiByYXRlIGxpbWl0YCk7CiAgICAg
IGNsb3NlV2l0aCh3cy5wZWVyLCBDTE9TRS5yYXRlTGltaXRlZCk7CiAgICAgIHJldHVybiBjbG9z
ZVdpdGgod3MsIENMT1NFLnJhdGVMaW1pdGVkKTsKICAgIH0KICAgIGNvbnN0IHBlZXIgPSB3cy5w
ZWVyOwogICAgaWYgKHBlZXIucmVhZHlTdGF0ZSAhPT0gV2ViU29ja2V0Lk9QRU4pIHJldHVybjsK
ICAgIGlmIChwZWVyLmJ1ZmZlcmVkQW1vdW50ID4gY29uZmlnLm1heEJ1ZmZlcmVkQnl0ZXMpIHsK
ICAgICAgY2xvc2VXaXRoKHdzLCBDTE9TRS5zbG93UGVlcik7CiAgICAgIHJldHVybiBjbG9zZVdp
dGgocGVlciwgQ0xPU0Uuc2xvd1BlZXIpOwogICAgfQogICAgaWYgKGNvbmZpZy5mb3J3YXJkRGVs
YXlNcyA+IDApIHsKICAgICAgLy8gVGltZXJzIHdpdGggdGhlIHNhbWUgZGVsYXkgZmlyZSBpbiB0
aGUgb3JkZXIgdGhleSB3ZXJlIHNldCwgc28gdGhlIHN0cmVhbSBzdGF5cyBpbiBvcmRlci4KICAg
ICAgc2V0VGltZW91dCgoKSA9PiB7IGlmIChwZWVyLnJlYWR5U3RhdGUgPT09IFdlYlNvY2tldC5P
UEVOKSBwZWVyLnNlbmQoZGF0YSwgeyBiaW5hcnk6IHRydWUgfSk7IH0sIGNvbmZpZy5mb3J3YXJk
RGVsYXlNcyk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIHBlZXIuc2VuZChkYXRhLCB7IGJpbmFy
eTogdHJ1ZSB9KTsKICB9CgogIGZ1bmN0aW9uIG9uQ2xvc2Uod3MpIHsKICAgIGNvbnN0IHJvb20g
PSB3cy5yb29tOwogICAgaWYgKCFyb29tKSByZXR1cm47CiAgICBpZiAocm9vbVt3cy5yb2xlXSA9
PT0gd3MpIHJvb21bd3Mucm9sZV0gPSBudWxsOwogICAgY29uc3QgcGVlciA9IHdzLnBlZXI7CiAg
ICB3cy5wZWVyID0gbnVsbDsKICAgIGlmIChwZWVyKSB7CiAgICAgIC8vIEEgbG9ja3N0ZXAgbWF0
Y2ggY2Fubm90IGNvbnRpbnVlIHdpdGggb25lIHBsYXllciwgc28gdGhlIHJvb20gZW5kcyB3aXRo
IHRoZSBwYWlyIGFuZCBpdHMKICAgICAgLy8gY29kZSBpcyBmcmVlIGFnYWluIGF0IG9uY2UgKHRo
ZSBob3N0IGNhbiBwcmVzcyBIb3N0IGFnYWluIHdpdGggdGhlIHNhbWUgY29kZSkuCiAgICAgIHBl
ZXIucGVlciA9IG51bGw7CiAgICAgIHJvb20uaG9zdCA9IHJvb20uam9pbiA9IG51bGw7CiAgICAg
IGNsb3NlV2l0aChwZWVyLCBDTE9TRS5wZWVyTGVmdCk7CiAgICAgIGxvZyhgcm9vbSAke3Jvb20u
Y29kZX06IGVuZGVkYCk7CiAgICB9CiAgICBpZiAoIXJvb20uaG9zdCAmJiAhcm9vbS5qb2luKSB7
CiAgICAgIGNsZWFyVGltZW91dChyb29tLnRpbWVyKTsKICAgICAgaWYgKHJvb21zLmdldChyb29t
LmNvZGUpID09PSByb29tKSByb29tcy5kZWxldGUocm9vbS5jb2RlKTsKICAgIH0KICB9CgogIC8v
IC0tLS0gUm9vbXMgKHByb3RvY29sIDIpIC0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tCiAgLy8KICAvLyBVcCB0byBj
b25maWcucm9vbVBsYXllcnMgZ2FtZXMgc2hhcmUgYSByb29tLiBFYWNoIHNheXMgSEVMTE8gd2l0
aCBpdHMgcHJvZmlsZSAoZW5naW5lLCBzY3JpcHRzLAogIC8vIG1vZHMgYW5kIGdhbWUgZGF0YTog
dGhlIGZpcnN0IEhFTExPIHNldHMgdGhlIHJvb20ncywgYW5kIGEgZ2FtZSB3aXRoIGFub3RoZXIg
b25lIGlzIHR1cm5lZCBhd2F5KQogIC8vIGFuZCBpdHMgcGxheWVyIG5hbWVzOyBMT0JCWSBsaXN0
cyB0aGUgcGxheWVycyB0byBldmVyeW9uZS4gVGhlIGhvc3Qgc2VuZHMgU1RBUlQgd2l0aCB0aGUg
c2V0dXAKICAvLyBldmVyeSBnYW1lIG5lZWRzICh0aGUgcmFuZG9tIHRhYmxlKTsgU1RBUlRFRCBn
aXZlcyBldmVyeSBnYW1lIHRoZSBmaW5hbCBsaXN0IG9mIHBsYXllcnMsIHdob3NlCiAgLy8gcG9z
aXRpb24gaXMgdGhlIHBsYXllcidzIGluZGV4LCBhbmQgb25jZSBldmVyeSBnYW1lIGlzIFJFQURZ
IChvciBhZnRlciBzdGFydEdyYWNlTXMpIHRoZSBiZWF0CiAgLy8gYmVnaW5zLiBFYWNoIEZSQU1F
IHRha2VzIHRoZSBuZXh0IGlucHV0IGNoYW5nZSBwZXIgcGxheWVyLCBpbiBvcmRlci4gQWZ0ZXIg
dGhlIHF1ZXVlIGRyYWlucywKICAvLyBoZWxkIGtleXMgcmVwZWF0IHdpdGhvdXQgb25lLXNob3Qg
ZXZlbnRzIChieXRlIDApIGZvciB1cCB0byByZXBlYXRMaW1pdCBzaWxlbnQgYmVhdHMuCiAgLy8g
U2lsZW50IHBsYXllcnMgdGhlbiByZWxlYXNlIGV2ZXJ5IGtleS4gR2FtZXMgc2VuZCB0aGVpciBp
bnB1dCBhcyBzb29uIGFzIGl0IGNoYW5nZXMuIEV2ZXJ5IGdhbWUgcnVucyBleGFjdGx5IHRoZQog
IC8vIGZyYW1lcyBpdCByZWNlaXZlcywgaW4gb3JkZXIsIHNvIGFsbCBzdGF5IGluIHN0ZXAgd2hh
dGV2ZXIgdGhlaXIgb3duIGNvbm5lY3Rpb24gZG9lczogYSBkaXN0YW50CiAgLy8gcGxheWVyJ3Mg
a2V5cyB0YWtlIGVmZmVjdCBhIGxpdHRsZSBsYXRlciBhbmQgaGUgc2VlcyB0aGUgZ2FtZSBhIGxp
dHRsZSBsYXRlciwgYnV0IG5vYm9keSB3YWl0cwogIC8vIGZvciBoaW0uIEEgZ2FtZSB0aGF0IGNh
bm5vdCBrZWVwIHVwIHdpdGggdGhlIGZyYW1lcyBpcyBkcm9wcGVkLCBhbmQgdGhlIG90aGVycyBn
byBvbi4KICAvLwogIC8vIEJpbmFyeSBtZXNzYWdlcywgYm90aCB3YXlzOiBraW5kICgxIGJ5dGUp
LCBwYXlsb2FkIGxlbmd0aCAoMiBieXRlcywgbGl0dGxlIGVuZGlhbiksIHBheWxvYWQuCiAgLy8g
QSBXZWJTb2NrZXQgbWVzc2FnZSBtYXkgY2Fycnkgc2V2ZXJhbC4gR2FtZSB0byByZWxheToKICAv
LyAgIEhFTExPICAgMHgwMSAgcHJvZmlsZSBsZW5ndGggKDEpLCBwcm9maWxlLCBpbmZvIChuYW1l
czsgYXQgbW9zdCA2NCBieXRlcykKICAvLyAgIFNUQVJUICAgMHgwMiAgc2V0dXAgKGF0IG1vc3Qg
OCBLaUIpOiB0aGUgaG9zdCwgb25jZSB0d28gcGxheWVycyBvciBtb3JlIHNhaWQgaGVsbG8KICAv
LyAgIElOUFVUICAgMHgwMyAgaW5wdXQgKGF0IG1vc3QgMTYgYnl0ZXM7IGJ5dGUgMCBob2xkcyBv
bmUtc2hvdCBldmVudHMpLCBhZnRlciBTVEFSVEVECiAgLy8gICBSRUFEWSAgIDB4MDQgIGVtcHR5
OiBTVEFSVEVEIGlzIGFwcGxpZWQKICAvLyAgIENIRUNLICAgMHgwNSAgZnJhbWUgKDQpLCBoYXNo
ICgyKTogcGFzc2VkIG9uIHRvIHRoZSBvdGhlcnMsIHdoaWNoIGNvbXBhcmUgaXQgd2l0aCB0aGVp
ciBvd24KICAvLyBSZWxheSB0byBnYW1lOgogIC8vICAgV0VMQ09NRSAweDgxICBpZCAoMSksIGZs
YWdzICgxOyBiaXQgMDogaG9zdCksIG1vc3QgcGxheWVycyAoMSksIGJlYXQgaW4gbXMgKDEpLAog
IC8vICAgICAgICAgICAgICAgICByb29tIGNvZGUgbGVuZ3RoICgxKSwgcm9vbSBjb2RlCiAgLy8g
ICBMT0JCWSAgIDB4ODIgIGNvdW50ICgxKTsgcGVyIHBsYXllcjogaWQgKDEpLCBmbGFncyAoMSks
IGluZm8gbGVuZ3RoICgxKSwgaW5mbwogIC8vICAgU1RBUlRFRCAweDgzICB0aGUgcGxheWVycyBh
cyBpbiBMT0JCWSwgdGhlbiBzZXR1cCBsZW5ndGggKDIpLCBzZXR1cAogIC8vICAgRlJBTUUgICAw
eDg0ICBmcmFtZSAoNCksIGNvdW50ICgxKSwgZnJlc2ggbWFzayAoMSksIHByZXNlbnQgbWFzayAo
MSk7CiAgLy8gICAgICAgICAgICAgICAgIHBlciBwbGF5ZXI6IGlucHV0IGxlbmd0aCAoMSksIGlu
cHV0CiAgLy8gICBDSEVDS0VEIDB4ODUgIGluZGV4ICgxKSwgZnJhbWUgKDQpLCBoYXNoICgyKQog
IC8vICAgTEVGVCAgICAweDg2ICBpbmRleCAoMSk6IHRoYXQgcGxheWVyIGlzIGdvbmU7IGhpcyBp
bnB1dCBzdGF5cyBlbXB0eQogIC8vIFRleHQgKEpTT04pIG1lc3NhZ2VzIGFyZSBmb3IgdGhlIHBh
Z2UgYXJvdW5kIHRoZSBnYW1lOiB7InQiOiJ3ZWxjb21lIiwidiI6Miwicm9vbSI6IuKApiIsImhv
c3QiOnRydWUsCiAgLy8gImlkIjoyLCJkaXJlY3QiOnvigKZ9fSBhbmQgeyJ0Ijoicm9vbSIsInBs
YXllcnMiOjMsInN0YXJ0ZWQiOmZhbHNlfS4KICAvLwogIC8vIERpcmVjdCBjb25uZWN0aW9ucyAo
ZGlzdC93ZWIvb25saW5lLmpzKTogdGhlIHBhZ2VzIG9mIGEgcm9vbSBtYXkgY29ubmVjdCB0byB0
aGUgaG9zdCdzIHBhZ2UKICAvLyBkaXJlY3RseSAoV2ViUlRDKSwgdGhlIHJlbGF5IHBhc3Npbmcg
b24gd2hhdCB0aGV5IHNheSB0byBzZXQgaXQgdXAsIGFuZCB0aGUgaG9zdCdzIHBhZ2UgbWF5IGtl
ZXAKICAvLyB0aGUgYmVhdCBpdHNlbGYg4oCUIG9uIGEgTEFOLCBvciB3aGVyZXZlciBldmVyeSBw
bGF5ZXIgcmVhY2hlcyB0aGUgaG9zdCBzb29uZXIgdGhhbiB0aGUgcmVsYXkuIFBhZ2UKICAvLyB0
byByZWxheSwgdGV4dDogeyJ0Ijoic2lnbmFsIiwidG8iOiJob3N0Inw8aWQ+LCJkYXRhIjp74oCm
fX0gKHBhc3NlZCBvbiBhcyB7InQiOiJzaWduYWwiLCJmcm9tIjo8aWQ+LAogIC8vICJkYXRhIjp7
4oCmfX0sIGJldHdlZW4gdGhlIGhvc3QgYW5kIGFub3RoZXIgcGxheWVyIG9ubHkpLCB7InQiOiJw
aW5nIiwibiI6PG51bWJlcj59IChhbnN3ZXJlZCB3aXRoCiAgLy8geyJ0IjoicG9uZyIsIm4iOuKA
pn0pLCBhbmQgZnJvbSB0aGUgaG9zdCBiZWZvcmUgU1RBUlQgeyJ0IjoiYmVhdCIsImJ5IjoiaG9z
dCJ8InJlbGF5In0uIFdoZW4gdGhlCiAgLy8gaG9zdCBrZWVwcyB0aGUgYmVhdCwgU1RBUlQgaXMg
Zm9sbG93ZWQgYnkgeyJ0IjoiYmVhdCIsImJ5IjoiaG9zdCIsImhvc3QiOjxpZD59IHRvIGV2ZXJ5
IHBhZ2UgYmVmb3JlCiAgLy8gU1RBUlRFRDsgdGhlIHJlbGF5IHRoZW4gc2VuZHMgbm8gZnJhbWVz
LCB0YWtlcyBubyBJTlBVVCwgUkVBRFkgb3IgQ0hFQ0ssIHRlbGxzIHRoZSBob3N0J3MgcGFnZQog
IC8vIHsidCI6ImxlZnQiLCJpZCI6PGlkPn0gd2hlbiBhIHBsYXllcidzIGNvbm5lY3Rpb24gdG8g
aXQgY2xvc2VzICh0aGUgaG9zdCdzIHBhZ2Ugc2VuZHMgTEVGVCBhbW9uZyBpdHMKICAvLyBmcmFt
ZXMpLCBhbmQgZW5kcyB0aGUgcm9vbSB3aGVuIHRoZSBob3N0IGxlYXZlcy4KCiAgZnVuY3Rpb24g
am9pbkdyb3VwKHdzLCByb2xlLCBjb2RlKSB7CiAgICBpZiAocm9vbXMuaGFzKGNvZGUpKSByZXR1
cm4gY2xvc2VXaXRoKHdzLCBDTE9TRS5jb2RlSW5Vc2UpOwogICAgbGV0IHJvb20gPSBncm91cHMu
Z2V0KGNvZGUpOwogICAgaWYgKCFyb29tKSB7CiAgICAgIGlmIChjb25maWcubWF4Um9vbXMgJiYg
cm9vbXMuc2l6ZSArIGdyb3Vwcy5zaXplID49IGNvbmZpZy5tYXhSb29tcykgcmV0dXJuIGNsb3Nl
V2l0aCh3cywgQ0xPU0Uuc2VydmVyRnVsbCk7CiAgICAgIHJvb20gPSB7CiAgICAgICAgY29kZSwg
bWVtYmVyczogW10sIGhvc3Q6IG51bGwsIG5leHRJZDogMSwgcHJvZmlsZTogbnVsbCwgc3RhcnRl
ZDogZmFsc2UsIG9yZGVyOiBbXSwgZnJhbWU6IDAsCiAgICAgICAgdGlja2luZzogZmFsc2UsIHRp
Y2tzOiAwLCB0aWNrU3RhcnQ6IDAsIGxvYmJ5VGltZXI6IG51bGwsIGdyYWNlVGltZXI6IG51bGws
IHRpY2tUaW1lcjogbnVsbCwgZW5kZWQ6IGZhbHNlLAogICAgICAgIGJlYXRCeTogJ3JlbGF5Jywg
Ly8gb3IgJ2hvc3QnOiB0aGUgaG9zdCdzIHBhZ2Uga2VlcHMgdGhlIGJlYXQgKGRpcmVjdCBjb25u
ZWN0aW9ucykKICAgICAgfTsKICAgICAgZ3JvdXBzLnNldChjb2RlLCByb29tKTsKICAgICAgcm9v
bS5sb2JieVRpbWVyID0gc2V0VGltZW91dCgoKSA9PiBlbmRHcm91cChyb29tLCBDTE9TRS5ub3RT
dGFydGVkKSwgY29uZmlnLmxvYmJ5V2FpdE1zKTsKICAgICAgbG9nKGByb29tICR7Y29kZX06IG9w
ZW5lZGApOwogICAgfQogICAgaWYgKHJvb20uc3RhcnRlZCkgcmV0dXJuIGNsb3NlV2l0aCh3cywg
Q0xPU0Uuc3RhcnRlZCk7CiAgICBpZiAocm9sZSA9PT0gJ2hvc3QnICYmIHJvb20uaG9zdCkgcmV0
dXJuIGNsb3NlV2l0aCh3cywgQ0xPU0UuaG9zdFRha2VuKTsKICAgIGlmIChyb29tLm1lbWJlcnMu
bGVuZ3RoID49IGNvbmZpZy5yb29tUGxheWVycykgcmV0dXJuIGNsb3NlV2l0aCh3cywgQ0xPU0Uu
cm9vbUZ1bGwpOwogICAgd2hpbGUgKHJvb20ubWVtYmVycy5zb21lKChvdGhlcikgPT4gb3RoZXIu
aWQgPT09IHJvb20ubmV4dElkKSkgcm9vbS5uZXh0SWQgPSAocm9vbS5uZXh0SWQgJSAyNTUpICsg
MTsKICAgIGNvbnN0IG1lbWJlciA9IHsKICAgICAgd3MsIHJvb20sIGlkOiByb29tLm5leHRJZCwg
aG9zdDogcm9sZSA9PT0gJ2hvc3QnLCBpbmZvOiBudWxsLCByZWFkeTogZmFsc2UsCiAgICAgIGlu
cHV0OiBuZXcgUm9vbUlucHV0UXVldWUoUk9PTV9MSU1JVFMucXVldWUpLCBwcmVzZW50OiB0cnVl
LCBpbmRleDogLTEsCiAgICB9OwogICAgcm9vbS5uZXh0SWQgPSAocm9vbS5uZXh0SWQgJSAyNTUp
ICsgMTsKICAgIHJvb20ubWVtYmVycy5wdXNoKG1lbWJlcik7CiAgICBpZiAobWVtYmVyLmhvc3Qp
IHJvb20uaG9zdCA9IG1lbWJlcjsKICAgIHdzLm9uKCdtZXNzYWdlJywgKGRhdGEsIGlzQmluYXJ5
KSA9PiBvbkdyb3VwTWVzc2FnZShtZW1iZXIsIGRhdGEsIGlzQmluYXJ5KSk7CiAgICB3cy5vbign
Y2xvc2UnLCAoKSA9PiBsZWF2ZUdyb3VwKG1lbWJlcikpOwogICAgLy8gKGBkaXJlY3RgOiB0aGlz
IHJlbGF5IHBhc3NlcyBvbiBkaXJlY3QgY29ubmVjdGlvbiBzZXQtdXBzLCBhbmQgdGhlIGhvc3Qn
cyBwYWdlIGtlZXBzIHRoZSBiZWF0IGJ5CiAgICAvLyB0aGVzZSBydWxlcyB3aGVuIGl0IHRha2Vz
IGl0IG92ZXIuKQogICAgc2VuZENvbnRyb2wod3MsIHsKICAgICAgdDogJ3dlbGNvbWUnLCB2OiAy
LCByb29tOiBjb2RlLCBob3N0OiBtZW1iZXIuaG9zdCwgaWQ6IG1lbWJlci5pZCwKICAgICAgZGly
ZWN0OiB7IHJlcGVhdDogY29uZmlnLnJlcGVhdExpbWl0LCBncmFjZTogY29uZmlnLnN0YXJ0R3Jh
Y2VNcywgYnVmZmVyZWQ6IGNvbmZpZy5tYXhCdWZmZXJlZEJ5dGVzIH0sCiAgICB9KTsKICAgIGNv
bnN0IHdlbGNvbWUgPSBCdWZmZXIuYWxsb2MoNSArIGNvZGUubGVuZ3RoKTsKICAgIHdlbGNvbWVb
MF0gPSBtZW1iZXIuaWQ7CiAgICAvLyBGbGFnczogYml0IDAgdGhlIGhvc3Q7IGJpdHMgMS0yIHRo
ZSBiZWF0J3MgdGhpcmRzIG9mIGEgbWlsbGlzZWNvbmQgYmV5b25kIHdlbGNvbWVbM10uCiAgICBj
b25zdCB0aGlyZHMgPSBNYXRoLnJvdW5kKGNvbmZpZy50aWNrTXMgKiAzKTsKICAgIHdlbGNvbWVb
MV0gPSAobWVtYmVyLmhvc3QgPyAxIDogMCkgfCAoKHRoaXJkcyAlIDMpIDw8IDEpOwogICAgd2Vs
Y29tZVsyXSA9IGNvbmZpZy5yb29tUGxheWVyczsKICAgIHdlbGNvbWVbM10gPSBNYXRoLm1pbigy
NTUsIE1hdGguZmxvb3IodGhpcmRzIC8gMykpOwogICAgd2VsY29tZVs0XSA9IGNvZGUubGVuZ3Ro
OwogICAgd2VsY29tZS53cml0ZShjb2RlLCA1LCAnbGF0aW4xJyk7CiAgICBzZW5kQmluYXJ5KHdz
LCBwYWNrZXQoS0lORC53ZWxjb21lLCB3ZWxjb21lKSk7CiAgICBzZW5kTG9iYnkocm9vbSwgbWVt
YmVyKTsKICAgIGxvZyhgcm9vbSAke2NvZGV9OiAke3JvbGV9IGFycml2ZWQgKCR7cm9vbS5tZW1i
ZXJzLmxlbmd0aH0gaW4gdGhlIHJvb20pYCk7CiAgfQoKICAvLyBUaGUgcGxheWVycyB3aG8gc2Fp
ZCBoZWxsbywgdGhlIGhvc3QgZmlyc3QsIHRoZW4gaW4gdGhlIG9yZGVyIHRoZXkgY2FtZS4KICBm
dW5jdGlvbiBsaXN0ZWQocm9vbSkgewogICAgY29uc3Qga25vd24gPSByb29tLm1lbWJlcnMuZmls
dGVyKChtZW1iZXIpID0+IG1lbWJlci5pbmZvKTsKICAgIHJldHVybiBrbm93bi5maWx0ZXIoKG1l
bWJlcikgPT4gbWVtYmVyLmhvc3QpLmNvbmNhdChrbm93bi5maWx0ZXIoKG1lbWJlcikgPT4gIW1l
bWJlci5ob3N0KSk7CiAgfQoKICBmdW5jdGlvbiBkZXNjcmliZVBsYXllcnMobGlzdCkgewogICAg
Y29uc3QgcGFydHMgPSBbQnVmZmVyLmZyb20oW2xpc3QubGVuZ3RoXSldOwogICAgZm9yIChjb25z
dCBtZW1iZXIgb2YgbGlzdCkgcGFydHMucHVzaChCdWZmZXIuZnJvbShbbWVtYmVyLmlkLCBtZW1i
ZXIuaG9zdCA/IDEgOiAwLCBtZW1iZXIuaW5mby5sZW5ndGhdKSwgbWVtYmVyLmluZm8pOwogICAg
cmV0dXJuIEJ1ZmZlci5jb25jYXQocGFydHMpOwogIH0KCiAgZnVuY3Rpb24gc2VuZExvYmJ5KHJv
b20sIG9ubHkpIHsKICAgIGNvbnN0IGxpc3QgPSBsaXN0ZWQocm9vbSk7CiAgICBjb25zdCBtZXNz
YWdlID0gcGFja2V0KEtJTkQubG9iYnksIGRlc2NyaWJlUGxheWVycyhsaXN0KSk7CiAgICBmb3Ig
KGNvbnN0IG1lbWJlciBvZiBvbmx5ID8gW29ubHldIDogcm9vbS5tZW1iZXJzKSB7CiAgICAgIHNl
bmRCaW5hcnkobWVtYmVyLndzLCBtZXNzYWdlKTsKICAgICAgc2VuZENvbnRyb2wobWVtYmVyLndz
LCB7IHQ6ICdyb29tJywgcGxheWVyczogbGlzdC5sZW5ndGgsIHN0YXJ0ZWQ6IGZhbHNlIH0pOwog
ICAgfQogIH0KCiAgZnVuY3Rpb24gb25Hcm91cE1lc3NhZ2UobWVtYmVyLCBkYXRhLCBpc0JpbmFy
eSkgewogICAgY29uc3QgeyB3cywgcm9vbSB9ID0gbWVtYmVyOwogICAgaWYgKHJvb20uZW5kZWQg
fHwgIXJvb20ubWVtYmVycy5pbmNsdWRlcyhtZW1iZXIpKSByZXR1cm47CiAgICBpZiAoIXdzLm1l
c3NhZ2VCdWRnZXQudGFrZSgxKSB8fCAhd3MuYnl0ZUJ1ZGdldC50YWtlKGRhdGEubGVuZ3RoKSkg
ewogICAgICBsb2coYHJvb20gJHtyb29tLmNvZGV9OiByYXRlIGxpbWl0YCk7CiAgICAgIHJldHVy
biBjbG9zZVdpdGgod3MsIENMT1NFLnJhdGVMaW1pdGVkKTsKICAgIH0KICAgIGlmICghaXNCaW5h
cnkpIHJldHVybiBoYW5kbGVHcm91cFRleHQobWVtYmVyLCBkYXRhKTsKICAgIGxldCBhdCA9IDA7
CiAgICB3aGlsZSAoYXQgPCBkYXRhLmxlbmd0aCkgewogICAgICBpZiAoZGF0YS5sZW5ndGggLSBh
dCA8IDMpIHJldHVybiBjbG9zZVdpdGgod3MsIENMT1NFLnByb3RvY29sKTsKICAgICAgY29uc3Qg
a2luZCA9IGRhdGFbYXRdOwogICAgICBjb25zdCBsZW5ndGggPSBkYXRhLnJlYWRVSW50MTZMRShh
dCArIDEpOwogICAgICBpZiAoZGF0YS5sZW5ndGggLSBhdCAtIDMgPCBsZW5ndGgpIHJldHVybiBj
bG9zZVdpdGgod3MsIENMT1NFLnByb3RvY29sKTsKICAgICAgY29uc3QgcHJvYmxlbSA9IGhhbmRs
ZUdyb3VwTWVzc2FnZShtZW1iZXIsIGtpbmQsIGRhdGEuc3ViYXJyYXkoYXQgKyAzLCBhdCArIDMg
KyBsZW5ndGgpKTsKICAgICAgaWYgKHByb2JsZW0pIHJldHVybiBjbG9zZVdpdGgod3MsIHByb2Js
ZW0pOwogICAgICBpZiAocm9vbS5lbmRlZCB8fCAhcm9vbS5tZW1iZXJzLmluY2x1ZGVzKG1lbWJl
cikpIHJldHVybjsKICAgICAgYXQgKz0gMyArIGxlbmd0aDsKICAgIH0KICB9CgogIC8vIEEgcGFn
ZSdzIHRleHQgbWVzc2FnZSAoZGlyZWN0IGNvbm5lY3Rpb25zLCBzZWUgYWJvdmUpOyBhbnl0aGlu
ZyBlbHNlIGlzIGlnbm9yZWQuCiAgZnVuY3Rpb24gaGFuZGxlR3JvdXBUZXh0KG1lbWJlciwgZGF0
YSkgewogICAgY29uc3Qgcm9vbSA9IG1lbWJlci5yb29tOwogICAgaWYgKGRhdGEubGVuZ3RoID4g
U0lHTkFMX0xJTUlUKSByZXR1cm4gbnVsbDsKICAgIGxldCBtZXNzYWdlOwogICAgdHJ5IHsgbWVz
c2FnZSA9IEpTT04ucGFyc2UoZGF0YS50b1N0cmluZygndXRmOCcpKTsgfSBjYXRjaCAoZXJyb3Ip
IHsgcmV0dXJuIG51bGw7IH0KICAgIGlmICghbWVzc2FnZSB8fCB0eXBlb2YgbWVzc2FnZSAhPT0g
J29iamVjdCcpIHJldHVybiBudWxsOwogICAgaWYgKG1lc3NhZ2UudCA9PT0gJ3BpbmcnKSB7CiAg
ICAgIGlmIChOdW1iZXIuaXNGaW5pdGUobWVzc2FnZS5uKSkgc2VuZENvbnRyb2wobWVtYmVyLndz
LCB7IHQ6ICdwb25nJywgbjogbWVzc2FnZS5uIH0pOwogICAgfSBlbHNlIGlmIChtZXNzYWdlLnQg
PT09ICdzaWduYWwnKSB7CiAgICAgIGlmICghbWVzc2FnZS5kYXRhIHx8IHR5cGVvZiBtZXNzYWdl
LmRhdGEgIT09ICdvYmplY3QnKSByZXR1cm4gbnVsbDsKICAgICAgLy8gQmV0d2VlbiB0aGUgaG9z
dCBhbmQgYW5vdGhlciBwbGF5ZXIgb25seS4KICAgICAgY29uc3QgdGFyZ2V0ID0gbWVzc2FnZS50
byA9PT0gJ2hvc3QnID8gcm9vbS5ob3N0IDogcm9vbS5tZW1iZXJzLmZpbmQoKG90aGVyKSA9PiBv
dGhlci5pZCA9PT0gbWVzc2FnZS50byk7CiAgICAgIGlmICghdGFyZ2V0IHx8IHRhcmdldCA9PT0g
bWVtYmVyIHx8ICghbWVtYmVyLmhvc3QgJiYgIXRhcmdldC5ob3N0KSkgcmV0dXJuIG51bGw7CiAg
ICAgIHNlbmRDb250cm9sKHRhcmdldC53cywgeyB0OiAnc2lnbmFsJywgZnJvbTogbWVtYmVyLmlk
LCBkYXRhOiBtZXNzYWdlLmRhdGEgfSk7CiAgICB9IGVsc2UgaWYgKG1lc3NhZ2UudCA9PT0gJ2Jl
YXQnKSB7CiAgICAgIGlmIChtZW1iZXIuaG9zdCAmJiAhcm9vbS5zdGFydGVkKSByb29tLmJlYXRC
eSA9IG1lc3NhZ2UuYnkgPT09ICdob3N0JyA/ICdob3N0JyA6ICdyZWxheSc7CiAgICB9CiAgICBy
ZXR1cm4gbnVsbDsKICB9CgogIC8vIFJldHVybnMgdGhlIGNsb3NlIGNvZGUgYW5kIHJlYXNvbiBm
b3IgYSBtZXNzYWdlIHRoZSBnYW1lIHNob3VsZCBub3QgaGF2ZSBzZW50LgogIGZ1bmN0aW9uIGhh
bmRsZUdyb3VwTWVzc2FnZShtZW1iZXIsIGtpbmQsIHBheWxvYWQpIHsKICAgIGNvbnN0IHJvb20g
PSBtZW1iZXIucm9vbTsKICAgIC8vIFRoZSBob3N0J3MgcGFnZSBrZWVwcyB0aGUgYmVhdDogdGhl
IGdhbWVzJyBJTlBVVCwgUkVBRFkgYW5kIENIRUNLIGdvIHRvIGl0LCBub3QgaGVyZS4KICAgIGlm
IChyb29tLnN0YXJ0ZWQgJiYgcm9vbS5iZWF0QnkgPT09ICdob3N0JyAmJiAoa2luZCA9PT0gS0lO
RC5pbnB1dCB8fCBraW5kID09PSBLSU5ELnJlYWR5IHx8IGtpbmQgPT09IEtJTkQuY2hlY2spKSBy
ZXR1cm4gbnVsbDsKICAgIGlmIChraW5kID09PSBLSU5ELmhlbGxvKSB7CiAgICAgIGlmIChtZW1i
ZXIuaW5mbyB8fCByb29tLnN0YXJ0ZWQgfHwgcGF5bG9hZC5sZW5ndGggPCAxKSByZXR1cm4gQ0xP
U0UucHJvdG9jb2w7CiAgICAgIGNvbnN0IGxlbmd0aCA9IHBheWxvYWRbMF07CiAgICAgIGlmICgh
bGVuZ3RoIHx8IGxlbmd0aCA+IFJPT01fTElNSVRTLnByb2ZpbGUgfHwgcGF5bG9hZC5sZW5ndGgg
PCAxICsgbGVuZ3RoKSByZXR1cm4gQ0xPU0UucHJvdG9jb2w7CiAgICAgIGNvbnN0IHByb2ZpbGUg
PSBCdWZmZXIuZnJvbShwYXlsb2FkLnN1YmFycmF5KDEsIDEgKyBsZW5ndGgpKTsKICAgICAgY29u
c3QgaW5mbyA9IEJ1ZmZlci5mcm9tKHBheWxvYWQuc3ViYXJyYXkoMSArIGxlbmd0aCkpOwogICAg
ICBpZiAoaW5mby5sZW5ndGggPiBST09NX0xJTUlUUy5pbmZvKSByZXR1cm4gQ0xPU0UucHJvdG9j
b2w7CiAgICAgIGlmIChyb29tLnByb2ZpbGUgJiYgIXJvb20ucHJvZmlsZS5lcXVhbHMocHJvZmls
ZSkpIHJldHVybiBDTE9TRS5taXNtYXRjaDsKICAgICAgcm9vbS5wcm9maWxlID0gcm9vbS5wcm9m
aWxlIHx8IHByb2ZpbGU7CiAgICAgIG1lbWJlci5pbmZvID0gaW5mbzsKICAgICAgc2VuZExvYmJ5
KHJvb20pOwogICAgICByZXR1cm4gbnVsbDsKICAgIH0KICAgIGlmIChraW5kID09PSBLSU5ELnN0
YXJ0KSB7CiAgICAgIGlmICghbWVtYmVyLmhvc3QgfHwgIW1lbWJlci5pbmZvIHx8IHJvb20uc3Rh
cnRlZCB8fCBwYXlsb2FkLmxlbmd0aCA+IFJPT01fTElNSVRTLnNldHVwKSByZXR1cm4gQ0xPU0Uu
cHJvdG9jb2w7CiAgICAgIC8vIFNvbWVib2R5IGxlZnQganVzdCBiZWZvcmU6IHRoZSBob3N0IHNl
ZXMgdGhlIGxpc3QgYWdhaW4gaW5zdGVhZC4KICAgICAgaWYgKGxpc3RlZChyb29tKS5sZW5ndGgg
PCAyKSBzZW5kTG9iYnkocm9vbSwgbWVtYmVyKTsKICAgICAgZWxzZSBzdGFydEdyb3VwKHJvb20s
IEJ1ZmZlci5mcm9tKHBheWxvYWQpKTsKICAgICAgcmV0dXJuIG51bGw7CiAgICB9CiAgICBpZiAo
a2luZCA9PT0gS0lORC5pbnB1dCkgewogICAgICBpZiAoIXJvb20uc3RhcnRlZCB8fCBtZW1iZXIu
aW5kZXggPCAwIHx8IHBheWxvYWQubGVuZ3RoID4gUk9PTV9MSU1JVFMuaW5wdXQpIHJldHVybiBD
TE9TRS5wcm90b2NvbDsKICAgICAgbWVtYmVyLmlucHV0LnB1c2gocGF5bG9hZCk7CiAgICAgIHJl
dHVybiBudWxsOwogICAgfQogICAgaWYgKGtpbmQgPT09IEtJTkQucmVhZHkpIHsKICAgICAgaWYg
KCFyb29tLnN0YXJ0ZWQgfHwgbWVtYmVyLmluZGV4IDwgMCB8fCBwYXlsb2FkLmxlbmd0aCkgcmV0
dXJuIENMT1NFLnByb3RvY29sOwogICAgICBtZW1iZXIucmVhZHkgPSB0cnVlOwogICAgICBpZiAo
cm9vbS5vcmRlci5ldmVyeSgob3RoZXIpID0+IG90aGVyLnJlYWR5IHx8ICFvdGhlci5wcmVzZW50
KSkgc3RhcnRCZWF0KHJvb20pOwogICAgICByZXR1cm4gbnVsbDsKICAgIH0KICAgIGlmIChraW5k
ID09PSBLSU5ELmNoZWNrKSB7CiAgICAgIGlmICghcm9vbS5zdGFydGVkIHx8IG1lbWJlci5pbmRl
eCA8IDAgfHwgcGF5bG9hZC5sZW5ndGggIT09IDYpIHJldHVybiBDTE9TRS5wcm90b2NvbDsKICAg
ICAgY29uc3QgbWVzc2FnZSA9IHBhY2tldChLSU5ELmNoZWNrZWQsIEJ1ZmZlci5jb25jYXQoW0J1
ZmZlci5mcm9tKFttZW1iZXIuaW5kZXhdKSwgcGF5bG9hZF0pKTsKICAgICAgZm9yIChjb25zdCBv
dGhlciBvZiByb29tLm9yZGVyKSBpZiAob3RoZXIgIT09IG1lbWJlciAmJiBvdGhlci5wcmVzZW50
KSBzZW5kQmluYXJ5KG90aGVyLndzLCBtZXNzYWdlKTsKICAgICAgcmV0dXJuIG51bGw7CiAgICB9
CiAgICByZXR1cm4gQ0xPU0UucHJvdG9jb2w7CiAgfQoKICBmdW5jdGlvbiBzdGFydEdyb3VwKHJv
b20sIHNldHVwKSB7CiAgICBjbGVhclRpbWVvdXQocm9vbS5sb2JieVRpbWVyKTsKICAgIHJvb20u
c3RhcnRlZCA9IHRydWU7CiAgICByb29tLm9yZGVyID0gbGlzdGVkKHJvb20pOwogICAgcm9vbS5v
cmRlci5mb3JFYWNoKChtZW1iZXIsIGluZGV4KSA9PiB7IG1lbWJlci5pbmRleCA9IGluZGV4OyB9
KTsKICAgIC8vIEEgZ2FtZSBzdGlsbCBjb25uZWN0aW5nIGhhcyBtaXNzZWQgdGhlIHN0YXJ0Lgog
ICAgZm9yIChjb25zdCBtZW1iZXIgb2Ygcm9vbS5tZW1iZXJzKSBpZiAoIW1lbWJlci5pbmZvKSBj
bG9zZVdpdGgobWVtYmVyLndzLCBDTE9TRS5zdGFydGVkKTsKICAgIGNvbnN0IGxlbmd0aCA9IEJ1
ZmZlci5hbGxvYygyKTsKICAgIGxlbmd0aC53cml0ZVVJbnQxNkxFKHNldHVwLmxlbmd0aCwgMCk7
CiAgICBjb25zdCBtZXNzYWdlID0gcGFja2V0KEtJTkQuc3RhcnRlZCwgQnVmZmVyLmNvbmNhdChb
ZGVzY3JpYmVQbGF5ZXJzKHJvb20ub3JkZXIpLCBsZW5ndGgsIHNldHVwXSkpOwogICAgY29uc3Qg
aG9zdEJlYXQgPSByb29tLmJlYXRCeSA9PT0gJ2hvc3QnICYmIHJvb20uaG9zdCAmJiByb29tLmhv
c3QuaW5kZXggPj0gMDsKICAgIGlmICghaG9zdEJlYXQpIHJvb20uYmVhdEJ5ID0gJ3JlbGF5JzsK
ICAgIGZvciAoY29uc3QgbWVtYmVyIG9mIHJvb20ub3JkZXIpIHsKICAgICAgLy8gKEJlZm9yZSBT
VEFSVEVELCBzbyB0aGF0IHRoZSBwYWdlIHNlbmRzIHRoZSBnYW1lJ3MgUkVBRFkgYW5kIGlucHV0
IHRoZSByaWdodCB3YXkuKQogICAgICBpZiAoaG9zdEJlYXQpIHNlbmRDb250cm9sKG1lbWJlci53
cywgeyB0OiAnYmVhdCcsIGJ5OiAnaG9zdCcsIGhvc3Q6IHJvb20uaG9zdC5pZCB9KTsKICAgICAg
c2VuZEJpbmFyeShtZW1iZXIud3MsIG1lc3NhZ2UpOwogICAgICBzZW5kQ29udHJvbChtZW1iZXIu
d3MsIHsgdDogJ3Jvb20nLCBwbGF5ZXJzOiByb29tLm9yZGVyLmxlbmd0aCwgc3RhcnRlZDogdHJ1
ZSB9KTsKICAgIH0KICAgIGlmICghaG9zdEJlYXQpIHJvb20uZ3JhY2VUaW1lciA9IHNldFRpbWVv
dXQoKCkgPT4gc3RhcnRCZWF0KHJvb20pLCBjb25maWcuc3RhcnRHcmFjZU1zKTsKICAgIGxvZyhg
cm9vbSAke3Jvb20uY29kZX06IHN0YXJ0ZWQgd2l0aCAke3Jvb20ub3JkZXIubGVuZ3RofSBwbGF5
ZXJzJHtob3N0QmVhdCA/ICcsIHRoZSBiZWF0IGtlcHQgYnkgdGhlIGhvc3QnIDogJyd9YCk7CiAg
fQoKICBmdW5jdGlvbiBzdGFydEJlYXQocm9vbSkgewogICAgaWYgKHJvb20udGlja2luZyB8fCBy
b29tLmVuZGVkKSByZXR1cm47CiAgICBjbGVhclRpbWVvdXQocm9vbS5ncmFjZVRpbWVyKTsKICAg
IHJvb20udGlja2luZyA9IHRydWU7CiAgICByb29tLnRpY2tTdGFydCA9IHBlcmZvcm1hbmNlLm5v
dygpOwogICAgcm9vbS50aWNrcyA9IDA7CiAgICBzY2hlZHVsZUJlYXQocm9vbSk7CiAgfQoKICBm
dW5jdGlvbiBzY2hlZHVsZUJlYXQocm9vbSkgewogICAgY29uc3QgZHVlID0gcm9vbS50aWNrU3Rh
cnQgKyAocm9vbS50aWNrcyArIDEpICogY29uZmlnLnRpY2tNczsKICAgIHJvb20udGlja1RpbWVy
ID0gc2V0VGltZW91dCgoKSA9PiBydW5CZWF0cyhyb29tKSwgTWF0aC5tYXgoMCwgZHVlIC0gcGVy
Zm9ybWFuY2Uubm93KCkpKTsKICB9CgogIC8vIEJlYXRzIGFyZSBjb3VudGVkIGZyb20gdGhlIHN0
YXJ0LCBzbyB0aW1lciBkZWxheXMgZG8gbm90IGFkZCB1cDsgYWZ0ZXIgYSBzdGFsbCBvZiB0aGUg
d2hvbGUKICAvLyBwcm9jZXNzIGEgZmV3IG1pc3NlZCBiZWF0cyBhcmUgc2VudCBhdCBvbmNlLCBh
bmQgYSBsb25nZXIgb25lIHJlc3RhcnRzIHRoZSBjb3VudC4KICBmdW5jdGlvbiBydW5CZWF0cyhy
b29tKSB7CiAgICBpZiAocm9vbS5lbmRlZCkgcmV0dXJuOwogICAgY29uc3Qgbm93ID0gcGVyZm9y
bWFuY2Uubm93KCk7CiAgICBjb25zdCBkdWUgPSBNYXRoLmZsb29yKChub3cgLSByb29tLnRpY2tT
dGFydCkgLyBjb25maWcudGlja01zKSAtIHJvb20udGlja3M7CiAgICBmb3IgKGxldCBjb3VudCA9
IDA7IGNvdW50IDwgTWF0aC5taW4oZHVlLCA0KSAmJiAhcm9vbS5lbmRlZDsgY291bnQgKz0gMSkg
ewogICAgICByb29tLnRpY2tzICs9IDE7CiAgICAgIGJlYXQocm9vbSk7CiAgICB9CiAgICBpZiAo
cm9vbS5lbmRlZCkgcmV0dXJuOwogICAgaWYgKGR1ZSA+IDQpIHJvb20udGlja1N0YXJ0ID0gbm93
IC0gcm9vbS50aWNrcyAqIGNvbmZpZy50aWNrTXM7CiAgICBzY2hlZHVsZUJlYXQocm9vbSk7CiAg
fQoKICBmdW5jdGlvbiBiZWF0KHJvb20pIHsKICAgIGxldCBmcmVzaCA9IDA7CiAgICBsZXQgcHJl
c2VudCA9IDA7CiAgICBjb25zdCBwYXJ0cyA9IFtdOwogICAgZm9yIChjb25zdCBtZW1iZXIgb2Yg
cm9vbS5vcmRlcikgewogICAgICBsZXQgaW5wdXQgPSBFTVBUWTsKICAgICAgaWYgKG1lbWJlci5w
cmVzZW50KSB7CiAgICAgICAgcHJlc2VudCB8PSAxIDw8IG1lbWJlci5pbmRleDsKICAgICAgICBp
ZiAobWVtYmVyLmlucHV0LmZyZXNoKSBmcmVzaCB8PSAxIDw8IG1lbWJlci5pbmRleDsKICAgICAg
ICBpbnB1dCA9IG1lbWJlci5pbnB1dC5uZXh0KGNvbmZpZy5yZXBlYXRMaW1pdCk7CiAgICAgIH0K
ICAgICAgcGFydHMucHVzaChCdWZmZXIuZnJvbShbaW5wdXQubGVuZ3RoXSksIGlucHV0KTsKICAg
IH0KICAgIGNvbnN0IGhlYWRlciA9IEJ1ZmZlci5hbGxvYyg3KTsKICAgIGhlYWRlci53cml0ZVVJ
bnQzMkxFKHJvb20uZnJhbWUgJSA0Mjk0OTY3Mjk2LCAwKTsKICAgIGhlYWRlcls0XSA9IHJvb20u
b3JkZXIubGVuZ3RoOwogICAgaGVhZGVyWzVdID0gZnJlc2g7CiAgICBoZWFkZXJbNl0gPSBwcmVz
ZW50OwogICAgcm9vbS5mcmFtZSArPSAxOwogICAgY29uc3QgbWVzc2FnZSA9IHBhY2tldChLSU5E
LmZyYW1lLCBCdWZmZXIuY29uY2F0KFtoZWFkZXIsIC4uLnBhcnRzXSkpOwogICAgZm9yIChjb25z
dCBtZW1iZXIgb2Ygcm9vbS5vcmRlcikgewogICAgICBpZiAoIW1lbWJlci5wcmVzZW50KSBjb250
aW51ZTsKICAgICAgaWYgKG1lbWJlci53cy5idWZmZXJlZEFtb3VudCA+IGNvbmZpZy5tYXhCdWZm
ZXJlZEJ5dGVzKSB7CiAgICAgICAgY2xvc2VXaXRoKG1lbWJlci53cywgQ0xPU0Uuc2xvd0NsaWVu
dCk7CiAgICAgICAgY29udGludWU7CiAgICAgIH0KICAgICAgc2VuZEJpbmFyeShtZW1iZXIud3Ms
IG1lc3NhZ2UpOwogICAgfQogIH0KCiAgZnVuY3Rpb24gbGVhdmVHcm91cChtZW1iZXIpIHsKICAg
IGNvbnN0IHJvb20gPSBtZW1iZXIucm9vbTsKICAgIGNvbnN0IHBvc2l0aW9uID0gcm9vbS5tZW1i
ZXJzLmluZGV4T2YobWVtYmVyKTsKICAgIGlmIChwb3NpdGlvbiA+PSAwKSByb29tLm1lbWJlcnMu
c3BsaWNlKHBvc2l0aW9uLCAxKTsKICAgIGlmIChyb29tLmVuZGVkKSByZXR1cm47CiAgICBpZiAo
IXJvb20uc3RhcnRlZCkgewogICAgICBpZiAobWVtYmVyLmhvc3QpIHsKICAgICAgICByb29tLmhv
c3QgPSBudWxsOwogICAgICAgIGVuZEdyb3VwKHJvb20sIENMT1NFLmhvc3RMZWZ0KTsKICAgICAg
fSBlbHNlIGlmICghcm9vbS5tZW1iZXJzLmxlbmd0aCkgewogICAgICAgIGVuZEdyb3VwKHJvb20p
OwogICAgICB9IGVsc2UgaWYgKG1lbWJlci5pbmZvKSB7CiAgICAgICAgc2VuZExvYmJ5KHJvb20p
OwogICAgICB9CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChyb29tLmJlYXRCeSA9PT0gJ2hv
c3QnKSB7CiAgICAgIC8vIFRoZSBiZWF0IGxlYXZlcyB3aXRoIHRoZSBob3N0LiBBbm90aGVyIHBs
YXllcjogdGhlIGhvc3QncyBwYWdlIHNlbmRzIExFRlQgYW1vbmcgaXRzIGZyYW1lcy4KICAgICAg
aWYgKG1lbWJlci5ob3N0KSByZXR1cm4gZW5kR3JvdXAocm9vbSwgQ0xPU0UuaG9zdExlZnQpOwog
ICAgICBpZiAobWVtYmVyLmluZGV4ID49IDAgJiYgbWVtYmVyLnByZXNlbnQpIHsKICAgICAgICBt
ZW1iZXIucHJlc2VudCA9IGZhbHNlOwogICAgICAgIGNvbnN0IHBsYXllcnMgPSByb29tLm9yZGVy
LmZpbHRlcigob3RoZXIpID0+IG90aGVyLnByZXNlbnQpLmxlbmd0aDsKICAgICAgICBpZiAocm9v
bS5ob3N0KSBzZW5kQ29udHJvbChyb29tLmhvc3Qud3MsIHsgdDogJ2xlZnQnLCBpZDogbWVtYmVy
LmlkIH0pOwogICAgICAgIGZvciAoY29uc3Qgb3RoZXIgb2Ygcm9vbS5vcmRlcikgaWYgKG90aGVy
LnByZXNlbnQpIHNlbmRDb250cm9sKG90aGVyLndzLCB7IHQ6ICdyb29tJywgcGxheWVycywgc3Rh
cnRlZDogdHJ1ZSB9KTsKICAgICAgICBsb2coYHJvb20gJHtyb29tLmNvZGV9OiBwbGF5ZXIgJHtt
ZW1iZXIuaW5kZXggKyAxfSBsZWZ0YCk7CiAgICAgIH0KICAgICAgaWYgKCFyb29tLm9yZGVyLnNv
bWUoKG90aGVyKSA9PiBvdGhlci5wcmVzZW50KSkgZW5kR3JvdXAocm9vbSk7CiAgICAgIHJldHVy
bjsKICAgIH0KICAgIGlmIChtZW1iZXIuaW5kZXggPj0gMCAmJiBtZW1iZXIucHJlc2VudCkgewog
ICAgICBtZW1iZXIucHJlc2VudCA9IGZhbHNlOwogICAgICBtZW1iZXIuaW5wdXQgPSBudWxsOwog
ICAgICBjb25zdCBtZXNzYWdlID0gcGFja2V0KEtJTkQubGVmdCwgQnVmZmVyLmZyb20oW21lbWJl
ci5pbmRleF0pKTsKICAgICAgY29uc3QgcGxheWVycyA9IHJvb20ub3JkZXIuZmlsdGVyKChvdGhl
cikgPT4gb3RoZXIucHJlc2VudCkubGVuZ3RoOwogICAgICBmb3IgKGNvbnN0IG90aGVyIG9mIHJv
b20ub3JkZXIpIHsKICAgICAgICBpZiAoIW90aGVyLnByZXNlbnQpIGNvbnRpbnVlOwogICAgICAg
IHNlbmRCaW5hcnkob3RoZXIud3MsIG1lc3NhZ2UpOwogICAgICAgIHNlbmRDb250cm9sKG90aGVy
LndzLCB7IHQ6ICdyb29tJywgcGxheWVycywgc3RhcnRlZDogdHJ1ZSB9KTsKICAgICAgfQogICAg
ICBsb2coYHJvb20gJHtyb29tLmNvZGV9OiBwbGF5ZXIgJHttZW1iZXIuaW5kZXggKyAxfSBsZWZ0
YCk7CiAgICB9CiAgICBpZiAoIXJvb20ub3JkZXIuc29tZSgob3RoZXIpID0+IG90aGVyLnByZXNl
bnQpKSBlbmRHcm91cChyb29tKTsKICAgIGVsc2UgaWYgKHJvb20ub3JkZXIuZXZlcnkoKG90aGVy
KSA9PiBvdGhlci5yZWFkeSB8fCAhb3RoZXIucHJlc2VudCkpIHN0YXJ0QmVhdChyb29tKTsKICB9
CgogIGZ1bmN0aW9uIGVuZEdyb3VwKHJvb20sIHJlYXNvbikgewogICAgaWYgKHJvb20uZW5kZWQp
IHJldHVybjsKICAgIHJvb20uZW5kZWQgPSB0cnVlOwogICAgY2xlYXJUaW1lb3V0KHJvb20ubG9i
YnlUaW1lcik7CiAgICBjbGVhclRpbWVvdXQocm9vbS5ncmFjZVRpbWVyKTsKICAgIGNsZWFyVGlt
ZW91dChyb29tLnRpY2tUaW1lcik7CiAgICBpZiAoZ3JvdXBzLmdldChyb29tLmNvZGUpID09PSBy
b29tKSBncm91cHMuZGVsZXRlKHJvb20uY29kZSk7CiAgICBmb3IgKGNvbnN0IG1lbWJlciBvZiBy
b29tLm1lbWJlcnMuc2xpY2UoKSkgY2xvc2VXaXRoKG1lbWJlci53cywgcmVhc29uIHx8IENMT1NF
LnNodXRkb3duKTsKICAgIGxvZyhgcm9vbSAke3Jvb20uY29kZX06IGVuZGVkYCk7CiAgfQoKICAv
LyBTaXplIG9mIHRoZSBpbnN0YWxsZXIgZmlsZSwgb3IgMCB3aGVuIG5vbmUgaXMgY29uZmlndXJl
ZCBvciByZWFkYWJsZS4KICBmdW5jdGlvbiBpbnN0YWxsZXJTaXplKCkgewogICAgaWYgKCFjb25m
aWcuaW5zdGFsbGVyRmlsZSkgcmV0dXJuIDA7CiAgICB0cnkgewogICAgICBjb25zdCBzdGF0ID0g
ZnMuc3RhdFN5bmMoY29uZmlnLmluc3RhbGxlckZpbGUpOwogICAgICByZXR1cm4gc3RhdC5pc0Zp
bGUoKSA/IHN0YXQuc2l6ZSA6IDA7CiAgICB9IGNhdGNoIHsKICAgICAgcmV0dXJuIDA7CiAgICB9
CiAgfQoKICBmdW5jdGlvbiBzZXJ2ZUluc3RhbGxlcihyZXEsIHJlcykgewogICAgY29uc3QgaGVh
ZGVycyA9IHsgJ2NhY2hlLWNvbnRyb2wnOiAncHVibGljLCBtYXgtYWdlPTg2NDAwJywgJ3gtY29u
dGVudC10eXBlLW9wdGlvbnMnOiAnbm9zbmlmZicsIC4uLmFsbG93T3JpZ2luKHJlcSkgfTsKICAg
IGlmIChyZXEubWV0aG9kICE9PSAnR0VUJyAmJiByZXEubWV0aG9kICE9PSAnSEVBRCcpIHsKICAg
ICAgcmVzLndyaXRlSGVhZCg0MDUsIHsgLi4uaGVhZGVycywgYWxsb3c6ICdHRVQsIEhFQUQnIH0p
OwogICAgICByZXMuZW5kKCk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIGNvbnN0IHNpemUgPSBp
bnN0YWxsZXJTaXplKCk7CiAgICBpZiAoIXNpemUpIHsKICAgICAgcmVzLndyaXRlSGVhZCg0MDQs
IGhlYWRlcnMpOwogICAgICByZXMuZW5kKCk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChy
ZXEubWV0aG9kID09PSAnR0VUJyAmJiBjb25maWcuaW5zdGFsbGVyRG93bmxvYWRzUGVySG91cikg
ewogICAgICBjb25zdCBhZGRyZXNzID0gY2xpZW50QWRkcmVzcyhyZXEpOwogICAgICBjb25zdCBu
b3cgPSBEYXRlLm5vdygpOwogICAgICBsZXQgZW50cnkgPSBpbnN0YWxsZXJEb3dubG9hZHMuZ2V0
KGFkZHJlc3MpOwogICAgICBpZiAoIWVudHJ5IHx8IGVudHJ5LnVudGlsIDw9IG5vdykgewogICAg
ICAgIGVudHJ5ID0geyBjb3VudDogMCwgdW50aWw6IG5vdyArIDM2MDAwMDAgfTsKICAgICAgICBp
bnN0YWxsZXJEb3dubG9hZHMuc2V0KGFkZHJlc3MsIGVudHJ5KTsKICAgICAgfQogICAgICBpZiAo
ZW50cnkuY291bnQgPj0gY29uZmlnLmluc3RhbGxlckRvd25sb2Fkc1BlckhvdXIpIHsKICAgICAg
ICByZXMud3JpdGVIZWFkKDQyOSwgeyAuLi5oZWFkZXJzLCAncmV0cnktYWZ0ZXInOiBTdHJpbmco
TWF0aC5jZWlsKChlbnRyeS51bnRpbCAtIG5vdykgLyAxMDAwKSkgfSk7CiAgICAgICAgcmVzLmVu
ZCgpOwogICAgICAgIHJldHVybjsKICAgICAgfQogICAgICBlbnRyeS5jb3VudCArPSAxOwogICAg
fQogICAgcmVzLndyaXRlSGVhZCgyMDAsIHsgLi4uaGVhZGVycywgJ2NvbnRlbnQtdHlwZSc6ICdh
cHBsaWNhdGlvbi9vY3RldC1zdHJlYW0nLCAnY29udGVudC1sZW5ndGgnOiBTdHJpbmcoc2l6ZSkg
fSk7CiAgICBpZiAocmVxLm1ldGhvZCA9PT0gJ0hFQUQnKSB7CiAgICAgIHJlcy5lbmQoKTsKICAg
ICAgcmV0dXJuOwogICAgfQogICAgY29uc3Qgc3RyZWFtID0gZnMuY3JlYXRlUmVhZFN0cmVhbShj
b25maWcuaW5zdGFsbGVyRmlsZSk7CiAgICBzdHJlYW0ub24oJ2Vycm9yJywgKCkgPT4gcmVzLmRl
c3Ryb3koKSk7CiAgICBzdHJlYW0ucGlwZShyZXMpOwogIH0KCiAgLy8gQ3Jvc3Mtb3JpZ2luOiB0
aGUgZ2FtZSBwYWdlIGxpdmVzIGVsc2V3aGVyZSAoR2l0SHViIFBhZ2VzKS4gV2l0aCBhbiBhbGxv
dy1saXN0LCBvbmx5IGl0cyBwYWdlcyBtYXkgcmVhZC4KICBmdW5jdGlvbiBhbGxvd09yaWdpbihy
ZXEpIHsKICAgIGlmICghY29uZmlnLmFsbG93ZWRPcmlnaW5zLmxlbmd0aCkgcmV0dXJuIHsgJ2Fj
Y2Vzcy1jb250cm9sLWFsbG93LW9yaWdpbic6ICcqJyB9OwogICAgY29uc3Qgb3JpZ2luID0gbm9y
bWFsaXplT3JpZ2luKHJlcS5oZWFkZXJzLm9yaWdpbik7CiAgICBpZiAob3JpZ2luICYmIGNvbmZp
Zy5hbGxvd2VkT3JpZ2lucy5pbmNsdWRlcyhvcmlnaW4pKSByZXR1cm4geyAnYWNjZXNzLWNvbnRy
b2wtYWxsb3ctb3JpZ2luJzogcmVxLmhlYWRlcnMub3JpZ2luLCB2YXJ5OiAnT3JpZ2luJyB9Owog
ICAgcmV0dXJuIHt9OwogIH0KCiAgZnVuY3Rpb24gY2xpZW50QWRkcmVzcyhyZXEpIHsKICAgIGlm
IChjb25maWcudHJ1c3RQcm94eSkgewogICAgICAvLyBUaGUgbGFzdCBlbnRyeSBpcyB0aGUgb25l
IG91ciBvd24gcHJveHkgYWRkZWQgKEFwYWNoZSBhcHBlbmRzLCBDYWRkeSByZXBsYWNlcyk7IGVu
dHJpZXMgYmVmb3JlCiAgICAgIC8vIGl0IGNvbWUgZnJvbSB0aGUgY2xpZW50IGFuZCBjb3VsZCBi
ZSBtYWRlIHVwIHRvIHNsaXAgcGFzdCB0aGUgcGVyLWFkZHJlc3MgbGltaXRzLgogICAgICBjb25z
dCBmb3J3YXJkZWQgPSBTdHJpbmcocmVxLmhlYWRlcnNbJ3gtZm9yd2FyZGVkLWZvciddIHx8ICcn
KS5zcGxpdCgnLCcpLm1hcCgocGFydCkgPT4gcGFydC50cmltKCkpLmZpbHRlcihCb29sZWFuKTsK
ICAgICAgaWYgKGZvcndhcmRlZC5sZW5ndGgpIHJldHVybiBmb3J3YXJkZWRbZm9yd2FyZGVkLmxl
bmd0aCAtIDFdOwogICAgfQogICAgcmV0dXJuIHJlcS5zb2NrZXQucmVtb3RlQWRkcmVzcyB8fCAn
dW5rbm93bic7CiAgfQoKICBjb25zdCBoZWFydGJlYXQgPSBzZXRJbnRlcnZhbCgoKSA9PiB7CiAg
ICBmb3IgKGNvbnN0IHdzIG9mIHdzcy5jbGllbnRzKSB7CiAgICAgIGlmICghd3MuaXNBbGl2ZSkg
eyB3cy50ZXJtaW5hdGUoKTsgY29udGludWU7IH0KICAgICAgd3MuaXNBbGl2ZSA9IGZhbHNlOwog
ICAgICB0cnkgeyB3cy5waW5nKCk7IH0gY2F0Y2ggeyAvKiBjbG9zaW5nICovIH0KICAgIH0KICAg
IGNvbnN0IG5vdyA9IERhdGUubm93KCk7CiAgICBmb3IgKGNvbnN0IFthZGRyZXNzLCBlbnRyeV0g
b2YgaW5zdGFsbGVyRG93bmxvYWRzKSBpZiAoZW50cnkudW50aWwgPD0gbm93KSBpbnN0YWxsZXJE
b3dubG9hZHMuZGVsZXRlKGFkZHJlc3MpOwogICAgcGFja3MuY2xlYW51cCgpOwogICAgaG9jLmNs
ZWFudXAoKTsKICAgIGdlbWluaS5jbGVhbnVwKCk7CiAgfSwgY29uZmlnLnBpbmdJbnRlcnZhbE1z
KTsKICBoZWFydGJlYXQudW5yZWYoKTsKCiAgcmV0dXJuIHsKICAgIGNvbmZpZywKICAgIHNlcnZl
ciwKICAgIHdzcywKICAgIHJvb21zLAogICAgbGlzdGVuKHBvcnQgPSBjb25maWcucG9ydCwgaG9z
dCA9IGNvbmZpZy5ob3N0KSB7CiAgICAgIHJldHVybiBuZXcgUHJvbWlzZSgocmVzb2x2ZSwgcmVq
ZWN0KSA9PiB7CiAgICAgICAgc2VydmVyLm9uY2UoJ2Vycm9yJywgcmVqZWN0KTsKICAgICAgICBz
ZXJ2ZXIubGlzdGVuKHBvcnQsIGhvc3QsICgpID0+IHsKICAgICAgICAgIHNlcnZlci5vZmYoJ2Vy
cm9yJywgcmVqZWN0KTsKICAgICAgICAgIHJlc29sdmUoc2VydmVyLmFkZHJlc3MoKSk7CiAgICAg
ICAgfSk7CiAgICAgIH0pOwogICAgfSwKICAgIGdyb3VwcywKICAgIGhmLAogICAgY2xvc2UoKSB7
CiAgICAgIGNsZWFySW50ZXJ2YWwoaGVhcnRiZWF0KTsKICAgICAgaGYuY2xvc2UoKTsKICAgICAg
Zm9yIChjb25zdCByb29tIG9mIHJvb21zLnZhbHVlcygpKSBjbGVhclRpbWVvdXQocm9vbS50aW1l
cik7CiAgICAgIGZvciAoY29uc3Qgcm9vbSBvZiBbLi4uZ3JvdXBzLnZhbHVlcygpXSkgZW5kR3Jv
dXAocm9vbSwgQ0xPU0Uuc2h1dGRvd24pOwogICAgICBmb3IgKGNvbnN0IHdzIG9mIHdzcy5jbGll
bnRzKSBjbG9zZVdpdGgod3MsIENMT1NFLnNodXRkb3duKTsKICAgICAgcmV0dXJuIG5ldyBQcm9t
aXNlKChyZXNvbHZlKSA9PiB7CiAgICAgICAgd3NzLmNsb3NlKCgpID0+IHNlcnZlci5jbG9zZSgo
KSA9PiByZXNvbHZlKCkpKTsKICAgICAgICBzZXRUaW1lb3V0KCgpID0+IHsgZm9yIChjb25zdCB3
cyBvZiB3c3MuY2xpZW50cykgd3MudGVybWluYXRlKCk7IH0sIDEwMDApLnVucmVmKCk7CiAgICAg
IH0pOwogICAgfSwKICB9Owp9CgpmdW5jdGlvbiBzZW5kQ29udHJvbCh3cywgbWVzc2FnZSkgewog
IGlmICh3cy5yZWFkeVN0YXRlID09PSBXZWJTb2NrZXQuT1BFTikgd3Muc2VuZChKU09OLnN0cmlu
Z2lmeShtZXNzYWdlKSk7Cn0KCmZ1bmN0aW9uIHNlbmRCaW5hcnkod3MsIGRhdGEpIHsKICBpZiAo
d3MucmVhZHlTdGF0ZSA9PT0gV2ViU29ja2V0Lk9QRU4pIHdzLnNlbmQoZGF0YSwgeyBiaW5hcnk6
IHRydWUgfSk7Cn0KCmNvbnN0IEVNUFRZID0gQnVmZmVyLmFsbG9jKDApOwoKLy8gQSBwcm90b2Nv
bCAyIG1lc3NhZ2U6IGtpbmQsIHBheWxvYWQgbGVuZ3RoICgyIGJ5dGVzLCBsaXR0bGUgZW5kaWFu
KSwgcGF5bG9hZC4KZnVuY3Rpb24gcGFja2V0KGtpbmQsIHBheWxvYWQpIHsKICBjb25zdCBtZXNz
YWdlID0gQnVmZmVyLmFsbG9jVW5zYWZlKDMgKyBwYXlsb2FkLmxlbmd0aCk7CiAgbWVzc2FnZVsw
XSA9IGtpbmQ7CiAgbWVzc2FnZS53cml0ZVVJbnQxNkxFKHBheWxvYWQubGVuZ3RoLCAxKTsKICBw
YXlsb2FkLmNvcHkobWVzc2FnZSwgMyk7CiAgcmV0dXJuIG1lc3NhZ2U7Cn0KCi8vIElucHV0cyBh
cmUgYml0IHNldHMgKGtleXMgaGVsZCwgZXZlbnRzKTogbWVyZ2VkLCBldmVyeSBiaXQgc2V0IGlu
IGFueSBvZiB0aGVtIGlzIHNldC4KZnVuY3Rpb24gbWVyZ2VJbnB1dHMoaW5wdXRzKSB7CiAgY29u
c3QgbWVyZ2VkID0gQnVmZmVyLmFsbG9jKE1hdGgubWF4KDAsIC4uLmlucHV0cy5tYXAoKGlucHV0
KSA9PiBpbnB1dC5sZW5ndGgpKSk7CiAgZm9yIChjb25zdCBpbnB1dCBvZiBpbnB1dHMpIGZvciAo
bGV0IGluZGV4ID0gMDsgaW5kZXggPCBpbnB1dC5sZW5ndGg7IGluZGV4ICs9IDEpIG1lcmdlZFtp
bmRleF0gfD0gaW5wdXRbaW5kZXhdOwogIHJldHVybiBtZXJnZWQ7Cn0KCmZ1bmN0aW9uIGNsb3Nl
V2l0aCh3cywgW2NvZGUsIHJlYXNvbl0pIHsKICBpZiAod3MucmVhZHlTdGF0ZSA9PT0gV2ViU29j
a2V0Lk9QRU4gfHwgd3MucmVhZHlTdGF0ZSA9PT0gV2ViU29ja2V0LkNPTk5FQ1RJTkcpIHsKICAg
IHdzLmNsb3NlKGNvZGUsIHJlYXNvbik7CiAgICAvLyBEbyBub3Qgd2FpdCBmb3JldmVyIGZvciBh
IGNsaWVudCB0aGF0IG5ldmVyIGFuc3dlcnMgdGhlIGNsb3NlIGhhbmRzaGFrZS4KICAgIHNldFRp
bWVvdXQoKCkgPT4geyBpZiAod3MucmVhZHlTdGF0ZSAhPT0gV2ViU29ja2V0LkNMT1NFRCkgd3Mu
dGVybWluYXRlKCk7IH0sIDMwMDApLnVucmVmKCk7CiAgfQp9Cgptb2R1bGUuZXhwb3J0cyA9IHsg
Y3JlYXRlUmVsYXksIHJlYWRDb25maWcsIENMT1NFLCBST09NX1BBVFRFUk4sIEtJTkQsIFJPT01f
TElNSVRTLCBwYWNrZXQsIG1lcmdlSW5wdXRzIH07CgppZiAocmVxdWlyZS5tYWluID09PSBtb2R1
bGUpIHsKICBjb25zdCByZWxheSA9IGNyZWF0ZVJlbGF5KHJlYWRDb25maWcoKSk7CiAgcmVsYXku
bGlzdGVuKCkudGhlbigoYWRkcmVzcykgPT4gewogICAgY29uc3Qgd2hlcmUgPSB0eXBlb2YgYWRk
cmVzcyA9PT0gJ3N0cmluZycgPyBhZGRyZXNzIDogYCR7YWRkcmVzcy5hZGRyZXNzfToke2FkZHJl
c3MucG9ydH1gOwogICAgY29uc29sZS5sb2coYE9wZW5MRjIgcmVsYXkgbGlzdGVuaW5nIG9uICR7
d2hlcmV9LCBXZWJTb2NrZXQgcGF0aCAke3JlbGF5LmNvbmZpZy5wYXRofWApOwogICAgaWYgKCFy
ZWxheS5jb25maWcuYWxsb3dlZE9yaWdpbnMubGVuZ3RoKSB7CiAgICAgIGNvbnNvbGUubG9nKCdB
TExPV0VEX09SSUdJTlMgaXMgZW1wdHk6IGFueSB3ZWJzaXRlIG1heSB1c2UgdGhpcyByZWxheS4g
U2V0IGl0IHRvIHlvdXIgZ2FtZSBwYWdlIG9yaWdpbi4nKTsKICAgIH0KICB9KS5jYXRjaCgoZXJy
b3IpID0+IHsKICAgIGNvbnNvbGUuZXJyb3IoZXJyb3IubWVzc2FnZSk7CiAgICBwcm9jZXNzLmV4
aXQoMSk7CiAgfSk7CiAgY29uc3Qgc3RvcCA9ICgpID0+IHJlbGF5LmNsb3NlKCkudGhlbigoKSA9
PiBwcm9jZXNzLmV4aXQoMCkpOwogIHByb2Nlc3Mub24oJ1NJR0lOVCcsIHN0b3ApOwogIHByb2Nl
c3Mub24oJ1NJR1RFUk0nLCBzdG9wKTsKfQo=
LF2_PAYLOAD
}
write_room_input_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLyBPbmUgcGxheWVyJ3MgcHJvdG9jb2wt
MiBpbnB1dCBhdCB0aGUgYXV0aG9yaXR5IChyZWxheSwgZGlyZWN0IGhvc3Qgb3IgaXRzIHdvcmtl
cikuCi8vIEJ5dGUgemVybyBjYXJyaWVzIG9uZS1zaG90IGV2ZW50cy4gQWxsIG90aGVyIGJ5dGVz
IGRlc2NyaWJlIHRoZSBjdXJyZW50IGhlbGQga2V5cy4KY2xhc3MgUm9vbUlucHV0UXVldWUgewog
IGNvbnN0cnVjdG9yKGxpbWl0KSB7CiAgICB0aGlzLmxpbWl0ID0gbGltaXQ7CiAgICB0aGlzLnBl
bmRpbmcgPSBbXTsKICAgIHRoaXMuaGVsZCA9IFJvb21JbnB1dFF1ZXVlLmVtcHR5OwogICAgdGhp
cy5yZWNlaXZlZCA9IGZhbHNlOwogICAgdGhpcy5zaWxlbnQgPSAwOwogIH0KCiAgcHVzaChzbmFw
c2hvdCkgewogICAgdGhpcy5yZWNlaXZlZCA9IHRydWU7CiAgICBjb25zdCBwcmV2aW91cyA9IHRo
aXMucGVuZGluZ1t0aGlzLnBlbmRpbmcubGVuZ3RoIC0gMV0gfHwgdGhpcy5oZWxkOwogICAgaWYg
KCFzbmFwc2hvdFswXSAmJiBzbmFwc2hvdC5sZW5ndGggPT09IHByZXZpb3VzLmxlbmd0aCAmJgog
ICAgICAgIHNuYXBzaG90LmV2ZXJ5KChieXRlLCBpbmRleCkgPT4gaW5kZXggPT09IDAgfHwgYnl0
ZSA9PT0gcHJldmlvdXNbaW5kZXhdKSkgcmV0dXJuOwoKICAgIC8vIEF0IHRoZSBoYXJkIGxpbWl0
IHJlc3luY2hyb25pc2UgdG8gdGhlIGxhdGVzdCBoZWxkIGtleXMuIENhcnJ5IGZvcndhcmQgdW5s
b2NrCiAgICAvLyBhbmQgb3RoZXIgZXZlbnQgZmxhZ3MgdGhhdCBoYXZlIG5vdCB5ZXQgYmVlbiBk
ZWxpdmVyZWQ7IGRvIG5vdCBpbnZlbnQgYSBjaG9yZC4KICAgIGxldCBldmVudHMgPSBzbmFwc2hv
dFswXSB8fCAwOwogICAgaWYgKHRoaXMucGVuZGluZy5sZW5ndGggPT09IHRoaXMubGltaXQpIHsK
ICAgICAgZm9yIChjb25zdCBxdWV1ZWQgb2YgdGhpcy5wZW5kaW5nKSBldmVudHMgfD0gcXVldWVk
WzBdIHx8IDA7CiAgICAgIHRoaXMucGVuZGluZy5sZW5ndGggPSAwOwogICAgfQogICAgLy8gQSBw
YWNrZXQgbWF5IGJlIGEgdmlldyBpbnRvIGEgbXVjaCBsYXJnZXIgV2ViU29ja2V0IG1lc3NhZ2Uu
CiAgICBjb25zdCBuZXh0ID0gIXNuYXBzaG90Lmxlbmd0aCAmJiBldmVudHMgPyBuZXcgVWludDhB
cnJheSgxKSA6IFVpbnQ4QXJyYXkuZnJvbShzbmFwc2hvdCk7CiAgICBpZiAoZXZlbnRzKSBuZXh0
WzBdID0gZXZlbnRzOwogICAgdGhpcy5wZW5kaW5nLnB1c2gobmV4dCk7CiAgfQoKICBnZXQgZnJl
c2goKSB7IHJldHVybiB0aGlzLnJlY2VpdmVkIHx8IHRoaXMucGVuZGluZy5sZW5ndGggIT09IDA7
IH0KCiAgbmV4dChyZXBlYXRMaW1pdCkgewogICAgaWYgKHRoaXMuZnJlc2gpIHRoaXMuc2lsZW50
ID0gMDsKICAgIGVsc2UgaWYgKCsrdGhpcy5zaWxlbnQgPiByZXBlYXRMaW1pdCkgdGhpcy5oZWxk
ID0gUm9vbUlucHV0UXVldWUuZW1wdHk7CiAgICB0aGlzLnJlY2VpdmVkID0gZmFsc2U7CiAgICBp
ZiAoIXRoaXMucGVuZGluZy5sZW5ndGgpIHJldHVybiB0aGlzLmhlbGQ7CiAgICBjb25zdCBpbnB1
dCA9IHRoaXMucGVuZGluZy5zaGlmdCgpOwogICAgdGhpcy5oZWxkID0gaW5wdXQ7CiAgICBpZiAo
aW5wdXRbMF0pIHsKICAgICAgdGhpcy5oZWxkID0gVWludDhBcnJheS5mcm9tKGlucHV0KTsKICAg
ICAgdGhpcy5oZWxkWzBdID0gMDsKICAgIH0KICAgIHJldHVybiBpbnB1dDsKICB9Cn0KUm9vbUlu
cHV0UXVldWUuZW1wdHkgPSBuZXcgVWludDhBcnJheSgwKTsKaWYgKHR5cGVvZiBtb2R1bGUgPT09
ICdvYmplY3QnICYmIG1vZHVsZS5leHBvcnRzKSBtb2R1bGUuZXhwb3J0cyA9IFJvb21JbnB1dFF1
ZXVlOwo=
LF2_PAYLOAD
}

write_packs_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLwovLyBHYW1lIHBhY2tzIGZvciB0aGUg
T3BlbkxGMiByZWxheTogd2hvbGUgTEYyIGdhbWUgZm9sZGVycyBhcyBaSVAgZmlsZXMgKG1vZHMg
dGhhdCBjb21lIHdpdGggdGhlaXIKLy8gb3duIGxmMi5leGUsIGRhdGEsIHNwcml0ZSwgYmdtIGFu
ZCBiZyBmb2xkZXJzKSwgd2hpY2ggdGhlIHdlYiBnYW1lIHBsYXlzIGluc3RlYWQgb2YgdGhlIG9y
aWdpbmFsCi8vIExGMiBpbnN0YWxsZXIgKHRoZSBnYW1lJ3MgLS1wYWNrIG9wdGlvbikuIFRoZSBy
ZWxheSBrZWVwcyB0aGVtIGluIFBBQ0tTX0RJUiBhbmQgaGFuZHMgdGhlbSB0byB0aGUKLy8gZ2Ft
ZSBwYWdlczsgd2hvZXZlciBob2xkcyBBRE1JTl9LRVkgYWRkcyBhbmQgcmVtb3ZlcyB0aGVtIG9u
IHRoZSBwYWdlIGF0IC9hZG1pbi4gQW4gdXBsb2FkIGtlZXBzCi8vIG9ubHkgdGhlIGdhbWUgZm9s
ZGVyICh0aGUgb25lIGhvbGRpbmcgZGF0YS9kYXRhLnR4dCBuZWFyZXN0IHRoZSB0b3ApIHdpdGhv
dXQgdGhlIGNvcGllcyBvZiB0aGUKLy8gZ2FtZSwgcmVjb3JkaW5ncyBhbmQgbm90ZXMgdGhhdCBt
b2RzIG9mdGVuIGNhcnJ5LCBzbyB0aGF0IHBsYXllcnMgZG93bmxvYWQgbGVzcy4KLy8KLy8gQSBG
bGFzaCBnYW1lIChIZXJvIEZpZ2h0ZXIsIHdoaWNoIHRoZSBwYWdlIHJ1bnMgaW4gUnVmZmxlKSBj
YW4gYmUgdXBsb2FkZWQgdGhlIHNhbWUgd2F5OiBpdHMgWklQIGZpbGUsCi8vIGl0cyBXaW5kb3dz
IHByb2dyYW0gKGEgRmxhc2ggcHJvamVjdG9yOiB0aGUgbW92aWUgaXMgaW5zaWRlKSBvciB0aGUg
bW92aWUgaXRzZWxmLiBUaGUgcmVsYXkga2VlcHMgdGhlCi8vIG1vdmllICguc3dmKSBvbmx5OyBz
dWNoIGEgcGFjayBpcyBsaXN0ZWQgd2l0aCAia2luZCI6ImZsYXNoIiAoYW5kICJnYW1lIjoiaGVy
b2ZpZ2h0ZXIiIGZvciB0aGF0IG9uZSkuCi8vCi8vICAgR0VUICAvbGYyLXBhY2tzLmpzb24gICAg
ICAgICAgICAgdGhlIHBhY2tzOiB7InBhY2tzIjpbeyJpZCIsInRpdGxlIiwic2l6ZSIsInNoYTI1
NiIsImtpbmQiLCJnYW1lIn1dfQovLyAgIEdFVCAgL2xmMi1wYWNrcy88aWQ+LnppcCAgICAgICAg
IGEgcGFjayAoYW4gTEYyIGdhbWUgZm9sZGVyKQovLyAgIEdFVCAgL2xmMi1wYWNrcy88aWQ+LnN3
ZiAgICAgICAgIGEgRmxhc2ggZ2FtZSdzIG1vdmllCi8vICAgR0VUICAvYWRtaW4gICAgICAgICAg
ICAgICAgICAgICAgdGhlIHBhZ2UgdG8gbWFuYWdlIHRoZW0KLy8gICBHRVQgIC9hZG1pbi9hcGkv
cGFja3MgICAgICAgICAgICB0aGUgc2FtZSBsaXN0LCB3aXRoIGRldGFpbHMgKFgtQWRtaW4tS2V5
KQovLyAgIFBVVCAgL2FkbWluL2FwaS9wYWNrcy88aWQ+P3RpdGxlPTx0aXRsZT4gICB1cGxvYWQg
YSBaSVAgZmlsZSBhcyB0aGUgYm9keSAoWC1BZG1pbi1LZXkpCi8vICAgREVMRVRFIC9hZG1pbi9h
cGkvcGFja3MvPGlkPiAgICAgcmVtb3ZlIG9uZSAoWC1BZG1pbi1LZXkpCi8vICAgR0VUICAvYWRt
aW4vYXBpL2hmLWpvdXJuYWwgICAgICAgdGhlIEhlcm8gRmlnaHRlciByb29tcycgam91cm5hbCwg
YXMgdGV4dCAoWC1BZG1pbi1LZXkpCi8vICAgR0VUICAvYWRtaW4vYXBpL2hmLWFjY291bnRzICAg
ICAgdGhlIEhlcm8gRmlnaHRlciBhY2NvdW50cyAoaGYuanMpLCB3aXRoIHdoZXRoZXIgZWFjaCBo
YXMgdGhlIHByZW1pdW0gY2hhcmFjdGVycwovLyAgIFBPU1QgL2FkbWluL2FwaS9oZi1hY2NvdW50
cy88aWQ+P3ByZW1pdW09MXwwICAgb3BlbiB0aGUgcHJlbWl1bSBjaGFyYWN0ZXJzIHRvIHRoYXQg
YWNjb3VudCwgb3IgbG9jayB0aGVtIGFnYWluCi8vICAgICAgICAgICAgICAgICAgICAgICAgICAg
ICAgICAgICAgKFgtQWRtaW4tS2V5OyBmcm9tIHRoZSBhY2NvdW50J3MgbmV4dCBsb2dpbikKJ3Vz
ZSBzdHJpY3QnOwoKY29uc3QgY3J5cHRvID0gcmVxdWlyZSgnbm9kZTpjcnlwdG8nKTsKY29uc3Qg
ZnMgPSByZXF1aXJlKCdub2RlOmZzJyk7CmNvbnN0IGZzcCA9IHJlcXVpcmUoJ25vZGU6ZnMvcHJv
bWlzZXMnKTsKY29uc3QgcGF0aCA9IHJlcXVpcmUoJ25vZGU6cGF0aCcpOwpjb25zdCB7IHBpcGVs
aW5lIH0gPSByZXF1aXJlKCdub2RlOnN0cmVhbS9wcm9taXNlcycpOwpjb25zdCB7IFRyYW5zZm9y
bSB9ID0gcmVxdWlyZSgnbm9kZTpzdHJlYW0nKTsKY29uc3QgemxpYiA9IHJlcXVpcmUoJ25vZGU6
emxpYicpOwoKY29uc3QgUEFDS19JRCA9IC9eW2EtejAtOV1bYS16MC05LV17MCwzOX0kLzsKY29u
c3QgTUlCID0gMTAyNCAqIDEwMjQ7Ci8vIEZpbGVzIGJlc2lkZSB0aGUgZ2FtZSB0aGF0IG5vIGdh
bWUgcmVhZHM6IG5vdGVzLCBhcmNoaXZlcywgdmlkZW9zLCBzaG9ydGN1dHMuCmNvbnN0IE5PVEVT
ID0gL1wuKHR4dHxuZm98ZG9jfGRvY3h8cGRmfHJ0ZnxodG18aHRtbHx1cmx8bG5rfHN3ZnxyYXJ8
emlwfDd6fGxmcnxtcDR8YXZpfHdtdnxqcGd8anBlZ3xnaWYpJC9pOwoKY2xhc3MgUGFja0Vycm9y
IGV4dGVuZHMgRXJyb3Ige30KCi8vIFRoZSBjZW50cmFsIGRpcmVjdG9yeSBvZiBhIFpJUCBmaWxl
OiBpdHMgZW50cmllcyB3aXRoIHRoZWlyIHJhdyByZWNvcmRzLgphc3luYyBmdW5jdGlvbiByZWFk
WmlwKGZpbGUpIHsKICBjb25zdCBoYW5kbGUgPSBhd2FpdCBmc3Aub3BlbihmaWxlLCAncicpOwog
IHRyeSB7CiAgICBjb25zdCB7IHNpemUgfSA9IGF3YWl0IGhhbmRsZS5zdGF0KCk7CiAgICBpZiAo
c2l6ZSA8IDIyKSB0aHJvdyBuZXcgUGFja0Vycm9yKCd0aGlzIGlzIG5vdCBhIFpJUCBmaWxlJyk7
CiAgICBpZiAoc2l6ZSA+IDB4ZmZmZmZmZmYpIHRocm93IG5ldyBQYWNrRXJyb3IoJ1pJUCBmaWxl
cyBvdmVyIDQgR2lCIGFyZSBub3Qgc3VwcG9ydGVkJyk7CiAgICBjb25zdCB0YWlsU2l6ZSA9IE1h
dGgubWluKHNpemUsIDIyICsgNjU1MzUpOwogICAgY29uc3QgdGFpbCA9IEJ1ZmZlci5hbGxvYyh0
YWlsU2l6ZSk7CiAgICBhd2FpdCBoYW5kbGUucmVhZCh0YWlsLCAwLCB0YWlsU2l6ZSwgc2l6ZSAt
IHRhaWxTaXplKTsKICAgIGxldCBlbmQgPSAtMTsKICAgIGZvciAobGV0IGF0ID0gdGFpbFNpemUg
LSAyMjsgYXQgPj0gMDsgYXQgLT0gMSkgewogICAgICBpZiAodGFpbC5yZWFkVUludDMyTEUoYXQp
ID09PSAweDA2MDU0YjUwICYmIGF0ICsgMjIgKyB0YWlsLnJlYWRVSW50MTZMRShhdCArIDIwKSA9
PT0gdGFpbFNpemUpIHsKICAgICAgICBlbmQgPSBhdDsKICAgICAgICBicmVhazsKICAgICAgfQog
ICAgfQogICAgaWYgKGVuZCA8IDApIHRocm93IG5ldyBQYWNrRXJyb3IoJ3RoaXMgaXMgbm90IGEg
WklQIGZpbGUnKTsKICAgIGNvbnN0IGNvdW50ID0gdGFpbC5yZWFkVUludDE2TEUoZW5kICsgMTAp
OwogICAgY29uc3QgZGlyZWN0b3J5U2l6ZSA9IHRhaWwucmVhZFVJbnQzMkxFKGVuZCArIDEyKTsK
ICAgIGNvbnN0IGRpcmVjdG9yeU9mZnNldCA9IHRhaWwucmVhZFVJbnQzMkxFKGVuZCArIDE2KTsK
ICAgIGlmICh0YWlsLnJlYWRVSW50MTZMRShlbmQgKyA0KSAhPT0gMCB8fCB0YWlsLnJlYWRVSW50
MTZMRShlbmQgKyA4KSAhPT0gY291bnQpIHRocm93IG5ldyBQYWNrRXJyb3IoJ3NwbGl0IFpJUCBm
aWxlcyBhcmUgbm90IHN1cHBvcnRlZCcpOwogICAgaWYgKGNvdW50ID09PSAweGZmZmYgfHwgZGly
ZWN0b3J5U2l6ZSA9PT0gMHhmZmZmZmZmZiB8fCBkaXJlY3RvcnlPZmZzZXQgPT09IDB4ZmZmZmZm
ZmYpIHsKICAgICAgdGhyb3cgbmV3IFBhY2tFcnJvcignWklQNjQgZmlsZXMgYXJlIG5vdCBzdXBw
b3J0ZWQnKTsKICAgIH0KICAgIGlmIChkaXJlY3RvcnlPZmZzZXQgKyBkaXJlY3RvcnlTaXplID4g
c2l6ZSkgdGhyb3cgbmV3IFBhY2tFcnJvcigndGhlIFpJUCBmaWxlIGlzIGRhbWFnZWQnKTsKICAg
IGNvbnN0IGRpcmVjdG9yeSA9IEJ1ZmZlci5hbGxvYyhkaXJlY3RvcnlTaXplKTsKICAgIGF3YWl0
IGhhbmRsZS5yZWFkKGRpcmVjdG9yeSwgMCwgZGlyZWN0b3J5U2l6ZSwgZGlyZWN0b3J5T2Zmc2V0
KTsKICAgIGNvbnN0IGVudHJpZXMgPSBbXTsKICAgIGZvciAobGV0IGF0ID0gMCwgaW5kZXggPSAw
OyBpbmRleCA8IGNvdW50OyBpbmRleCArPSAxKSB7CiAgICAgIGlmIChhdCArIDQ2ID4gZGlyZWN0
b3J5Lmxlbmd0aCB8fCBkaXJlY3RvcnkucmVhZFVJbnQzMkxFKGF0KSAhPT0gMHgwMjAxNGI1MCkg
dGhyb3cgbmV3IFBhY2tFcnJvcigndGhlIFpJUCBmaWxlIGlzIGRhbWFnZWQnKTsKICAgICAgY29u
c3QgbmFtZUxlbmd0aCA9IGRpcmVjdG9yeS5yZWFkVUludDE2TEUoYXQgKyAyOCk7CiAgICAgIGNv
bnN0IGxlbmd0aCA9IDQ2ICsgbmFtZUxlbmd0aCArIGRpcmVjdG9yeS5yZWFkVUludDE2TEUoYXQg
KyAzMCkgKyBkaXJlY3RvcnkucmVhZFVJbnQxNkxFKGF0ICsgMzIpOwogICAgICBpZiAoYXQgKyBs
ZW5ndGggPiBkaXJlY3RvcnkubGVuZ3RoKSB0aHJvdyBuZXcgUGFja0Vycm9yKCd0aGUgWklQIGZp
bGUgaXMgZGFtYWdlZCcpOwogICAgICBjb25zdCBmbGFncyA9IGRpcmVjdG9yeS5yZWFkVUludDE2
TEUoYXQgKyA4KTsKICAgICAgY29uc3QgbmFtZSA9IGRpcmVjdG9yeS50b1N0cmluZyhmbGFncyAm
IDB4ODAwID8gJ3V0ZjgnIDogJ2xhdGluMScsIGF0ICsgNDYsIGF0ICsgNDYgKyBuYW1lTGVuZ3Ro
KTsKICAgICAgZW50cmllcy5wdXNoKHsKICAgICAgICBuYW1lLCBmbGFncywgbWV0aG9kOiBkaXJl
Y3RvcnkucmVhZFVJbnQxNkxFKGF0ICsgMTApLAogICAgICAgIGNvbXByZXNzZWRTaXplOiBkaXJl
Y3RvcnkucmVhZFVJbnQzMkxFKGF0ICsgMjApLCBzaXplOiBkaXJlY3RvcnkucmVhZFVJbnQzMkxF
KGF0ICsgMjQpLAogICAgICAgIGxvY2FsT2Zmc2V0OiBkaXJlY3RvcnkucmVhZFVJbnQzMkxFKGF0
ICsgNDIpLCByZWNvcmQ6IEJ1ZmZlci5mcm9tKGRpcmVjdG9yeS5zdWJhcnJheShhdCwgYXQgKyBs
ZW5ndGgpKSwKICAgICAgfSk7CiAgICAgIGF0ICs9IGxlbmd0aDsKICAgIH0KICAgIHJldHVybiB7
IGVudHJpZXMsIHNpemUgfTsKICB9IGZpbmFsbHkgewogICAgYXdhaXQgaGFuZGxlLmNsb3NlKCk7
CiAgfQp9CgovLyBXaGF0IG9mIGEgWklQIGZpbGUgdGhlIGdhbWUgbmVlZHM6IHRoZSBnYW1lIGZv
bGRlciAodGhlIG9uZSBob2xkaW5nIGRhdGEvZGF0YS50eHQgbmVhcmVzdCB0aGUKLy8gdG9wKSB3
aXRob3V0IG90aGVyIGNvcGllcyBvZiB0aGUgZ2FtZSBpbnNpZGUgaXQsIHJlY29yZGluZ3MsIG5v
dGVzIGFuZCBvdGhlciBwcm9ncmFtcy4KZnVuY3Rpb24gYW5hbHl6ZVppcChlbnRyaWVzKSB7CiAg
Y29uc3QgbG93ZXIgPSAobmFtZSkgPT4gbmFtZS5yZXBsYWNlKC9cXC9nLCAnLycpLnRvTG93ZXJD
YXNlKCk7CiAgbGV0IHJvb3QgPSBudWxsOwogIGZvciAoY29uc3QgZW50cnkgb2YgZW50cmllcykg
ewogICAgY29uc3QgbmFtZSA9IGxvd2VyKGVudHJ5Lm5hbWUpOwogICAgaWYgKG5hbWUgPT09ICdk
YXRhL2RhdGEudHh0JyB8fCBuYW1lLmVuZHNXaXRoKCcvZGF0YS9kYXRhLnR4dCcpKSB7CiAgICAg
IGNvbnN0IGZvbGRlciA9IG5hbWUuc2xpY2UoMCwgbmFtZS5sZW5ndGggLSAnZGF0YS9kYXRhLnR4
dCcubGVuZ3RoKTsKICAgICAgaWYgKHJvb3QgPT09IG51bGwgfHwgZm9sZGVyLmxlbmd0aCA8IHJv
b3QubGVuZ3RoKSByb290ID0gZm9sZGVyOwogICAgfQogIH0KICBpZiAocm9vdCA9PT0gbnVsbCkg
dGhyb3cgbmV3IFBhY2tFcnJvcignbm8gZGF0YS9kYXRhLnR4dCBpbnNpZGU6IHRoaXMgaXMgbm90
IGFuIExGMiBnYW1lIGZvbGRlcicpOwogIGNvbnN0IGluc2lkZSA9IFtdOwogIGZvciAoY29uc3Qg
ZW50cnkgb2YgZW50cmllcykgewogICAgY29uc3QgbmFtZSA9IGxvd2VyKGVudHJ5Lm5hbWUpOwog
ICAgaWYgKCFuYW1lLnN0YXJ0c1dpdGgocm9vdCkgfHwgbmFtZS5lbmRzV2l0aCgnLycpIHx8IG5h
bWUubGVuZ3RoID09PSByb290Lmxlbmd0aCkgY29udGludWU7CiAgICBpbnNpZGUucHVzaCh7IGVu
dHJ5LCBwYXRoOiBuYW1lLnNsaWNlKHJvb3QubGVuZ3RoKSB9KTsKICB9CiAgLy8gQW5vdGhlciBj
b3B5IG9mIGEgZ2FtZSBpbnNpZGUgdGhpcyBvbmUgKGEgc3ViZm9sZGVyIHdpdGggaXRzIG93biBk
YXRhL2RhdGEudHh0KS4KICBjb25zdCBjb3BpZXMgPSBpbnNpZGUuZmlsdGVyKCh7IHBhdGg6IG5h
bWUgfSkgPT4gbmFtZSAhPT0gJ2RhdGEvZGF0YS50eHQnICYmIG5hbWUuZW5kc1dpdGgoJy9kYXRh
L2RhdGEudHh0JykpCiAgICAubWFwKCh7IHBhdGg6IG5hbWUgfSkgPT4gbmFtZS5zbGljZSgwLCBu
YW1lLmxlbmd0aCAtICdkYXRhL2RhdGEudHh0Jy5sZW5ndGgpKTsKICBjb25zdCBleGVjdXRhYmxl
cyA9IGluc2lkZS5maWx0ZXIoKHsgcGF0aDogbmFtZSB9KSA9PiAhbmFtZS5pbmNsdWRlcygnLycp
ICYmIG5hbWUuZW5kc1dpdGgoJy5leGUnKSk7CiAgaWYgKCFleGVjdXRhYmxlcy5sZW5ndGgpIHRo
cm93IG5ldyBQYWNrRXJyb3IoJ25vIGdhbWUgcHJvZ3JhbSAoLmV4ZSkgYmVzaWRlIGl0cyBkYXRh
IGZvbGRlcicpOwogIGNvbnN0IG1haW4gPSBleGVjdXRhYmxlcy5maW5kKCh7IHBhdGg6IG5hbWUg
fSkgPT4gbmFtZSA9PT0gJ2xmMi5leGUnKQogICAgfHwgZXhlY3V0YWJsZXMucmVkdWNlKChsYXJn
ZXN0LCBpdGVtKSA9PiAoaXRlbS5lbnRyeS5zaXplID4gbGFyZ2VzdC5lbnRyeS5zaXplID8gaXRl
bSA6IGxhcmdlc3QpKTsKICBjb25zdCBrZWVwID0gW107CiAgZm9yIChjb25zdCBpdGVtIG9mIGlu
c2lkZSkgewogICAgY29uc3QgbmFtZSA9IGl0ZW0ucGF0aDsKICAgIGNvbnN0IHRvcExldmVsID0g
IW5hbWUuaW5jbHVkZXMoJy8nKTsKICAgIGlmIChjb3BpZXMuc29tZSgoY29weSkgPT4gbmFtZS5z
dGFydHNXaXRoKGNvcHkpKSkgY29udGludWU7CiAgICBpZiAobmFtZS5zdGFydHNXaXRoKCdyZWNv
cmRpbmcvJykpIGNvbnRpbnVlOwogICAgaWYgKHRvcExldmVsICYmIG5hbWUuZW5kc1dpdGgoJy5l
eGUnKSAmJiBpdGVtICE9PSBtYWluKSBjb250aW51ZTsKICAgIGlmICh0b3BMZXZlbCAmJiBOT1RF
Uy50ZXN0KG5hbWUpKSBjb250aW51ZTsKICAgIGlmIChpdGVtLmVudHJ5LmZsYWdzICYgMSkgdGhy
b3cgbmV3IFBhY2tFcnJvcihgJHtpdGVtLmVudHJ5Lm5hbWV9IGlzIGVuY3J5cHRlZGApOwogICAg
aWYgKGl0ZW0uZW50cnkubWV0aG9kICE9PSAwICYmIGl0ZW0uZW50cnkubWV0aG9kICE9PSA4KSB7
CiAgICAgIHRocm93IG5ldyBQYWNrRXJyb3IoYCR7aXRlbS5lbnRyeS5uYW1lfSB1c2VzIGEgY29t
cHJlc3Npb24gdGhlIGdhbWUgY2Fubm90IHJlYWQgKHppcCBpdCBhZ2FpbiB3aXRoIERlZmxhdGUp
YCk7CiAgICB9CiAgICAvLyBUaGUgZ2FtZSByZWFkcyBmaWxlcyB1cCB0byAyNTYgTWlCIGZyb20g
YSBwYWNrIChzcmMvcmVzb3VyY2VzL3BhY2suY3BwKS4KICAgIGlmIChpdGVtLmVudHJ5LnNpemUg
PiAyNTYgKiBNSUIpIHRocm93IG5ldyBQYWNrRXJyb3IoYCR7aXRlbS5lbnRyeS5uYW1lfSBpcyBs
YXJnZXIgdGhhbiAyNTYgTUJgKTsKICAgIGtlZXAucHVzaChpdGVtLmVudHJ5KTsKICB9CiAgcmV0
dXJuIHsgcm9vdCwgZXhlY3V0YWJsZTogbWFpbi5wYXRoLCBrZWVwLCBkcm9wcGVkOiBlbnRyaWVz
Lmxlbmd0aCAtIGtlZXAubGVuZ3RoIH07Cn0KCi8vIC0tLS0gRmxhc2ggZ2FtZXMgLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLQovLyBBIEZsYXNoIHByb2plY3RvciAoRmxhc2ggUGxheWVyIGZvciBX
aW5kb3dzIHdpdGggYSBtb3ZpZSBpbnNpZGUpIGVuZHMgd2l0aCAweEZBMTIzNDU2IGFuZCB0aGUg
bW92aWUncwovLyBsZW5ndGggKGJvdGggNCBieXRlcywgbGl0dGxlIGVuZGlhbiksIHRoZSBtb3Zp
ZSBqdXN0IGJlZm9yZS4KY29uc3QgUFJPSkVDVE9SX01BR0lDID0gMHhmYTEyMzQ1NjsKLy8gSGVy
byBGaWdodGVyJ3MgbW92aWVzOiB0aGUgb25lIGluICJIRnYwLjcrLmV4ZSIgKEhlcm8gRmlnaHRl
ciB2MC43KywgMjAyMS0xMC0xMSkuCmNvbnN0IEhFUk9fRklHSFRFUiA9IG5ldyBTZXQoWyc0MmFl
YzVlNjgzYmRjYWJkNWNhZjYxODFiZTVmZTc0NjE4YWZlNTM2ZWM2MjAzMDczNGQ5NTM2ZmFiMTg1
MmE4J10pOwpjb25zdCBIRVJPX0ZJR0hURVJfTUFSSyA9IEJ1ZmZlci5mcm9tKCdodHRwOi8vd3d3
Lmhlcm9maWdodGVyLmNvbS92ZXIudHh0JywgJ2xhdGluMScpOwoKZnVuY3Rpb24gaXNTd2YoYnl0
ZXMpIHsKICByZXR1cm4gYnl0ZXMubGVuZ3RoID4gOCAmJiBbJ0ZXUycsICdDV1MnLCAnWldTJ10u
aW5jbHVkZXMoYnl0ZXMudG9TdHJpbmcoJ2xhdGluMScsIDAsIDMpKTsKfQoKLy8gVGhlIG1vdmll
IG9mIGEgcHJvamVjdG9yIG9yIG9mIGEgbW92aWUgZmlsZTsgbnVsbCBmb3IgYW55dGhpbmcgZWxz
ZS4KZnVuY3Rpb24gbW92aWVPZihieXRlcykgewogIGlmIChpc1N3ZihieXRlcykpIHJldHVybiBi
eXRlczsKICBpZiAoYnl0ZXMubGVuZ3RoIDwgMTYgfHwgYnl0ZXMudG9TdHJpbmcoJ2xhdGluMScs
IDAsIDIpICE9PSAnTVonKSByZXR1cm4gbnVsbDsKICBpZiAoYnl0ZXMucmVhZFVJbnQzMkxFKGJ5
dGVzLmxlbmd0aCAtIDgpICE9PSBQUk9KRUNUT1JfTUFHSUMpIHJldHVybiBudWxsOwogIGNvbnN0
IGxlbmd0aCA9IGJ5dGVzLnJlYWRVSW50MzJMRShieXRlcy5sZW5ndGggLSA0KTsKICBpZiAobGVu
Z3RoIDwgOSB8fCBsZW5ndGggPiBieXRlcy5sZW5ndGggLSA4KSByZXR1cm4gbnVsbDsKICBjb25z
dCBtb3ZpZSA9IGJ5dGVzLnN1YmFycmF5KGJ5dGVzLmxlbmd0aCAtIDggLSBsZW5ndGgsIGJ5dGVz
Lmxlbmd0aCAtIDgpOwogIHJldHVybiBpc1N3Zihtb3ZpZSkgPyBtb3ZpZSA6IG51bGw7Cn0KCi8v
IFdoaWNoIGdhbWUgYSBtb3ZpZSBpczogImhlcm9maWdodGVyIiwgb3IgIiIgZm9yIG9uZSB0aGlz
IHJlbGF5IGRvZXMgbm90IGtub3cuCmZ1bmN0aW9uIGZsYXNoR2FtZShtb3ZpZSkgewogIGNvbnN0
IHNoYTI1NiA9IGNyeXB0by5jcmVhdGVIYXNoKCdzaGEyNTYnKS51cGRhdGUobW92aWUpLmRpZ2Vz
dCgnaGV4Jyk7CiAgaWYgKEhFUk9fRklHSFRFUi5oYXMoc2hhMjU2KSkgcmV0dXJuICdoZXJvZmln
aHRlcic7CiAgLy8gQW4gdW5jb21wcmVzc2VkIG1vdmllIGNhbiBiZSBzZWFyY2hlZCBhcyBpdCBp
cyAoSGVybyBGaWdodGVyJ3MgcHJvamVjdG9yIG1vdmllcyBhcmUpLgogIGlmIChtb3ZpZS50b1N0
cmluZygnbGF0aW4xJywgMCwgMykgPT09ICdGV1MnICYmIG1vdmllLmluY2x1ZGVzKEhFUk9fRklH
SFRFUl9NQVJLKSkgcmV0dXJuICdoZXJvZmlnaHRlcic7CiAgcmV0dXJuICcnOwp9CgovLyBBbiBl
bnRyeSdzIGJ5dGVzIChzdG9yZWQgb3IgRGVmbGF0ZSkuCmFzeW5jIGZ1bmN0aW9uIHJlYWRFbnRy
eShmaWxlLCBlbnRyeSkgewogIGNvbnN0IGhhbmRsZSA9IGF3YWl0IGZzcC5vcGVuKGZpbGUsICdy
Jyk7CiAgdHJ5IHsKICAgIGNvbnN0IGhlYWRlciA9IEJ1ZmZlci5hbGxvYygzMCk7CiAgICBhd2Fp
dCBoYW5kbGUucmVhZChoZWFkZXIsIDAsIDMwLCBlbnRyeS5sb2NhbE9mZnNldCk7CiAgICBpZiAo
aGVhZGVyLnJlYWRVSW50MzJMRSgwKSAhPT0gMHgwNDAzNGI1MCkgdGhyb3cgbmV3IFBhY2tFcnJv
cigndGhlIFpJUCBmaWxlIGlzIGRhbWFnZWQnKTsKICAgIGNvbnN0IHN0YXJ0ID0gZW50cnkubG9j
YWxPZmZzZXQgKyAzMCArIGhlYWRlci5yZWFkVUludDE2TEUoMjYpICsgaGVhZGVyLnJlYWRVSW50
MTZMRSgyOCk7CiAgICBjb25zdCBwYWNrZWQgPSBCdWZmZXIuYWxsb2MoZW50cnkuY29tcHJlc3Nl
ZFNpemUpOwogICAgYXdhaXQgaGFuZGxlLnJlYWQocGFja2VkLCAwLCBwYWNrZWQubGVuZ3RoLCBz
dGFydCk7CiAgICBpZiAoZW50cnkubWV0aG9kID09PSAwKSByZXR1cm4gcGFja2VkOwogICAgaWYg
KGVudHJ5Lm1ldGhvZCA9PT0gOCkgcmV0dXJuIHpsaWIuaW5mbGF0ZVJhd1N5bmMocGFja2VkLCB7
IG1heE91dHB1dExlbmd0aDogNTEyICogTUlCIH0pOwogICAgdGhyb3cgbmV3IFBhY2tFcnJvcihg
JHtlbnRyeS5uYW1lfSB1c2VzIGEgY29tcHJlc3Npb24gdGhlIHJlbGF5IGNhbm5vdCByZWFkICh6
aXAgaXQgYWdhaW4gd2l0aCBEZWZsYXRlKWApOwogIH0gZmluYWxseSB7CiAgICBhd2FpdCBoYW5k
bGUuY2xvc2UoKTsKICB9Cn0KCi8vIFRoZSBGbGFzaCBtb3ZpZSBhbiB1cGxvYWQgaG9sZHMgKGEg
bW92aWUgb3IgcHJvamVjdG9yIGZpbGUsIG9yIGEgWklQIGZpbGUgd2l0aCBvbmUpLCBvciBudWxs
Lgphc3luYyBmdW5jdGlvbiBmaW5kTW92aWUoZmlsZSwgemlwKSB7CiAgaWYgKCF6aXApIHsKICAg
IGNvbnN0IHsgc2l6ZSB9ID0gYXdhaXQgZnNwLnN0YXQoZmlsZSk7CiAgICBpZiAoc2l6ZSA+IDUx
MiAqIE1JQikgcmV0dXJuIG51bGw7CiAgICByZXR1cm4gbW92aWVPZihhd2FpdCBmc3AucmVhZEZp
bGUoZmlsZSkpOwogIH0KICBjb25zdCBjYW5kaWRhdGVzID0gemlwLmVudHJpZXMKICAgIC5maWx0
ZXIoKGVudHJ5KSA9PiAvXC4oc3dmfGV4ZSkkL2kudGVzdChlbnRyeS5uYW1lKSAmJiAhKGVudHJ5
LmZsYWdzICYgMSkgJiYgZW50cnkuc2l6ZSA8PSA1MTIgKiBNSUIpCiAgICAuc29ydCgoYSwgYikg
PT4gYi5zaXplIC0gYS5zaXplKTsKICBmb3IgKGNvbnN0IGVudHJ5IG9mIGNhbmRpZGF0ZXMpIHsK
ICAgIGNvbnN0IG1vdmllID0gbW92aWVPZihhd2FpdCByZWFkRW50cnkoZmlsZSwgZW50cnkpKTsK
ICAgIGlmIChtb3ZpZSkgcmV0dXJuIG1vdmllOwogIH0KICByZXR1cm4gbnVsbDsKfQoKLy8gV3Jp
dGVzIHRoZSBrZXB0IGVudHJpZXMgb2YgYHNvdXJjZWAgYXMgYSBuZXcgWklQIGZpbGUsIGNvcHlp
bmcgdGhlaXIgY29tcHJlc3NlZCBieXRlcyBhcyB0aGV5IGFyZS4KYXN5bmMgZnVuY3Rpb24gd3Jp
dGVaaXAoc291cmNlLCB0YXJnZXQsIGtlZXApIHsKICBjb25zdCBpbnB1dCA9IGF3YWl0IGZzcC5v
cGVuKHNvdXJjZSwgJ3InKTsKICBjb25zdCBvdXRwdXQgPSBhd2FpdCBmc3Aub3Blbih0YXJnZXQs
ICd3Jyk7CiAgY29uc3QgaGFzaCA9IGNyeXB0by5jcmVhdGVIYXNoKCdzaGEyNTYnKTsKICBsZXQg
b2Zmc2V0ID0gMDsKICBjb25zdCB3cml0ZSA9IGFzeW5jIChidWZmZXIpID0+IHsKICAgIGxldCBk
b25lID0gMDsKICAgIHdoaWxlIChkb25lIDwgYnVmZmVyLmxlbmd0aCkgewogICAgICBjb25zdCB7
IGJ5dGVzV3JpdHRlbiB9ID0gYXdhaXQgb3V0cHV0LndyaXRlKGJ1ZmZlciwgZG9uZSwgYnVmZmVy
Lmxlbmd0aCAtIGRvbmUsIG9mZnNldCArIGRvbmUpOwogICAgICBkb25lICs9IGJ5dGVzV3JpdHRl
bjsKICAgIH0KICAgIGhhc2gudXBkYXRlKGJ1ZmZlcik7CiAgICBvZmZzZXQgKz0gYnVmZmVyLmxl
bmd0aDsKICB9OwogIHRyeSB7CiAgICBjb25zdCByZWNvcmRzID0gW107CiAgICBmb3IgKGNvbnN0
IGVudHJ5IG9mIGtlZXApIHsKICAgICAgY29uc3QgaGVhZGVyID0gQnVmZmVyLmFsbG9jKDMwKTsK
ICAgICAgYXdhaXQgaW5wdXQucmVhZChoZWFkZXIsIDAsIDMwLCBlbnRyeS5sb2NhbE9mZnNldCk7
CiAgICAgIGlmIChoZWFkZXIucmVhZFVJbnQzMkxFKDApICE9PSAweDA0MDM0YjUwKSB0aHJvdyBu
ZXcgUGFja0Vycm9yKCd0aGUgWklQIGZpbGUgaXMgZGFtYWdlZCcpOwogICAgICBsZXQgbGVuZ3Ro
ID0gMzAgKyBoZWFkZXIucmVhZFVJbnQxNkxFKDI2KSArIGhlYWRlci5yZWFkVUludDE2TEUoMjgp
ICsgZW50cnkuY29tcHJlc3NlZFNpemU7CiAgICAgIGlmIChlbnRyeS5mbGFncyAmIDgpIHsgLy8g
YSBkYXRhIGRlc2NyaXB0b3IgZm9sbG93cyB0aGUgZGF0YQogICAgICAgIGNvbnN0IHByb2JlID0g
QnVmZmVyLmFsbG9jKDQpOwogICAgICAgIGF3YWl0IGlucHV0LnJlYWQocHJvYmUsIDAsIDQsIGVu
dHJ5LmxvY2FsT2Zmc2V0ICsgbGVuZ3RoKTsKICAgICAgICBsZW5ndGggKz0gcHJvYmUucmVhZFVJ
bnQzMkxFKDApID09PSAweDA4MDc0YjUwID8gMTYgOiAxMjsKICAgICAgfQogICAgICBjb25zdCBy
ZWNvcmQgPSBCdWZmZXIuZnJvbShlbnRyeS5yZWNvcmQpOwogICAgICByZWNvcmQud3JpdGVVSW50
MzJMRShvZmZzZXQsIDQyKTsKICAgICAgcmVjb3Jkcy5wdXNoKHJlY29yZCk7CiAgICAgIGZvciAo
bGV0IGNvcGllZCA9IDA7IGNvcGllZCA8IGxlbmd0aDspIHsKICAgICAgICBjb25zdCBjaHVuayA9
IEJ1ZmZlci5hbGxvYyhNYXRoLm1pbig0ICogTUlCLCBsZW5ndGggLSBjb3BpZWQpKTsKICAgICAg
ICBjb25zdCB7IGJ5dGVzUmVhZCB9ID0gYXdhaXQgaW5wdXQucmVhZChjaHVuaywgMCwgY2h1bmsu
bGVuZ3RoLCBlbnRyeS5sb2NhbE9mZnNldCArIGNvcGllZCk7CiAgICAgICAgaWYgKCFieXRlc1Jl
YWQpIHRocm93IG5ldyBQYWNrRXJyb3IoJ3RoZSBaSVAgZmlsZSBpcyBkYW1hZ2VkJyk7CiAgICAg
ICAgYXdhaXQgd3JpdGUoY2h1bmsuc3ViYXJyYXkoMCwgYnl0ZXNSZWFkKSk7CiAgICAgICAgY29w
aWVkICs9IGJ5dGVzUmVhZDsKICAgICAgfQogICAgfQogICAgY29uc3QgZGlyZWN0b3J5T2Zmc2V0
ID0gb2Zmc2V0OwogICAgZm9yIChjb25zdCByZWNvcmQgb2YgcmVjb3JkcykgYXdhaXQgd3JpdGUo
cmVjb3JkKTsKICAgIGNvbnN0IGVuZCA9IEJ1ZmZlci5hbGxvYygyMik7CiAgICBlbmQud3JpdGVV
SW50MzJMRSgweDA2MDU0YjUwLCAwKTsKICAgIGVuZC53cml0ZVVJbnQxNkxFKHJlY29yZHMubGVu
Z3RoLCA4KTsKICAgIGVuZC53cml0ZVVJbnQxNkxFKHJlY29yZHMubGVuZ3RoLCAxMCk7CiAgICBl
bmQud3JpdGVVSW50MzJMRShvZmZzZXQgLSBkaXJlY3RvcnlPZmZzZXQsIDEyKTsKICAgIGVuZC53
cml0ZVVJbnQzMkxFKGRpcmVjdG9yeU9mZnNldCwgMTYpOwogICAgYXdhaXQgd3JpdGUoZW5kKTsK
ICAgIHJldHVybiB7IHNpemU6IG9mZnNldCwgc2hhMjU2OiBoYXNoLmRpZ2VzdCgnaGV4JyksIGZp
bGVzOiByZWNvcmRzLmxlbmd0aCB9OwogIH0gZmluYWxseSB7CiAgICBhd2FpdCBpbnB1dC5jbG9z
ZSgpOwogICAgYXdhaXQgb3V0cHV0LmNsb3NlKCk7CiAgfQp9CgpmdW5jdGlvbiBzYW1lS2V5KGdp
dmVuLCBleHBlY3RlZCkgewogIGNvbnN0IGEgPSBjcnlwdG8uY3JlYXRlSGFzaCgnc2hhMjU2Jyku
dXBkYXRlKFN0cmluZyhnaXZlbiB8fCAnJykpLmRpZ2VzdCgpOwogIGNvbnN0IGIgPSBjcnlwdG8u
Y3JlYXRlSGFzaCgnc2hhMjU2JykudXBkYXRlKFN0cmluZyhleHBlY3RlZCkpLmRpZ2VzdCgpOwog
IHJldHVybiBjcnlwdG8udGltaW5nU2FmZUVxdWFsKGEsIGIpOwp9CgpmdW5jdGlvbiBjcmVhdGVQ
YWNrcyhjb25maWcsIHsgbG9nLCBjbGllbnRBZGRyZXNzLCBhbGxvd09yaWdpbiwgaGZKb3VybmFs
ID0gbnVsbCwgaGZBY2NvdW50cyA9IG51bGwgfSkgewogIGNvbnN0IGRpcmVjdG9yeSA9IGNvbmZp
Zy5wYWNrc0RpcjsKICBjb25zdCBkb3dubG9hZHMgPSBuZXcgTWFwKCk7IC8vIGNsaWVudCBhZGRy
ZXNzIC0+IHsgY291bnQsIHVudGlsIH0KICBjb25zdCBmYWlsdXJlcyA9IG5ldyBNYXAoKTsgLy8g
Y2xpZW50IGFkZHJlc3MgLT4geyBjb3VudCwgdW50aWwgfQogIGxldCB1cGxvYWRpbmcgPSBmYWxz
ZTsKCiAgY29uc3QganNvbiA9IChyZXMsIHN0YXR1cywgYm9keSwgaGVhZGVycyA9IHt9KSA9PiB7
CiAgICByZXMud3JpdGVIZWFkKHN0YXR1cywgeyAnY29udGVudC10eXBlJzogJ2FwcGxpY2F0aW9u
L2pzb247IGNoYXJzZXQ9dXRmLTgnLCAnY2FjaGUtY29udHJvbCc6ICduby1zdG9yZScsIC4uLmhl
YWRlcnMgfSk7CiAgICByZXMuZW5kKEpTT04uc3RyaW5naWZ5KGJvZHkpKTsKICB9OwogIGNvbnN0
IGNvdW50ZWQgPSAobWFwLCBhZGRyZXNzLCBsaW1pdCkgPT4gewogICAgY29uc3Qgbm93ID0gRGF0
ZS5ub3coKTsKICAgIGxldCBlbnRyeSA9IG1hcC5nZXQoYWRkcmVzcyk7CiAgICBpZiAoIWVudHJ5
IHx8IGVudHJ5LnVudGlsIDw9IG5vdykgewogICAgICBlbnRyeSA9IHsgY291bnQ6IDAsIHVudGls
OiBub3cgKyAzNjAwMDAwIH07CiAgICAgIG1hcC5zZXQoYWRkcmVzcywgZW50cnkpOwogICAgfQog
ICAgcmV0dXJuIHsgb3ZlcjogbGltaXQgPiAwICYmIGVudHJ5LmNvdW50ID49IGxpbWl0LCBhZGQ6
ICgpID0+IHsgZW50cnkuY291bnQgKz0gMTsgfSwgcmV0cnk6IE1hdGguY2VpbCgoZW50cnkudW50
aWwgLSBub3cpIC8gMTAwMCkgfTsKICB9OwoKICBhc3luYyBmdW5jdGlvbiBsaXN0KCkgewogICAg
aWYgKCFkaXJlY3RvcnkpIHJldHVybiBbXTsKICAgIGxldCBuYW1lczsKICAgIHRyeSB7IG5hbWVz
ID0gYXdhaXQgZnNwLnJlYWRkaXIoZGlyZWN0b3J5KTsgfSBjYXRjaCB7IHJldHVybiBbXTsgfQog
ICAgY29uc3QgcGFja3MgPSBbXTsKICAgIGZvciAoY29uc3QgbmFtZSBvZiBuYW1lcykgewogICAg
ICBpZiAoIW5hbWUuZW5kc1dpdGgoJy5qc29uJykpIGNvbnRpbnVlOwogICAgICBjb25zdCBpZCA9
IG5hbWUuc2xpY2UoMCwgLTUpOwogICAgICBpZiAoIVBBQ0tfSUQudGVzdChpZCkpIGNvbnRpbnVl
OwogICAgICB0cnkgewogICAgICAgIGNvbnN0IGluZm8gPSBKU09OLnBhcnNlKGF3YWl0IGZzcC5y
ZWFkRmlsZShwYXRoLmpvaW4oZGlyZWN0b3J5LCBuYW1lKSwgJ3V0ZjgnKSk7CiAgICAgICAgY29u
c3Qga2luZCA9IGluZm8ua2luZCA9PT0gJ2ZsYXNoJyA/ICdmbGFzaCcgOiAnbGYyJzsKICAgICAg
ICBjb25zdCBzdGF0ID0gYXdhaXQgZnNwLnN0YXQocGF0aC5qb2luKGRpcmVjdG9yeSwgYCR7aWR9
LiR7a2luZCA9PT0gJ2ZsYXNoJyA/ICdzd2YnIDogJ3ppcCd9YCkpOwogICAgICAgIHBhY2tzLnB1
c2goeyBpZCwgdGl0bGU6IFN0cmluZyhpbmZvLnRpdGxlIHx8IGlkKSwgc2l6ZTogc3RhdC5zaXpl
LCBzaGEyNTY6IFN0cmluZyhpbmZvLnNoYTI1NiB8fCAnJyksCiAgICAgICAgICBraW5kLCBnYW1l
OiBTdHJpbmcoaW5mby5nYW1lIHx8ICcnKSwgZmlsZXM6IGluZm8uZmlsZXMsIHVwbG9hZGVkOiBp
bmZvLnVwbG9hZGVkLCBvcmlnaW5hbDogaW5mby5vcmlnaW5hbCB9KTsKICAgICAgfSBjYXRjaCB7
IC8qIGEgaGFsZi13cml0dGVuIG9yIHJlbW92ZWQgcGFjayAqLyB9CiAgICB9CiAgICByZXR1cm4g
cGFja3Muc29ydCgoYSwgYikgPT4gYS50aXRsZS5sb2NhbGVDb21wYXJlKGIudGl0bGUpKTsKICB9
CgogIGZ1bmN0aW9uIGF1dGhvcml6ZWQocmVxLCByZXMpIHsKICAgIGlmICghY29uZmlnLmFkbWlu
S2V5KSB7CiAgICAgIGpzb24ocmVzLCA0MDMsIHsgZXJyb3I6ICdDaMawYSDEkeG6t3QgQURNSU5f
S0VZIGNobyByZWxheSAoY2jhuqF5IGzhuqFpIGluc3RhbGwtdnBzLnNoKS4nIH0pOwogICAgICBy
ZXR1cm4gZmFsc2U7CiAgICB9CiAgICBjb25zdCBhZGRyZXNzID0gY2xpZW50QWRkcmVzcyhyZXEp
OwogICAgY29uc3QgdHJpZXMgPSBjb3VudGVkKGZhaWx1cmVzLCBhZGRyZXNzLCAyMCk7CiAgICBp
ZiAodHJpZXMub3ZlcikgewogICAgICBqc29uKHJlcywgNDI5LCB7IGVycm9yOiAnU2FpIG3DoyBx
dcOhIG5oaeG7gXUgbOG6p24sIHRo4butIGzhuqFpIHNhdSBt4buZdCBnaeG7nS4nIH0sIHsgJ3Jl
dHJ5LWFmdGVyJzogU3RyaW5nKHRyaWVzLnJldHJ5KSB9KTsKICAgICAgcmV0dXJuIGZhbHNlOwog
ICAgfQogICAgaWYgKCFzYW1lS2V5KHJlcS5oZWFkZXJzWyd4LWFkbWluLWtleSddLCBjb25maWcu
YWRtaW5LZXkpKSB7CiAgICAgIHRyaWVzLmFkZCgpOwogICAgICBqc29uKHJlcywgNDAxLCB7IGVy
cm9yOiAnU2FpIG3DoyBxdeG6o24gdHLhu4sgKEFETUlOX0tFWSkuJyB9KTsKICAgICAgcmV0dXJu
IGZhbHNlOwogICAgfQogICAgcmV0dXJuIHRydWU7CiAgfQoKICBhc3luYyBmdW5jdGlvbiB1cGxv
YWQocmVxLCByZXMsIGlkLCB0aXRsZSkgewogICAgaWYgKCFkaXJlY3RvcnkpIHJldHVybiBqc29u
KHJlcywgNTAzLCB7IGVycm9yOiAnUmVsYXkgbsOgeSBraMO0bmcgZ2nhu68gYuG6o24gbW9kIChj
aMawYSDEkeG6t3QgUEFDS1NfRElSKS4nIH0pOwogICAgaWYgKHVwbG9hZGluZykgcmV0dXJuIGpz
b24ocmVzLCA0MDksIHsgZXJyb3I6ICfEkGFuZyBjw7MgbeG7mXQgbOG6p24gdOG6o2kgbMOqbiBr
aMOhYywgY2jhu50geG9uZyBy4buTaSB0aOG7rSBs4bqhaS4nIH0pOwogICAgY29uc3QgZGVjbGFy
ZWQgPSBOdW1iZXIocmVxLmhlYWRlcnNbJ2NvbnRlbnQtbGVuZ3RoJ10gfHwgMCk7CiAgICBpZiAo
ZGVjbGFyZWQgPiBjb25maWcubWF4UGFja0J5dGVzKSB7CiAgICAgIHJldHVybiBqc29uKHJlcywg
NDEzLCB7IGVycm9yOiBgRmlsZSBxdcOhIGzhu5tuICh04buRaSDEkWEgJHtNYXRoLnJvdW5kKGNv
bmZpZy5tYXhQYWNrQnl0ZXMgLyBNSUIpfSBNQikuYCB9KTsKICAgIH0KICAgIGF3YWl0IGZzcC5t
a2RpcihkaXJlY3RvcnksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOwogICAgdHJ5IHsKICAgICAgY29u
c3Qgc3BhY2UgPSBhd2FpdCBmc3Auc3RhdGZzKGRpcmVjdG9yeSk7CiAgICAgIGNvbnN0IGZyZWUg
PSBzcGFjZS5iYXZhaWwgKiBzcGFjZS5ic2l6ZTsKICAgICAgaWYgKGZyZWUgPCAyICogZGVjbGFy
ZWQgKyAyNTYgKiBNSUIpIHsKICAgICAgICByZXR1cm4ganNvbihyZXMsIDUwNywgeyBlcnJvcjog
YFZQUyBraMO0bmcgxJHhu6cgY2jhu5cgdHLhu5FuZyAoY8OybiAke01hdGgucm91bmQoZnJlZSAv
IE1JQil9IE1CKS5gIH0pOwogICAgICB9CiAgICB9IGNhdGNoIHsgLyogc3RhdGZzIHVuYXZhaWxh
YmxlOiB0cnkgYW55d2F5ICovIH0KICAgIHVwbG9hZGluZyA9IHRydWU7CiAgICBjb25zdCBub25j
ZSA9IGNyeXB0by5yYW5kb21CeXRlcyg2KS50b1N0cmluZygnaGV4Jyk7CiAgICBjb25zdCByZWNl
aXZlZCA9IHBhdGguam9pbihkaXJlY3RvcnksIGAudXBsb2FkLSR7bm9uY2V9LnppcGApOwogICAg
Y29uc3Qgc2xpbSA9IHBhdGguam9pbihkaXJlY3RvcnksIGAucGFjay0ke25vbmNlfS56aXBgKTsK
ICAgIHRyeSB7CiAgICAgIGxldCBieXRlcyA9IDA7CiAgICAgIGNvbnN0IGNvdW50ZXIgPSBuZXcg
VHJhbnNmb3JtKHsKICAgICAgICB0cmFuc2Zvcm0oY2h1bmssIGVuY29kaW5nLCBkb25lKSB7CiAg
ICAgICAgICBieXRlcyArPSBjaHVuay5sZW5ndGg7CiAgICAgICAgICBpZiAoYnl0ZXMgPiBjb25m
aWcubWF4UGFja0J5dGVzKSBkb25lKG5ldyBQYWNrRXJyb3IoYEZpbGUgcXXDoSBs4bubbiAodOG7
kWkgxJFhICR7TWF0aC5yb3VuZChjb25maWcubWF4UGFja0J5dGVzIC8gTUlCKX0gTUIpLmApKTsK
ICAgICAgICAgIGVsc2UgZG9uZShudWxsLCBjaHVuayk7CiAgICAgICAgfSwKICAgICAgfSk7CiAg
ICAgIGF3YWl0IHBpcGVsaW5lKHJlcSwgY291bnRlciwgZnMuY3JlYXRlV3JpdGVTdHJlYW0ocmVj
ZWl2ZWQpKTsKICAgICAgaWYgKGRlY2xhcmVkICYmIGJ5dGVzICE9PSBkZWNsYXJlZCkgdGhyb3cg
bmV3IFBhY2tFcnJvcignVOG6o2kgbMOqbiBi4buLIG5n4bqvdCBnaeG7r2EgY2jhu6tuZy4nKTsK
ICAgICAgbGV0IHppcCA9IG51bGw7CiAgICAgIHRyeSB7IHppcCA9IGF3YWl0IHJlYWRaaXAocmVj
ZWl2ZWQpOyB9IGNhdGNoIChlcnJvcikgeyBpZiAoIShlcnJvciBpbnN0YW5jZW9mIFBhY2tFcnJv
cikpIHRocm93IGVycm9yOyB9CiAgICAgIGNvbnN0IGxmMiA9IHppcCAmJiB6aXAuZW50cmllcy5z
b21lKCh7IG5hbWUgfSkgPT4gLyhefFtcXC9dKWRhdGFbXFwvXWRhdGFcLnR4dCQvaS50ZXN0KG5h
bWUpKTsKICAgICAgaWYgKCFsZjIpIHsKICAgICAgICAvLyBBIEZsYXNoIGdhbWUsIG9yIHdoYXQg
cmVhZFppcC9hbmFseXplWmlwIHNheSB0aGlzIGlzIG5vdC4KICAgICAgICBjb25zdCBtb3ZpZSA9
IGF3YWl0IGZpbmRNb3ZpZShyZWNlaXZlZCwgemlwKTsKICAgICAgICBpZiAoIW1vdmllKSB7CiAg
ICAgICAgICBpZiAoIXppcCkgdGhyb3cgbmV3IFBhY2tFcnJvcignxJDDonkga2jDtG5nIHBo4bqj
aSBmaWxlIC56aXAsIGPFqW5nIGtow7RuZyBwaOG6o2kgZ2FtZSBGbGFzaCAoLnN3ZiBob+G6t2Mg
LmV4ZSBjw7MgZ2FtZSBGbGFzaCBiw6puIHRyb25nKS4nKTsKICAgICAgICAgIGFuYWx5emVaaXAo
emlwLmVudHJpZXMpOyAvLyB0aHJvd3Mgd2h5IHRoaXMgaXMgbm8gTEYyIGdhbWUgZm9sZGVyCiAg
ICAgICAgfQogICAgICAgIGNvbnN0IHNoYTI1NiA9IGNyeXB0by5jcmVhdGVIYXNoKCdzaGEyNTYn
KS51cGRhdGUobW92aWUpLmRpZ2VzdCgnaGV4Jyk7CiAgICAgICAgY29uc3QgZ2FtZSA9IGZsYXNo
R2FtZShtb3ZpZSk7CiAgICAgICAgYXdhaXQgZnNwLndyaXRlRmlsZShzbGltLCBtb3ZpZSk7CiAg
ICAgICAgZm9yIChjb25zdCBvbGQgb2YgW2Ake2lkfS56aXBgLCBgJHtpZH0uc3dmYF0pIGF3YWl0
IGZzcC5ybShwYXRoLmpvaW4oZGlyZWN0b3J5LCBvbGQpLCB7IGZvcmNlOiB0cnVlIH0pOwogICAg
ICAgIGF3YWl0IGZzcC5yZW5hbWUoc2xpbSwgcGF0aC5qb2luKGRpcmVjdG9yeSwgYCR7aWR9LnN3
ZmApKTsKICAgICAgICBjb25zdCBpbmZvID0geyB0aXRsZSwgc2hhMjU2LCBmaWxlczogMSwga2lu
ZDogJ2ZsYXNoJywgZ2FtZSwgdXBsb2FkZWQ6IG5ldyBEYXRlKCkudG9JU09TdHJpbmcoKSwKICAg
ICAgICAgIG9yaWdpbmFsOiB7IHNpemU6IGJ5dGVzLCBmaWxlczogemlwID8gemlwLmVudHJpZXMu
bGVuZ3RoIDogMSB9IH07CiAgICAgICAgYXdhaXQgZnNwLndyaXRlRmlsZShwYXRoLmpvaW4oZGly
ZWN0b3J5LCBgJHtpZH0uanNvbmApLCBKU09OLnN0cmluZ2lmeShpbmZvLCBudWxsLCAyKSk7CiAg
ICAgICAgYXdhaXQgZnNwLnJtKHJlY2VpdmVkLCB7IGZvcmNlOiB0cnVlIH0pOwogICAgICAgIGxv
ZyhgcGFjayAke2lkfTogJHtieXRlc30gYnl0ZXMgdXBsb2FkZWQsIGEgRmxhc2ggbW92aWUgb2Yg
JHttb3ZpZS5sZW5ndGh9IGtlcHQke2dhbWUgPyBgICgke2dhbWV9KWAgOiAnJ31gKTsKICAgICAg
ICBqc29uKHJlcywgMjAwLCB7IG9rOiB0cnVlLCBpZCwgdGl0bGUsIHNpemU6IG1vdmllLmxlbmd0
aCwgc2hhMjU2LCBmaWxlczogMSwgZHJvcHBlZDogaW5mby5vcmlnaW5hbC5maWxlcyAtIDEsCiAg
ICAgICAgICBraW5kOiAnZmxhc2gnLCBnYW1lLCBvcmlnaW5hbDogaW5mby5vcmlnaW5hbCB9KTsK
ICAgICAgICByZXR1cm47CiAgICAgIH0KICAgICAgY29uc3QgYW5hbHlzaXMgPSBhbmFseXplWmlw
KHppcC5lbnRyaWVzKTsKICAgICAgY29uc3Qgd3JpdHRlbiA9IGF3YWl0IHdyaXRlWmlwKHJlY2Vp
dmVkLCBzbGltLCBhbmFseXNpcy5rZWVwKTsKICAgICAgYXdhaXQgZnNwLnJtKHBhdGguam9pbihk
aXJlY3RvcnksIGAke2lkfS5zd2ZgKSwgeyBmb3JjZTogdHJ1ZSB9KTsKICAgICAgYXdhaXQgZnNw
LnJlbmFtZShzbGltLCBwYXRoLmpvaW4oZGlyZWN0b3J5LCBgJHtpZH0uemlwYCkpOwogICAgICBj
b25zdCBpbmZvID0geyB0aXRsZSwgc2hhMjU2OiB3cml0dGVuLnNoYTI1NiwgZmlsZXM6IHdyaXR0
ZW4uZmlsZXMsIGV4ZWN1dGFibGU6IGFuYWx5c2lzLmV4ZWN1dGFibGUsCiAgICAgICAgdXBsb2Fk
ZWQ6IG5ldyBEYXRlKCkudG9JU09TdHJpbmcoKSwgb3JpZ2luYWw6IHsgc2l6ZTogYnl0ZXMsIGZp
bGVzOiB6aXAuZW50cmllcy5sZW5ndGggfSB9OwogICAgICBhd2FpdCBmc3Aud3JpdGVGaWxlKHBh
dGguam9pbihkaXJlY3RvcnksIGAke2lkfS5qc29uYCksIEpTT04uc3RyaW5naWZ5KGluZm8sIG51
bGwsIDIpKTsKICAgICAgYXdhaXQgZnNwLnJtKHJlY2VpdmVkLCB7IGZvcmNlOiB0cnVlIH0pOwog
ICAgICBsb2coYHBhY2sgJHtpZH06ICR7Ynl0ZXN9IGJ5dGVzIHVwbG9hZGVkLCAke3dyaXR0ZW4u
c2l6ZX0ga2VwdCAoJHt3cml0dGVuLmZpbGVzfSBmaWxlcylgKTsKICAgICAganNvbihyZXMsIDIw
MCwgeyBvazogdHJ1ZSwgaWQsIHRpdGxlLCBzaXplOiB3cml0dGVuLnNpemUsIHNoYTI1Njogd3Jp
dHRlbi5zaGEyNTYsIGZpbGVzOiB3cml0dGVuLmZpbGVzLAogICAgICAgIGRyb3BwZWQ6IGFuYWx5
c2lzLmRyb3BwZWQsIGV4ZWN1dGFibGU6IGFuYWx5c2lzLmV4ZWN1dGFibGUsIG9yaWdpbmFsOiBp
bmZvLm9yaWdpbmFsIH0pOwogICAgfSBjYXRjaCAoZXJyb3IpIHsKICAgICAgYXdhaXQgZnNwLnJt
KHJlY2VpdmVkLCB7IGZvcmNlOiB0cnVlIH0pOwogICAgICBhd2FpdCBmc3Aucm0oc2xpbSwgeyBm
b3JjZTogdHJ1ZSB9KTsKICAgICAgY29uc3QgbWVzc2FnZSA9IGVycm9yIGluc3RhbmNlb2YgUGFj
a0Vycm9yID8gZXJyb3IubWVzc2FnZSA6ICdLaMO0bmcgbMawdSDEkcaw4bujYyBmaWxlOiAnICsg
KGVycm9yLm1lc3NhZ2UgfHwgZXJyb3IpOwogICAgICBpZiAoIXJlcy5oZWFkZXJzU2VudCkganNv
bihyZXMsIGVycm9yIGluc3RhbmNlb2YgUGFja0Vycm9yID8gNDAwIDogNTAwLCB7IGVycm9yOiBt
ZXNzYWdlIH0pOwogICAgfSBmaW5hbGx5IHsKICAgICAgdXBsb2FkaW5nID0gZmFsc2U7CiAgICB9
CiAgfQoKICBhc3luYyBmdW5jdGlvbiBzZXJ2ZVBhY2socmVxLCByZXMsIGlkLCBleHRlbnNpb24g
PSAnemlwJykgewogICAgY29uc3QgaGVhZGVycyA9IHsgJ3gtY29udGVudC10eXBlLW9wdGlvbnMn
OiAnbm9zbmlmZicsIC4uLmFsbG93T3JpZ2luKHJlcSkgfTsKICAgIGlmIChyZXEubWV0aG9kICE9
PSAnR0VUJyAmJiByZXEubWV0aG9kICE9PSAnSEVBRCcpIHsKICAgICAgcmVzLndyaXRlSGVhZCg0
MDUsIHsgLi4uaGVhZGVycywgYWxsb3c6ICdHRVQsIEhFQUQnIH0pOwogICAgICByZXMuZW5kKCk7
CiAgICAgIHJldHVybjsKICAgIH0KICAgIGNvbnN0IGZpbGUgPSBwYXRoLmpvaW4oZGlyZWN0b3J5
IHx8ICcvbm9uZXhpc3RlbnQnLCBgJHtpZH0uJHtleHRlbnNpb259YCk7CiAgICBsZXQgc3RhdDsK
ICAgIHRyeSB7IHN0YXQgPSBhd2FpdCBmc3Auc3RhdChmaWxlKTsgfSBjYXRjaCB7IHN0YXQgPSBu
dWxsOyB9CiAgICBpZiAoIWRpcmVjdG9yeSB8fCAhc3RhdCB8fCAhc3RhdC5pc0ZpbGUoKSkgewog
ICAgICByZXMud3JpdGVIZWFkKDQwNCwgaGVhZGVycyk7CiAgICAgIHJlcy5lbmQoKTsKICAgICAg
cmV0dXJuOwogICAgfQogICAgaWYgKHJlcS5tZXRob2QgPT09ICdHRVQnKSB7CiAgICAgIGNvbnN0
IHF1b3RhID0gY291bnRlZChkb3dubG9hZHMsIGNsaWVudEFkZHJlc3MocmVxKSwgY29uZmlnLnBh
Y2tEb3dubG9hZHNQZXJIb3VyKTsKICAgICAgaWYgKHF1b3RhLm92ZXIpIHsKICAgICAgICByZXMu
d3JpdGVIZWFkKDQyOSwgeyAuLi5oZWFkZXJzLCAncmV0cnktYWZ0ZXInOiBTdHJpbmcocXVvdGEu
cmV0cnkpIH0pOwogICAgICAgIHJlcy5lbmQoKTsKICAgICAgICByZXR1cm47CiAgICAgIH0KICAg
ICAgcXVvdGEuYWRkKCk7CiAgICB9CiAgICByZXMud3JpdGVIZWFkKDIwMCwgeyAuLi5oZWFkZXJz
LCAnY29udGVudC10eXBlJzogZXh0ZW5zaW9uID09PSAnc3dmJyA/ICdhcHBsaWNhdGlvbi94LXNo
b2Nrd2F2ZS1mbGFzaCcgOiAnYXBwbGljYXRpb24vemlwJywKICAgICAgJ2NvbnRlbnQtbGVuZ3Ro
JzogU3RyaW5nKHN0YXQuc2l6ZSksCiAgICAgICdjYWNoZS1jb250cm9sJzogJ25vLWNhY2hlJyB9
KTsKICAgIGlmIChyZXEubWV0aG9kID09PSAnSEVBRCcpIHsKICAgICAgcmVzLmVuZCgpOwogICAg
ICByZXR1cm47CiAgICB9CiAgICBjb25zdCBzdHJlYW0gPSBmcy5jcmVhdGVSZWFkU3RyZWFtKGZp
bGUpOwogICAgc3RyZWFtLm9uKCdlcnJvcicsICgpID0+IHJlcy5kZXN0cm95KCkpOwogICAgc3Ry
ZWFtLnBpcGUocmVzKTsKICB9CgogIC8vIFJldHVybnMgdHJ1ZSB3aGVuIHRoZSByZXF1ZXN0IHdh
cyBvbmUgb2YgdGhlIHBhY2tzJyBhbmQgaGFzIGJlZW4gYW5zd2VyZWQgKG9yIGlzIGJlaW5nIGFu
c3dlcmVkKS4KICBmdW5jdGlvbiBoYW5kbGUocmVxLCByZXMsIHBhdGhuYW1lKSB7CiAgICBpZiAo
cGF0aG5hbWUgPT09ICcvbGYyLXBhY2tzLmpzb24nKSB7CiAgICAgIGxpc3QoKS50aGVuKChwYWNr
cykgPT4ganNvbihyZXMsIDIwMCwgeyBwYWNrczogcGFja3MubWFwKCh7IGlkLCB0aXRsZSwgc2l6
ZSwgc2hhMjU2LCBraW5kLCBnYW1lIH0pID0+ICh7IGlkLCB0aXRsZSwgc2l6ZSwgc2hhMjU2LCBr
aW5kLCBnYW1lIH0pKSB9LAogICAgICAgIHsgJ2FjY2Vzcy1jb250cm9sLWFsbG93LW9yaWdpbic6
ICcqJyB9KSk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgY29uc3QgcGFjayA9IHBhdGhu
YW1lLm1hdGNoKC9eXC9sZjItcGFja3NcLyhbYS16MC05XVthLXowLTktXXswLDM5fSlcLih6aXB8
c3dmKSQvKTsKICAgIGlmIChwYWNrKSB7CiAgICAgIHNlcnZlUGFjayhyZXEsIHJlcywgcGFja1sx
XSwgcGFja1syXSkuY2F0Y2goKCkgPT4gcmVzLmRlc3Ryb3koKSk7CiAgICAgIHJldHVybiB0cnVl
OwogICAgfQogICAgaWYgKHBhdGhuYW1lID09PSAnL2FkbWluJyB8fCBwYXRobmFtZSA9PT0gJy9h
ZG1pbi8nKSB7CiAgICAgIHJlcy53cml0ZUhlYWQoMjAwLCB7ICdjb250ZW50LXR5cGUnOiAndGV4
dC9odG1sOyBjaGFyc2V0PXV0Zi04JywgJ2NhY2hlLWNvbnRyb2wnOiAnbm8tc3RvcmUnLAogICAg
ICAgICd4LWZyYW1lLW9wdGlvbnMnOiAnREVOWScsICdyZWZlcnJlci1wb2xpY3knOiAnbm8tcmVm
ZXJyZXInIH0pOwogICAgICByZXMuZW5kKEFETUlOX1BBR0UpOwogICAgICByZXR1cm4gdHJ1ZTsK
ICAgIH0KICAgIGlmIChwYXRobmFtZSA9PT0gJy9hZG1pbi9hcGkvcGFja3MnICYmIHJlcS5tZXRo
b2QgPT09ICdHRVQnKSB7CiAgICAgIGlmIChhdXRob3JpemVkKHJlcSwgcmVzKSkgbGlzdCgpLnRo
ZW4oKHBhY2tzKSA9PiBqc29uKHJlcywgMjAwLCB7IHBhY2tzLCBtYXhCeXRlczogY29uZmlnLm1h
eFBhY2tCeXRlcyB9KSk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgaWYgKHBhdGhuYW1l
ID09PSAnL2FkbWluL2FwaS9oZi1qb3VybmFsJyAmJiByZXEubWV0aG9kID09PSAnR0VUJykgewog
ICAgICAvLyBUaGUgSGVybyBGaWdodGVyIHJvb21zJyBqb3VybmFsIChoZi1yb29tLmpzKTogd2hh
dCBoYXBwZW5lZCBpbiB0aGVtIGxhdGVseSwgd2l0aCB0aGUgZGV0YWlscyBvZiBldmVyeQogICAg
ICAvLyBmaWdodCB0aGF0IHdlbnQgb3V0IG9mIHN0ZXAsIGZvciBmaW5kaW5nIHRoZSBjYXVzZS4K
ICAgICAgaWYgKGF1dGhvcml6ZWQocmVxLCByZXMpKSB7CiAgICAgICAgcmVzLndyaXRlSGVhZCgy
MDAsIHsgJ2NvbnRlbnQtdHlwZSc6ICd0ZXh0L3BsYWluOyBjaGFyc2V0PXV0Zi04JywgJ2NhY2hl
LWNvbnRyb2wnOiAnbm8tc3RvcmUnIH0pOwogICAgICAgIHJlcy5lbmQoaGZKb3VybmFsID8gaGZK
b3VybmFsKCkgOiAnbm8gSGVybyBGaWdodGVyIHJvb21zXG4nKTsKICAgICAgfQogICAgICByZXR1
cm4gdHJ1ZTsKICAgIH0KICAgIGlmIChwYXRobmFtZSA9PT0gJy9hZG1pbi9hcGkvaGYtYWNjb3Vu
dHMnICYmIHJlcS5tZXRob2QgPT09ICdHRVQnKSB7CiAgICAgIGlmIChhdXRob3JpemVkKHJlcSwg
cmVzKSkganNvbihyZXMsIDIwMCwgeyBhY2NvdW50czogaGZBY2NvdW50cyA/IGhmQWNjb3VudHMu
bGlzdCgpIDogW10gfSk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgY29uc3QgaGZBY2Nv
dW50ID0gcGF0aG5hbWUubWF0Y2goL15cL2FkbWluXC9hcGlcL2hmLWFjY291bnRzXC8oWzAtOV17
MSwxMn0pJC8pOwogICAgaWYgKGhmQWNjb3VudCkgewogICAgICByZXEucmVzdW1lKCk7CiAgICAg
IGlmIChyZXEubWV0aG9kICE9PSAnUE9TVCcpIHsKICAgICAgICBqc29uKHJlcywgNDA1LCB7IGVy
cm9yOiAnbWV0aG9kIG5vdCBhbGxvd2VkJyB9LCB7IGFsbG93OiAnUE9TVCcgfSk7CiAgICAgICAg
cmV0dXJuIHRydWU7CiAgICAgIH0KICAgICAgaWYgKCFhdXRob3JpemVkKHJlcSwgcmVzKSkgcmV0
dXJuIHRydWU7CiAgICAgIGNvbnN0IG9uID0gbmV3IFVSTChyZXEudXJsLCAnaHR0cDovL3JlbGF5
LmludmFsaWQnKS5zZWFyY2hQYXJhbXMuZ2V0KCdwcmVtaXVtJykgPT09ICcxJzsKICAgICAgY29u
c3QgYWNjb3VudCA9IGhmQWNjb3VudHMgPyBoZkFjY291bnRzLnNldFByZW1pdW0oaGZBY2NvdW50
WzFdLCBvbikgOiBudWxsOwogICAgICBpZiAoIWFjY291bnQpIHsKICAgICAgICBqc29uKHJlcywg
NDA0LCB7IGVycm9yOiAnS2jDtG5nIGPDsyB0w6BpIGtob+G6o24gSGVybyBGaWdodGVyIG7DoHku
JyB9KTsKICAgICAgICByZXR1cm4gdHJ1ZTsKICAgICAgfQogICAgICBsb2coYGhmOiBhY2NvdW50
ICR7YWNjb3VudC5pZH0gIiR7YWNjb3VudC5uYW1lfSI6IHByZW1pdW0gY2hhcmFjdGVycyAke29u
ID8gJ29wZW4nIDogJ2xvY2tlZCd9YCk7CiAgICAgIGpzb24ocmVzLCAyMDAsIHsgb2s6IHRydWUs
IGFjY291bnQgfSk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgY29uc3QgbWFuYWdlZCA9
IHBhdGhuYW1lLm1hdGNoKC9eXC9hZG1pblwvYXBpXC9wYWNrc1wvKFteL10qKSQvKTsKICAgIGlm
IChtYW5hZ2VkKSB7CiAgICAgIGNvbnN0IGlkID0gbWFuYWdlZFsxXTsKICAgICAgaWYgKCFQQUNL
X0lELnRlc3QoaWQpKSB7CiAgICAgICAganNvbihyZXMsIDQwMCwgeyBlcnJvcjogJ03DoyBuZ+G6
r24gY2jhu4kgZ+G7k20gY2jhu68gdGjGsOG7nW5nIGEteiwgc+G7kSB2w6AgZOG6pXUgZ+G6oWNo
IG5nYW5nICh04buRaSDEkWEgNDAga8O9IHThu7EpLicgfSk7CiAgICAgICAgcmV0dXJuIHRydWU7
CiAgICAgIH0KICAgICAgaWYgKHJlcS5tZXRob2QgPT09ICdQVVQnKSB7CiAgICAgICAgaWYgKCFh
dXRob3JpemVkKHJlcSwgcmVzKSkgeyByZXEucmVzdW1lKCk7IHJldHVybiB0cnVlOyB9CiAgICAg
ICAgY29uc3QgdGl0bGUgPSBTdHJpbmcobmV3IFVSTChyZXEudXJsLCAnaHR0cDovL3JlbGF5Lmlu
dmFsaWQnKS5zZWFyY2hQYXJhbXMuZ2V0KCd0aXRsZScpIHx8IGlkKS50cmltKCkuc2xpY2UoMCwg
NjApIHx8IGlkOwogICAgICAgIHVwbG9hZChyZXEsIHJlcywgaWQsIHRpdGxlKS5jYXRjaCgoKSA9
PiByZXMuZGVzdHJveSgpKTsKICAgICAgICByZXR1cm4gdHJ1ZTsKICAgICAgfQogICAgICBpZiAo
cmVxLm1ldGhvZCA9PT0gJ0RFTEVURScpIHsKICAgICAgICBpZiAoIWF1dGhvcml6ZWQocmVxLCBy
ZXMpKSByZXR1cm4gdHJ1ZTsKICAgICAgICBQcm9taXNlLmFsbChbYCR7aWR9LnppcGAsIGAke2lk
fS5zd2ZgLCBgJHtpZH0uanNvbmBdLm1hcCgobmFtZSkgPT4gZnNwLnJtKHBhdGguam9pbihkaXJl
Y3RvcnkgfHwgJy9ub25leGlzdGVudCcsIG5hbWUpLCB7IGZvcmNlOiB0cnVlIH0pKSkKICAgICAg
ICAgIC50aGVuKCgpID0+IHsgbG9nKGBwYWNrICR7aWR9OiByZW1vdmVkYCk7IGpzb24ocmVzLCAy
MDAsIHsgb2s6IHRydWUgfSk7IH0pCiAgICAgICAgICAuY2F0Y2goKGVycm9yKSA9PiBqc29uKHJl
cywgNTAwLCB7IGVycm9yOiBTdHJpbmcoZXJyb3IubWVzc2FnZSB8fCBlcnJvcikgfSkpOwogICAg
ICAgIHJldHVybiB0cnVlOwogICAgICB9CiAgICAgIGpzb24ocmVzLCA0MDUsIHsgZXJyb3I6ICdt
ZXRob2Qgbm90IGFsbG93ZWQnIH0sIHsgYWxsb3c6ICdQVVQsIERFTEVURScgfSk7CiAgICAgIHJl
dHVybiB0cnVlOwogICAgfQogICAgcmV0dXJuIGZhbHNlOwogIH0KCiAgcmV0dXJuIHsgaGFuZGxl
LCBsaXN0LCBjbGVhbnVwOiAoKSA9PiB7CiAgICBjb25zdCBub3cgPSBEYXRlLm5vdygpOwogICAg
Zm9yIChjb25zdCBtYXAgb2YgW2Rvd25sb2FkcywgZmFpbHVyZXNdKSBmb3IgKGNvbnN0IFtrZXks
IGVudHJ5XSBvZiBtYXApIGlmIChlbnRyeS51bnRpbCA8PSBub3cpIG1hcC5kZWxldGUoa2V5KTsK
ICB9IH07Cn0KCi8vIFRoZSBwYWdlIGF0IC9hZG1pbiAoVmlldG5hbWVzZTogdGhlIHJlbGF5J3Mg
b3duZXIgcmVhZHMgaXQpLgpjb25zdCBBRE1JTl9QQUdFID0gYDwhZG9jdHlwZSBodG1sPgo8aHRt
bCBsYW5nPSJ2aSI+PGhlYWQ+PG1ldGEgY2hhcnNldD0idXRmLTgiPjxtZXRhIG5hbWU9InZpZXdw
b3J0IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lkdGgsIGluaXRpYWwtc2NhbGU9MSI+Cjx0aXRs
ZT5PcGVuTEYyIHJlbGF5OiBi4bqjbiBtb2Q8L3RpdGxlPgo8c3R5bGU+CiAgYm9keSB7IG1hcmdp
bjogMDsgcGFkZGluZzogMS41cmVtOyBiYWNrZ3JvdW5kOiAjMTExODI3OyBjb2xvcjogI2YzZjRm
NjsgZm9udDogMTZweC8xLjUgc3lzdGVtLXVpLCBzYW5zLXNlcmlmOyB9CiAgbWFpbiB7IG1heC13
aWR0aDogNzYwcHg7IG1hcmdpbjogYXV0bzsgfQogIGgxIHsgZm9udC1zaXplOiAxLjVyZW07IG1h
cmdpbjogMCAwIC4yNXJlbTsgfQogIC5jYXJkIHsgYmFja2dyb3VuZDogIzFmMjkzNzsgYm9yZGVy
OiAxcHggc29saWQgIzM3NDE1MTsgYm9yZGVyLXJhZGl1czogMTJweDsgcGFkZGluZzogMXJlbSAx
LjJyZW07IG1hcmdpbjogMXJlbSAwOyB9CiAgbGFiZWwgeyBkaXNwbGF5OiBibG9jazsgbWFyZ2lu
OiAuNnJlbSAwIC4ycmVtOyBmb250LXdlaWdodDogNjAwOyB9CiAgaW5wdXRbdHlwZT10ZXh0XSwg
aW5wdXRbdHlwZT1wYXNzd29yZF0geyB3aWR0aDogMTAwJTsgYm94LXNpemluZzogYm9yZGVyLWJv
eDsgcGFkZGluZzogLjVyZW0gLjZyZW07IGZvbnQ6IGluaGVyaXQ7CiAgICBib3JkZXItcmFkaXVz
OiA4cHg7IGJvcmRlcjogMXB4IHNvbGlkICM0YjU1NjM7IGJhY2tncm91bmQ6ICMwYjEyMjA7IGNv
bG9yOiBpbmhlcml0OyB9CiAgYnV0dG9uIHsgcGFkZGluZzogLjU1cmVtIDEuMXJlbTsgZm9udDog
aW5oZXJpdDsgYm9yZGVyLXJhZGl1czogOHB4OyBib3JkZXI6IDA7IGN1cnNvcjogcG9pbnRlcjsg
YmFja2dyb3VuZDogI2Y1OWUwYjsgY29sb3I6ICMxZjEzMDA7IGZvbnQtd2VpZ2h0OiA3MDA7IH0K
ICBidXR0b24uc2Vjb25kYXJ5IHsgYmFja2dyb3VuZDogIzM3NDE1MTsgY29sb3I6ICNmM2Y0ZjY7
IGZvbnQtd2VpZ2h0OiA1MDA7IH0KICBidXR0b246ZGlzYWJsZWQgeyBvcGFjaXR5OiAuNTsgY3Vy
c29yOiBkZWZhdWx0OyB9CiAgcHJvZ3Jlc3MgeyB3aWR0aDogMTAwJTsgaGVpZ2h0OiAuOHJlbTsg
bWFyZ2luLXRvcDogLjhyZW07IH0KICAubm90ZSB7IGNvbG9yOiAjOWNhM2FmOyBmb250LXNpemU6
IC45cmVtOyB9CiAgLm9rIHsgY29sb3I6ICM2ZWU3Yjc7IH0gLmJhZCB7IGNvbG9yOiAjZmNhNWE1
OyB9CiAgdGFibGUgeyB3aWR0aDogMTAwJTsgYm9yZGVyLWNvbGxhcHNlOiBjb2xsYXBzZTsgfSB0
ZCwgdGggeyB0ZXh0LWFsaWduOiBsZWZ0OyBwYWRkaW5nOiAuNHJlbSAuM3JlbTsgYm9yZGVyLWJv
dHRvbTogMXB4IHNvbGlkICMzNzQxNTE7IHZlcnRpY2FsLWFsaWduOiB0b3A7IH0KICBjb2RlIHsg
YmFja2dyb3VuZDogIzBiMTIyMDsgcGFkZGluZzogLjA1cmVtIC4zcmVtOyBib3JkZXItcmFkaXVz
OiA0cHg7IH0KPC9zdHlsZT48L2hlYWQ+Cjxib2R5PjxtYWluPgogIDxoMT5C4bqjbiBtb2QgY2hv
IE9wZW5MRjI8L2gxPgogIDxwIGNsYXNzPSJub3RlIj5U4bqjaSBsw6puIG3hu5l0IGZpbGUgLnpp
cCBjaOG7qWEgY+G6oyB0aMawIG3hu6VjIGdhbWUgY+G7p2EgYuG6o24gbW9kIChjw7MgZmlsZSAu
ZXhlIHbDoCB0aMawIG3hu6VjIGRhdGEsIHNwcml0ZSwgYmdtLCBiZykuCiAgICBSZWxheSBjaOG7
iSBnaeG7ryBs4bqhaSBwaOG6p24gZ2FtZSBj4bqnbiwgcuG7k2kgcGjDoXQgY2hvIHRyw6xuaCBk
dXnhu4d0IGPhu6dhIG5nxrDhu51pIGNoxqFpLiBBaSBjxaluZyBjaOG7jW4gY8O5bmcgbeG7mXQg
YuG6o24gbW9kIG3hu5tpIHbDoG8gY2h1bmcgcGjDsm5nIMSRxrDhu6NjLjwvcD4KICA8cCBjbGFz
cz0ibm90ZSI+R2FtZSBIZXJvIEZpZ2h0ZXIgY8WpbmcgdOG6o2kgbMOqbiDhu58gxJHDonk6IGZp
bGUgPGNvZGU+SEZ2MC43LnppcDwvY29kZT4gKGhv4bq3YyA8Y29kZT5IRnYwLjcrLmV4ZTwvY29k
ZT4pLiBSZWxheSBnaeG7ryBwaOG6p24gZ2FtZSBGbGFzaCBiw6puIHRyb25nOwogICAgdHLDqm4g
dHJhbmcgZ2FtZSwgY2jhu41uIDxiPkhlcm8gRmlnaHRlcjwvYj4g4bufIG3hu6VjIEdhbWUuPC9w
PgogIDxkaXYgY2xhc3M9ImNhcmQiPgogICAgPGxhYmVsIGZvcj0ia2V5Ij5Nw6MgcXXhuqNuIHRy
4buLIChBRE1JTl9LRVkpPC9sYWJlbD4KICAgIDxpbnB1dCBpZD0ia2V5IiB0eXBlPSJwYXNzd29y
ZCIgYXV0b2NvbXBsZXRlPSJjdXJyZW50LXBhc3N3b3JkIiBwbGFjZWhvbGRlcj0iaW4gcmEga2hp
IGNo4bqheSBpbnN0YWxsLXZwcy5zaCI+CiAgICA8bGFiZWwgZm9yPSJmaWxlIj5GaWxlIC56aXAg
Y+G7p2EgYuG6o24gbW9kPC9sYWJlbD4KICAgIDxpbnB1dCBpZD0iZmlsZSIgdHlwZT0iZmlsZSIg
YWNjZXB0PSIuemlwLC5leGUsLnN3ZixhcHBsaWNhdGlvbi96aXAiPgogICAgPGxhYmVsIGZvcj0i
dGl0bGUiPlTDqm4gaGnhu4NuIHRo4buLIHRyw6puIHRyYW5nIGdhbWU8L2xhYmVsPgogICAgPGlu
cHV0IGlkPSJ0aXRsZSIgdHlwZT0idGV4dCIgbWF4bGVuZ3RoPSI2MCIgcGxhY2Vob2xkZXI9InbD
rSBk4bulOiBPbmUgUGllY2UgR3JhbmRXb3JsZCI+CiAgICA8bGFiZWwgZm9yPSJpZCI+TcOjIG5n
4bqvbiAoZMO5bmcgdHJvbmcgbGluayBt4budaSk8L2xhYmVsPgogICAgPGlucHV0IGlkPSJpZCIg
dHlwZT0idGV4dCIgbWF4bGVuZ3RoPSI0MCIgcGxhY2Vob2xkZXI9InbDrSBk4bulOiBvbmVwaWVj
ZSIgcGF0dGVybj0iW2EtejAtOV1bYS16MC05LV0qIj4KICAgIDxwPjxidXR0b24gaWQ9InVwbG9h
ZCI+VOG6o2kgbMOqbjwvYnV0dG9uPjwvcD4KICAgIDxwcm9ncmVzcyBpZD0icHJvZ3Jlc3MiIGhp
ZGRlbj48L3Byb2dyZXNzPgogICAgPHAgaWQ9InN0YXR1cyIgcm9sZT0ic3RhdHVzIiBjbGFzcz0i
bm90ZSI+PC9wPgogIDwvZGl2PgogIDxkaXYgY2xhc3M9ImNhcmQiPgogICAgPGgyIHN0eWxlPSJm
b250LXNpemU6MS4xNXJlbTttYXJnaW46MCAwIC41cmVtIj5Dw6FjIGLhuqNuIG1vZCB0csOqbiBy
ZWxheTwvaDI+CiAgICA8cD48YnV0dG9uIGlkPSJyZWZyZXNoIiBjbGFzcz0ic2Vjb25kYXJ5Ij5Y
ZW0gZGFuaCBzw6FjaDwvYnV0dG9uPjwvcD4KICAgIDx0YWJsZT48dGJvZHkgaWQ9Imxpc3QiPjwv
dGJvZHk+PC90YWJsZT4KICA8L2Rpdj4KICA8ZGl2IGNsYXNzPSJjYXJkIj4KICAgIDxoMiBzdHls
ZT0iZm9udC1zaXplOjEuMTVyZW07bWFyZ2luOjAgMCAuNXJlbSI+UXXDom4gbGltaXQgdHJvbmcg
SGVybyBGaWdodGVyPC9oMj4KICAgIDxwIGNsYXNzPSJub3RlIj5MZW8sIEVhc29uLCBJY3p6eSwg
SGVhdGVyLCBSYXllIHbDoCBMaXZlcm1vcmUgYuG7iyBraMOzYSB24bubaSBuZ8aw4budaSBjaMah
aSAobcOheSB24bqrbiBkw7luZyDEkcaw4bujYykuIE3hu58gY2hvIHTDoGkga2hv4bqjbiBuw6Bv
IHRow6wKICAgICAgdMOgaSBraG/huqNuIOG6pXkgY2jhu41uIMSRxrDhu6NjIGPDoWMgcXXDom4g
bsOgeSwg4bufIGxldmVsIDE2LCBr4buDIGPhuqMgdHJvbmcgcGjDsm5nIGNoxqFpIG3huqFuZyDi
gJQgdOG7qyBs4bqnbiDEkcSDbmcgbmjhuq1wIHNhdSAodOG6o2kgbOG6oWkgdHJhbmcgZ2FtZSBy
4buTaQogICAgICDEkcSDbmcgbmjhuq1wKS4gTeG6uW86IGzDoG0gbeG7mXQgdMOgaSBraG/huqNu
IHJpw6puZyDEkeG7gyBjaMahaSBxdcOibiBsaW1pdDsgdMOgaSBraG/huqNuIHRoxrDhu51uZyBj
4bunYSBi4bqhbiB24bqrbiBuaMawIG3hu41pIG5nxrDhu51pLjwvcD4KICAgIDxwPjxidXR0b24g
aWQ9ImhmYWNjb3VudHMiIGNsYXNzPSJzZWNvbmRhcnkiPlhlbSB0w6BpIGtob+G6o248L2J1dHRv
bj48L3A+CiAgICA8aW5wdXQgaWQ9ImhmZmlsdGVyIiB0eXBlPSJ0ZXh0IiBwbGFjZWhvbGRlcj0i
VMOsbSB0aGVvIHTDqm4gaG/hurdjIGUtbWFpbCIgaGlkZGVuPgogICAgPHAgaWQ9Imhmc3RhdHVz
IiByb2xlPSJzdGF0dXMiIGNsYXNzPSJub3RlIj48L3A+CiAgICA8dGFibGU+PHRib2R5IGlkPSJo
Zmxpc3QiPjwvdGJvZHk+PC90YWJsZT4KICA8L2Rpdj4KICA8ZGl2IGNsYXNzPSJjYXJkIj4KICAg
IDxoMiBzdHlsZT0iZm9udC1zaXplOjEuMTVyZW07bWFyZ2luOjAgMCAuNXJlbSI+Tmjhuq10IGvD
vSBwaMOybmcgSGVybyBGaWdodGVyPC9oMj4KICAgIDxwIGNsYXNzPSJub3RlIj5BaSB2w6BvL3Jh
IHBow7JuZywgdHLhuq1uIG7DoG8gYuG6r3QgxJHhuqd1IHbDoCBr4bq/dCB0aMO6YywgYWkgdOG6
oW0gZOG7q25nLCB2w6Aga2hpIGhhaSBtw6F5IGzhu4djaCBuaGF1IChkZXN5bmMpIHRow6wgbeG7
jWkgdGjhu6kgaGFpIGdhbWUKICAgICAgxJHDoyBiw6FvIHF1YW5oIGtodW5nIGjDrG5oIMSRw7Mu
IEtoaSBn4bq3cCBs4buXaSBkZXN5bmMsIGLhuqVtIHhlbSBy4buTaSBjaMOpcCB0b8OgbiBi4buZ
IG7hu5lpIGR1bmcgZ+G7rWkgY2hvIG5nxrDhu51pIGzDoG0gd2ViLjwvcD4KICAgIDxwPjxidXR0
b24gaWQ9ImpvdXJuYWwiIGNsYXNzPSJzZWNvbmRhcnkiPlhlbSBuaOG6rXQga8O9PC9idXR0b24+
IDxidXR0b24gaWQ9ImNvcHlqb3VybmFsIiBjbGFzcz0ic2Vjb25kYXJ5IiBoaWRkZW4+Q2jDqXAg
buG7mWkgZHVuZzwvYnV0dG9uPjwvcD4KICAgIDxwcmUgaWQ9ImpvdXJuYWx0ZXh0IiBzdHlsZT0i
d2hpdGUtc3BhY2U6cHJlLXdyYXA7Zm9udC1zaXplOi44cmVtO21heC1oZWlnaHQ6NjB2aDtvdmVy
ZmxvdzphdXRvO2JhY2tncm91bmQ6IzBiMTIyMDtwYWRkaW5nOi42cmVtO2JvcmRlci1yYWRpdXM6
OHB4IiBoaWRkZW4+PC9wcmU+CiAgPC9kaXY+CjwvbWFpbj4KPHNjcmlwdD4KICBjb25zdCAkID0g
KGlkKSA9PiBkb2N1bWVudC5nZXRFbGVtZW50QnlJZChpZCk7CiAgY29uc3QgYXBpID0gbG9jYXRp
b24ucGF0aG5hbWUucmVwbGFjZSgvXFwvPyQvLCAnLycpICsgJ2FwaS9wYWNrcyc7CiAgdHJ5IHsg
JCgna2V5JykudmFsdWUgPSBsb2NhbFN0b3JhZ2UuZ2V0SXRlbSgnbGYyLWFkbWluLWtleScpIHx8
ICcnOyB9IGNhdGNoIChlcnJvcikge30KICBjb25zdCByZW1lbWJlciA9ICgpID0+IHsgdHJ5IHsg
bG9jYWxTdG9yYWdlLnNldEl0ZW0oJ2xmMi1hZG1pbi1rZXknLCAkKCdrZXknKS52YWx1ZSk7IH0g
Y2F0Y2ggKGVycm9yKSB7fSB9OwogIGNvbnN0IHNsdWcgPSAodGV4dCkgPT4gdGV4dC50b0xvd2Vy
Q2FzZSgpLm5vcm1hbGl6ZSgnTkZEJykucmVwbGFjZSgvW1xcdTAzMDAtXFx1MDM2Zl0vZywgJycp
LnJlcGxhY2UoL8SRL2csICdkJykKICAgIC5yZXBsYWNlKC9bXmEtejAtOV0rL2csICctJykucmVw
bGFjZSgvXi0rfC0rJC9nLCAnJykuc2xpY2UoMCwgNDApIHx8ICdtb2QnOwogICQoJ2ZpbGUnKS5h
ZGRFdmVudExpc3RlbmVyKCdjaGFuZ2UnLCAoKSA9PiB7CiAgICBjb25zdCBmaWxlID0gJCgnZmls
ZScpLmZpbGVzWzBdOwogICAgaWYgKCFmaWxlKSByZXR1cm47CiAgICBsZXQgbmFtZSA9IGZpbGUu
bmFtZS5yZXBsYWNlKC9cXC4oemlwfGV4ZXxzd2YpJC9pLCAnJykucmVwbGFjZSgvW19dKy9nLCAn
ICcpLnRyaW0oKTsKICAgIGlmICgvXmhmID92PzBcXC43L2kudGVzdChuYW1lKSkgbmFtZSA9ICdI
ZXJvIEZpZ2h0ZXIgdjAuNysnOwogICAgaWYgKCEkKCd0aXRsZScpLnZhbHVlKSAkKCd0aXRsZScp
LnZhbHVlID0gbmFtZTsKICAgIGlmICghJCgnaWQnKS52YWx1ZSkgJCgnaWQnKS52YWx1ZSA9IHNs
dWcobmFtZSk7CiAgfSk7CiAgJCgndGl0bGUnKS5hZGRFdmVudExpc3RlbmVyKCdpbnB1dCcsICgp
ID0+IHsgaWYgKCEkKCdpZCcpLmRhdGFzZXQudG91Y2hlZCkgJCgnaWQnKS52YWx1ZSA9IHNsdWco
JCgndGl0bGUnKS52YWx1ZSk7IH0pOwogICQoJ2lkJykuYWRkRXZlbnRMaXN0ZW5lcignaW5wdXQn
LCAoKSA9PiB7ICQoJ2lkJykuZGF0YXNldC50b3VjaGVkID0gJzEnOyB9KTsKICBjb25zdCBtYiA9
IChieXRlcykgPT4gKGJ5dGVzIC8gMWU2KS50b0ZpeGVkKDEpICsgJyBNQic7CiAgZnVuY3Rpb24g
c3RhdHVzKHRleHQsIGtpbmQpIHsgJCgnc3RhdHVzJykudGV4dENvbnRlbnQgPSB0ZXh0OyAkKCdz
dGF0dXMnKS5jbGFzc05hbWUgPSBraW5kIHx8ICdub3RlJzsgfQogICQoJ3VwbG9hZCcpLmFkZEV2
ZW50TGlzdGVuZXIoJ2NsaWNrJywgKCkgPT4gewogICAgY29uc3QgZmlsZSA9ICQoJ2ZpbGUnKS5m
aWxlc1swXTsKICAgIGNvbnN0IGlkID0gJCgnaWQnKS52YWx1ZS50cmltKCk7CiAgICBpZiAoISQo
J2tleScpLnZhbHVlKSByZXR1cm4gc3RhdHVzKCdOaOG6rXAgbcOjIHF14bqjbiB0cuG7iyB0csaw
4bubYy4nLCAnYmFkJyk7CiAgICBpZiAoIWZpbGUpIHJldHVybiBzdGF0dXMoJ0No4buNbiBmaWxl
IC56aXAgdHLGsOG7m2MuJywgJ2JhZCcpOwogICAgaWYgKCEvXlthLXowLTldW2EtejAtOS1dezAs
Mzl9JC8udGVzdChpZCkpIHJldHVybiBzdGF0dXMoJ03DoyBuZ+G6r24gY2jhu4kgZ+G7k20gY2jh
u68gdGjGsOG7nW5nIGEteiwgc+G7kSB2w6AgZOG6pXUgZ+G6oWNoIG5nYW5nLicsICdiYWQnKTsK
ICAgIHJlbWVtYmVyKCk7CiAgICBjb25zdCByZXF1ZXN0ID0gbmV3IFhNTEh0dHBSZXF1ZXN0KCk7
CiAgICByZXF1ZXN0Lm9wZW4oJ1BVVCcsIGFwaSArICcvJyArIGlkICsgJz90aXRsZT0nICsgZW5j
b2RlVVJJQ29tcG9uZW50KCQoJ3RpdGxlJykudmFsdWUudHJpbSgpIHx8IGlkKSk7CiAgICByZXF1
ZXN0LnNldFJlcXVlc3RIZWFkZXIoJ3gtYWRtaW4ta2V5JywgJCgna2V5JykudmFsdWUpOwogICAg
cmVxdWVzdC5zZXRSZXF1ZXN0SGVhZGVyKCdjb250ZW50LXR5cGUnLCAnYXBwbGljYXRpb24vemlw
Jyk7CiAgICAkKCdwcm9ncmVzcycpLmhpZGRlbiA9IGZhbHNlOwogICAgJCgndXBsb2FkJykuZGlz
YWJsZWQgPSB0cnVlOwogICAgcmVxdWVzdC51cGxvYWQub25wcm9ncmVzcyA9IChldmVudCkgPT4g
ewogICAgICBpZiAoIWV2ZW50Lmxlbmd0aENvbXB1dGFibGUpIHJldHVybjsKICAgICAgJCgncHJv
Z3Jlc3MnKS5tYXggPSBldmVudC50b3RhbDsKICAgICAgJCgncHJvZ3Jlc3MnKS52YWx1ZSA9IGV2
ZW50LmxvYWRlZDsKICAgICAgc3RhdHVzKCfEkGFuZyB04bqjaSBsw6puOiAnICsgbWIoZXZlbnQu
bG9hZGVkKSArICcgLyAnICsgbWIoZXZlbnQudG90YWwpICsgKGV2ZW50LmxvYWRlZCA9PT0gZXZl
bnQudG90YWwgPyAnIChyZWxheSDEkWFuZyB44butIGzDvS4uLiknIDogJycpKTsKICAgIH07CiAg
ICByZXF1ZXN0Lm9ubG9hZCA9ICgpID0+IHsKICAgICAgJCgndXBsb2FkJykuZGlzYWJsZWQgPSBm
YWxzZTsKICAgICAgJCgncHJvZ3Jlc3MnKS5oaWRkZW4gPSB0cnVlOwogICAgICBsZXQgYm9keSA9
IHt9OwogICAgICB0cnkgeyBib2R5ID0gSlNPTi5wYXJzZShyZXF1ZXN0LnJlc3BvbnNlVGV4dCk7
IH0gY2F0Y2ggKGVycm9yKSB7fQogICAgICBpZiAocmVxdWVzdC5zdGF0dXMgPT09IDIwMCkgewog
ICAgICAgIGlmIChib2R5LmtpbmQgPT09ICdmbGFzaCcpIHsKICAgICAgICAgIHN0YXR1cygnWG9u
ZzogIicgKyBib2R5LnRpdGxlICsgJyIgKGdhbWUgRmxhc2gsICcgKyBtYihib2R5LnNpemUpICsg
JykuICcKICAgICAgICAgICAgKyAoYm9keS5nYW1lID09PSAnaGVyb2ZpZ2h0ZXInID8gJ1Ryw6pu
IHRyYW5nIGdhbWUsIGNo4buNbiBIZXJvIEZpZ2h0ZXIg4bufIG3hu6VjIEdhbWUuJyA6ICfEkMOi
eSBraMO0bmcgcGjhuqNpIEhlcm8gRmlnaHRlcjogdHJhbmcgZ2FtZSBjaMawYSBjaMahaSDEkcaw
4bujYyBnYW1lIG7DoHkuJyksIGJvZHkuZ2FtZSA/ICdvaycgOiAnYmFkJyk7CiAgICAgICAgfSBl
bHNlIHsKICAgICAgICAgIHN0YXR1cygnWG9uZzogIicgKyBib2R5LnRpdGxlICsgJyIgKCcgKyBt
Yihib2R5LnNpemUpICsgJywgJyArIGJvZHkuZmlsZXMgKyAnIGZpbGUsIGLhu48gYuG7m3QgJyAr
IGJvZHkuZHJvcHBlZCArICcgZmlsZSBraMO0bmcgY+G6p24pLiAnCiAgICAgICAgICAgICsgJ1Ry
w6puIHRyYW5nIGdhbWUsIGNo4buNbiBuw7Mg4bufIG3hu6VjIEdhbWUsIGhv4bq3YyBn4butaSBs
aW5rIG3hu51pIGPDsyB0aMOqbSAmcGFjaz0nICsgYm9keS5pZCArICcuJywgJ29rJyk7CiAgICAg
ICAgfQogICAgICAgIHJlZnJlc2goKTsKICAgICAgfSBlbHNlIHN0YXR1cygnS2jDtG5nIMSRxrDh
u6NjOiAnICsgKGJvZHkuZXJyb3IgfHwgKCds4buXaSAnICsgcmVxdWVzdC5zdGF0dXMpKSwgJ2Jh
ZCcpOwogICAgfTsKICAgIHJlcXVlc3Qub25lcnJvciA9ICgpID0+IHsgJCgndXBsb2FkJykuZGlz
YWJsZWQgPSBmYWxzZTsgJCgncHJvZ3Jlc3MnKS5oaWRkZW4gPSB0cnVlOyBzdGF0dXMoJ03huqV0
IGvhur90IG7hu5FpIGtoaSB04bqjaSBsw6puLicsICdiYWQnKTsgfTsKICAgIHJlcXVlc3Quc2Vu
ZChmaWxlKTsKICB9KTsKICBhc3luYyBmdW5jdGlvbiByZWZyZXNoKCkgewogICAgaWYgKCEkKCdr
ZXknKS52YWx1ZSkgcmV0dXJuIHN0YXR1cygnTmjhuq1wIG3DoyBxdeG6o24gdHLhu4sgxJHhu4Mg
eGVtIGRhbmggc8OhY2guJywgJ2JhZCcpOwogICAgcmVtZW1iZXIoKTsKICAgIGNvbnN0IHJlc3Bv
bnNlID0gYXdhaXQgZmV0Y2goYXBpLCB7IGhlYWRlcnM6IHsgJ3gtYWRtaW4ta2V5JzogJCgna2V5
JykudmFsdWUgfSB9KTsKICAgIGNvbnN0IGJvZHkgPSBhd2FpdCByZXNwb25zZS5qc29uKCkuY2F0
Y2goKCkgPT4gKHt9KSk7CiAgICBpZiAoIXJlc3BvbnNlLm9rKSByZXR1cm4gc3RhdHVzKGJvZHku
ZXJyb3IgfHwgKCds4buXaSAnICsgcmVzcG9uc2Uuc3RhdHVzKSwgJ2JhZCcpOwogICAgY29uc3Qg
bGlzdCA9ICQoJ2xpc3QnKTsKICAgIGxpc3QudGV4dENvbnRlbnQgPSAnJzsKICAgIGlmICghYm9k
eS5wYWNrcy5sZW5ndGgpIGxpc3QuaW5uZXJIVE1MID0gJzx0cj48dGQgY2xhc3M9Im5vdGUiPkNo
xrBhIGPDsyBi4bqjbiBtb2QgbsOgby48L3RkPjwvdHI+JzsKICAgIGZvciAoY29uc3QgcGFjayBv
ZiBib2R5LnBhY2tzKSB7CiAgICAgIGNvbnN0IHJvdyA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQo
J3RyJyk7CiAgICAgIGNvbnN0IGluZm8gPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCd0ZCcpOwog
ICAgICBpbmZvLmlubmVySFRNTCA9ICc8Yj48L2I+PGJyPjxzcGFuIGNsYXNzPSJub3RlIj48L3Nw
YW4+JzsKICAgICAgaW5mby5xdWVyeVNlbGVjdG9yKCdiJykudGV4dENvbnRlbnQgPSBwYWNrLnRp
dGxlOwogICAgICBpbmZvLnF1ZXJ5U2VsZWN0b3IoJ3NwYW4nKS50ZXh0Q29udGVudCA9ICdtw6M6
ICcgKyBwYWNrLmlkICsgJyDCtyAnICsgbWIocGFjay5zaXplKSArICcgwrcgdOG6o2kgbMOqbiAn
ICsgbmV3IERhdGUocGFjay51cGxvYWRlZCkudG9Mb2NhbGVTdHJpbmcoKTsKICAgICAgY29uc3Qg
YWN0aW9ucyA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3RkJyk7CiAgICAgIGNvbnN0IHJlbW92
ZSA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2J1dHRvbicpOwogICAgICByZW1vdmUuY2xhc3NO
YW1lID0gJ3NlY29uZGFyeSc7CiAgICAgIHJlbW92ZS50ZXh0Q29udGVudCA9ICdYw7NhJzsKICAg
ICAgcmVtb3ZlLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAgICAgICAgaWYgKCFjb25maXJtKCdY
w7NhICInICsgcGFjay50aXRsZSArICciIGto4buPaSByZWxheT8nKSkgcmV0dXJuOwogICAgICAg
IGNvbnN0IHJlc3VsdCA9IGF3YWl0IGZldGNoKGFwaSArICcvJyArIHBhY2suaWQsIHsgbWV0aG9k
OiAnREVMRVRFJywgaGVhZGVyczogeyAneC1hZG1pbi1rZXknOiAkKCdrZXknKS52YWx1ZSB9IH0p
OwogICAgICAgIGlmIChyZXN1bHQub2spIHJlZnJlc2goKTsgZWxzZSBzdGF0dXMoJ0tow7RuZyB4
w7NhIMSRxrDhu6NjIChs4buXaSAnICsgcmVzdWx0LnN0YXR1cyArICcpLicsICdiYWQnKTsKICAg
ICAgfTsKICAgICAgYWN0aW9ucy5hcHBlbmRDaGlsZChyZW1vdmUpOwogICAgICByb3cuYXBwZW5k
KGluZm8sIGFjdGlvbnMpOwogICAgICBsaXN0LmFwcGVuZENoaWxkKHJvdyk7CiAgICB9CiAgfQog
ICQoJ3JlZnJlc2gnKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIHJlZnJlc2gpOwogICQoJ2pv
dXJuYWwnKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIGFzeW5jICgpID0+IHsKICAgIGlmICgh
JCgna2V5JykudmFsdWUpIHJldHVybiBzdGF0dXMoJ05o4bqtcCBtw6MgcXXhuqNuIHRy4buLIMSR
4buDIHhlbSBuaOG6rXQga8O9LicsICdiYWQnKTsKICAgIHJlbWVtYmVyKCk7CiAgICBjb25zdCBy
ZXNwb25zZSA9IGF3YWl0IGZldGNoKGxvY2F0aW9uLnBhdGhuYW1lLnJlcGxhY2UoL1xcLz8kLywg
Jy8nKSArICdhcGkvaGYtam91cm5hbCcsIHsgaGVhZGVyczogeyAneC1hZG1pbi1rZXknOiAkKCdr
ZXknKS52YWx1ZSB9IH0pOwogICAgY29uc3QgdGV4dCA9IGF3YWl0IHJlc3BvbnNlLnRleHQoKTsK
ICAgIGlmICghcmVzcG9uc2Uub2spIHJldHVybiBzdGF0dXMoJ0tow7RuZyB4ZW0gxJHGsOG7o2Mg
bmjhuq10IGvDvSAobOG7l2kgJyArIHJlc3BvbnNlLnN0YXR1cyArICcpLicsICdiYWQnKTsKICAg
ICQoJ2pvdXJuYWx0ZXh0JykudGV4dENvbnRlbnQgPSB0ZXh0OwogICAgJCgnam91cm5hbHRleHQn
KS5oaWRkZW4gPSBmYWxzZTsKICAgICQoJ2NvcHlqb3VybmFsJykuaGlkZGVuID0gZmFsc2U7CiAg
fSk7CiAgY29uc3QgaGZBcGkgPSBsb2NhdGlvbi5wYXRobmFtZS5yZXBsYWNlKC9cXC8/JC8sICcv
JykgKyAnYXBpL2hmLWFjY291bnRzJzsKICBsZXQgaGZBY2NvdW50cyA9IFtdOwogIGZ1bmN0aW9u
IGhmU3RhdHVzKHRleHQsIGtpbmQpIHsgJCgnaGZzdGF0dXMnKS50ZXh0Q29udGVudCA9IHRleHQ7
ICQoJ2hmc3RhdHVzJykuY2xhc3NOYW1lID0ga2luZCB8fCAnbm90ZSc7IH0KICBmdW5jdGlvbiBk
cmF3QWNjb3VudHMoKSB7CiAgICBjb25zdCBmaWx0ZXIgPSAkKCdoZmZpbHRlcicpLnZhbHVlLnRy
aW0oKS50b0xvd2VyQ2FzZSgpOwogICAgY29uc3Qgc2hvd24gPSBoZkFjY291bnRzLmZpbHRlcigo
YWNjb3VudCkgPT4gIWZpbHRlciB8fCBhY2NvdW50Lm5hbWUudG9Mb3dlckNhc2UoKS5pbmNsdWRl
cyhmaWx0ZXIpIHx8IGFjY291bnQuZW1haWwuaW5jbHVkZXMoZmlsdGVyKSk7CiAgICBjb25zdCBs
aXN0ID0gJCgnaGZsaXN0Jyk7CiAgICBsaXN0LnRleHRDb250ZW50ID0gJyc7CiAgICBpZiAoIXNo
b3duLmxlbmd0aCkgewogICAgICBsaXN0LmlubmVySFRNTCA9ICc8dHI+PHRkIGNsYXNzPSJub3Rl
Ij48L3RkPjwvdHI+JzsKICAgICAgbGlzdC5xdWVyeVNlbGVjdG9yKCd0ZCcpLnRleHRDb250ZW50
ID0gaGZBY2NvdW50cy5sZW5ndGggPyAnS2jDtG5nIGPDsyB0w6BpIGtob+G6o24gbsOgbyBraOG7
m3AuJyA6ICdDaMawYSBjw7MgdMOgaSBraG/huqNuIEhlcm8gRmlnaHRlciBuw6BvLic7CiAgICB9
CiAgICBmb3IgKGNvbnN0IGFjY291bnQgb2Ygc2hvd24uc2xpY2UoMCwgMTAwKSkgewogICAgICBj
b25zdCByb3cgPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCd0cicpOwogICAgICBjb25zdCBpbmZv
ID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVudCgndGQnKTsKICAgICAgaW5mby5pbm5lckhUTUwgPSAn
PGI+PC9iPjxicj48c3BhbiBjbGFzcz0ibm90ZSI+PC9zcGFuPic7CiAgICAgIGluZm8ucXVlcnlT
ZWxlY3RvcignYicpLnRleHRDb250ZW50ID0gYWNjb3VudC5uYW1lOwogICAgICBpbmZvLnF1ZXJ5
U2VsZWN0b3IoJ3NwYW4nKS50ZXh0Q29udGVudCA9IGFjY291bnQuZW1haWwgKyAnIMK3IG3DoyAn
ICsgYWNjb3VudC5pZAogICAgICAgICsgKGFjY291bnQuc2VlbiA/ICcgwrcgxJHEg25nIG5o4bqt
cCAnICsgbmV3IERhdGUoYWNjb3VudC5zZWVuKS50b0xvY2FsZVN0cmluZygpIDogJycpOwogICAg
ICBjb25zdCBzdGF0ZSA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3RkJyk7CiAgICAgIHN0YXRl
LnRleHRDb250ZW50ID0gYWNjb3VudC5wcmVtaXVtID8gJ1F1w6JuIGxpbWl0OiBt4bufJyA6ICdR
dcOibiBsaW1pdDoga2jDs2EnOwogICAgICBzdGF0ZS5jbGFzc05hbWUgPSBhY2NvdW50LnByZW1p
dW0gPyAnb2snIDogJ25vdGUnOwogICAgICBjb25zdCBhY3Rpb25zID0gZG9jdW1lbnQuY3JlYXRl
RWxlbWVudCgndGQnKTsKICAgICAgY29uc3QgdG9nZ2xlID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVu
dCgnYnV0dG9uJyk7CiAgICAgIHRvZ2dsZS5jbGFzc05hbWUgPSBhY2NvdW50LnByZW1pdW0gPyAn
c2Vjb25kYXJ5JyA6ICcnOwogICAgICB0b2dnbGUudGV4dENvbnRlbnQgPSBhY2NvdW50LnByZW1p
dW0gPyAnS2jDs2EgbOG6oWknIDogJ03hu58gcXXDom4gbGltaXQnOwogICAgICB0b2dnbGUub25j
bGljayA9IGFzeW5jICgpID0+IHsKICAgICAgICB0b2dnbGUuZGlzYWJsZWQgPSB0cnVlOwogICAg
ICAgIGNvbnN0IHJlc3VsdCA9IGF3YWl0IGZldGNoKGhmQXBpICsgJy8nICsgYWNjb3VudC5pZCAr
ICc/cHJlbWl1bT0nICsgKGFjY291bnQucHJlbWl1bSA/ICcwJyA6ICcxJyksCiAgICAgICAgICB7
IG1ldGhvZDogJ1BPU1QnLCBoZWFkZXJzOiB7ICd4LWFkbWluLWtleSc6ICQoJ2tleScpLnZhbHVl
IH0gfSk7CiAgICAgICAgY29uc3QgYm9keSA9IGF3YWl0IHJlc3VsdC5qc29uKCkuY2F0Y2goKCkg
PT4gKHt9KSk7CiAgICAgICAgdG9nZ2xlLmRpc2FibGVkID0gZmFsc2U7CiAgICAgICAgaWYgKCFy
ZXN1bHQub2spIHJldHVybiBoZlN0YXR1cyhib2R5LmVycm9yIHx8ICgnbOG7l2kgJyArIHJlc3Vs
dC5zdGF0dXMpLCAnYmFkJyk7CiAgICAgICAgYWNjb3VudC5wcmVtaXVtID0gYm9keS5hY2NvdW50
LnByZW1pdW07CiAgICAgICAgaGZTdGF0dXMoKGFjY291bnQucHJlbWl1bSA/ICfEkMOjIG3hu58g
cXXDom4gbGltaXQgY2hvICInIDogJ8SQw6Mga2jDs2EgcXXDom4gbGltaXQgY+G7p2EgIicpICsg
YWNjb3VudC5uYW1lCiAgICAgICAgICArICciOiBjw7MgdMOhYyBk4bulbmcgdOG7qyBs4bqnbiDE
kcSDbmcgbmjhuq1wIHNhdSAodOG6o2kgbOG6oWkgdHJhbmcgZ2FtZSBy4buTaSDEkcSDbmcgbmjh
uq1wKS4nLCAnb2snKTsKICAgICAgICBkcmF3QWNjb3VudHMoKTsKICAgICAgfTsKICAgICAgYWN0
aW9ucy5hcHBlbmRDaGlsZCh0b2dnbGUpOwogICAgICByb3cuYXBwZW5kKGluZm8sIHN0YXRlLCBh
Y3Rpb25zKTsKICAgICAgbGlzdC5hcHBlbmRDaGlsZChyb3cpOwogICAgfQogICAgaWYgKHNob3du
Lmxlbmd0aCA+IDEwMCkgewogICAgICBjb25zdCBtb3JlID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVu
dCgndHInKTsKICAgICAgbW9yZS5pbm5lckhUTUwgPSAnPHRkIGNsYXNzPSJub3RlIiBjb2xzcGFu
PSIzIj48L3RkPic7CiAgICAgIG1vcmUucXVlcnlTZWxlY3RvcigndGQnKS50ZXh0Q29udGVudCA9
ICdWw6AgJyArIChzaG93bi5sZW5ndGggLSAxMDApICsgJyB0w6BpIGtob+G6o24gbuG7r2E6IGfD
tSB0w6puIGhheSBlLW1haWwgdsOgbyDDtCB0w6xtLic7CiAgICAgIGxpc3QuYXBwZW5kQ2hpbGQo
bW9yZSk7CiAgICB9CiAgfQogICQoJ2hmYWNjb3VudHMnKS5hZGRFdmVudExpc3RlbmVyKCdjbGlj
aycsIGFzeW5jICgpID0+IHsKICAgIGlmICghJCgna2V5JykudmFsdWUpIHJldHVybiBoZlN0YXR1
cygnTmjhuq1wIG3DoyBxdeG6o24gdHLhu4sgKMO0IHRyw6puIGPDuW5nKSDEkeG7gyB4ZW0gdMOg
aSBraG/huqNuLicsICdiYWQnKTsKICAgIHJlbWVtYmVyKCk7CiAgICBjb25zdCByZXNwb25zZSA9
IGF3YWl0IGZldGNoKGhmQXBpLCB7IGhlYWRlcnM6IHsgJ3gtYWRtaW4ta2V5JzogJCgna2V5Jyku
dmFsdWUgfSB9KTsKICAgIGNvbnN0IGJvZHkgPSBhd2FpdCByZXNwb25zZS5qc29uKCkuY2F0Y2go
KCkgPT4gKHt9KSk7CiAgICBpZiAoIXJlc3BvbnNlLm9rKSByZXR1cm4gaGZTdGF0dXMoYm9keS5l
cnJvciB8fCAoJ2zhu5dpICcgKyByZXNwb25zZS5zdGF0dXMpLCAnYmFkJyk7CiAgICBoZlN0YXR1
cygnJyk7CiAgICBoZkFjY291bnRzID0gYm9keS5hY2NvdW50cyB8fCBbXTsKICAgICQoJ2hmZmls
dGVyJykuaGlkZGVuID0gZmFsc2U7CiAgICBkcmF3QWNjb3VudHMoKTsKICB9KTsKICAkKCdoZmZp
bHRlcicpLmFkZEV2ZW50TGlzdGVuZXIoJ2lucHV0JywgZHJhd0FjY291bnRzKTsKICAkKCdjb3B5
am91cm5hbCcpLmFkZEV2ZW50TGlzdGVuZXIoJ2NsaWNrJywgYXN5bmMgKCkgPT4gewogICAgdHJ5
IHsgYXdhaXQgbmF2aWdhdG9yLmNsaXBib2FyZC53cml0ZVRleHQoJCgnam91cm5hbHRleHQnKS50
ZXh0Q29udGVudCk7IHN0YXR1cygnxJDDoyBjaMOpcCBuaOG6rXQga8O9IHbDoG8gYuG7mSBuaOG7
myB04bqhbS4nLCAnb2snKTsgfQogICAgY2F0Y2ggKGVycm9yKSB7IHN0YXR1cygnS2jDtG5nIGNo
w6lwIMSRxrDhu6NjOiBjaOG7jW4gbuG7mWkgZHVuZyBi4bqxbmcgY2h14buZdCBy4buTaSBDdHJs
K0MuJywgJ2JhZCcpOyB9CiAgfSk7Cjwvc2NyaXB0Pgo8L2JvZHk+PC9odG1sPgpgOwoKbW9kdWxl
LmV4cG9ydHMgPSB7IGNyZWF0ZVBhY2tzLCByZWFkWmlwLCBhbmFseXplWmlwLCB3cml0ZVppcCwg
bW92aWVPZiwgZmxhc2hHYW1lLCBQYWNrRXJyb3IsIFBBQ0tfSUQgfTsK
LF2_PAYLOAD
}
write_hf_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLwovLyBIZXJvIEZpZ2h0ZXIgdjAuNysg
b25saW5lLCBmb3IgdGhlIGdhbWUgcGFnZSB0aGF0IHJ1bnMgaXQgaW4gUnVmZmxlIChhIEZsYXNo
IHBsYXllcikuIFRoZSBnYW1lIHdhcwovLyBtYWRlIGZvciBoZXJvZmlnaHRlci5jb20ncyBzbWFs
bCB3ZWIgc2VydmljZXMgKGFjY291bnRzOyBjbG9zZWQgdG8gbmV3IHBsYXllcnMgc2luY2UgMjAx
NikgYW5kIGZvcgovLyByb29tIHNlcnZlcnMgaXQgcmVhY2hlcyBvdmVyIFRDUC4gVGhlIHBhZ2Ug
cG9pbnRzIHRoZSBnYW1lJ3MgYWRkcmVzc2VzIGhlcmUgaW5zdGVhZCAoUnVmZmxlJ3MgVVJMCi8v
IHJld3JpdGVzIGFuZCBzb2NrZXQgcHJveHkpLCBzbyB0aGF0IGl0IHBsYXlzIHdpdGggdGhpcyBy
ZWxheSBhcyBpdCBkaWQgd2l0aCB0aG9zZToKLy8gICBHRVQgIDxyZWxheSBmb2xkZXI+L2hmL3Zl
ci50eHQgICAgICAgICAgICAgICAgICAgIHRoZSB2ZXJzaW9uIGNoZWNrICh0aGlzIHZlcnNpb24g
aXMgdGhlIG5ld2VzdCkKLy8gICBHRVQgIDxyZWxheSBmb2xkZXI+L2hmL3MvdjAuNy9sb2dpbi5w
aHA/ZW09JnB3PSAgIGxvZyBpbjsgYW4gZS1tYWlsIGFkZHJlc3Mgbm90IHNlZW4gYmVmb3JlIGlz
IGEgbmV3IGFjY291bnQKLy8gICBHRVQgIDxyZWxheSBmb2xkZXI+L2hmL3MvdjAuNy9sdS5waHA/
Li4uICAgICAgICAgIHRoZSBleHBlcmllbmNlIHRoZSBhY2NvdW50J3MgY2hhcmFjdGVycyBnYWlu
ZWQKLy8gICBHRVQgIDxyZWxheSBmb2xkZXI+L2hmL3MvY2FwLnBocCwgcmVnLnBocCwgbmFtZWNo
Z19sZWZ0LnBocCwgbmFtZWNoZy5waHAsIHB3ZGNoZy5waHAsIHB3ZHJldC5waHAKLy8gICBHRVQg
IDxyZWxheSBmb2xkZXI+L2hmL3MvcHJlbWl1bT8uLi4gICAgICAgICAgICAgIHRoZSBnYW1lJ3Mg
InVubG9jayB0aGUgcHJlbWl1bSBjaGFyYWN0ZXJzIiBsaW5rOiBhIHBhZ2UKLy8gICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgc2F5aW5nIHRoZXJlIGlz
IG5vdGhpbmcgdG8gYnV5IGhlcmUKLy8gICBHRVQgIDxyZWxheSBmb2xkZXI+L2hmL2hmL3JsZy5w
aHAgICAgICAgICAgICAgICAgIHRoZSByb29tIGxpc3Q6IHRoaXMgcmVsYXkncyByb29tcwovLyAg
IEdFVCAgPHJlbGF5IGZvbGRlcj4vaGYvcm9vbXMuanNvbiAgICAgICAgICAgICAgICAgdGhlIHJv
b21zIGZvciB0aGUgcGFnZSAoaXRzIHNvY2tldCBwcm94eSBzZXR0aW5ncykKLy8gICBXZWJTb2Nr
ZXQgPHJlbGF5IHBhdGg+P2dhbWU9aGYmcm9vbT08bj4mYnVpbGQ9PGI+IHJvb20gbiAoaGYtcm9v
bS5qcyk7IGI6IHRoZSBwYWdlJ3MgbW92aWUgYW5kIFJ1ZmZsZSwgd2hpY2gKLy8gICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgbXVzdCBiZSB0aGUgc2Ft
ZSBmb3IgZXZlcnkgZ2FtZSBpbiBhIHJvb207ICZkaXJlY3Q9MTogdGhlCi8vICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBhZ2UgYWxzbyBwYXNzZXMg
ZnJhbWVzIHRvIHRoZSBvdGhlcnMgZGlyZWN0bHkgKFdlYlJUQywKLy8gICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgZGlzdC9wYWdlcy9oZi1kaXJlY3Qu
anMpLCBzZXQgdXAgd2l0aCB0ZXh0IG1lc3NhZ2VzIGhlcmUKLy8gQWNjb3VudHMgKG5hbWUsIGEg
aGFzaCBvZiB0aGUgcGFzc3dvcmQsIGVhY2ggY2hhcmFjdGVyJ3MgbGV2ZWwgYW5kIGV4cGVyaWVu
Y2UsIHN0b3J5IHByb2dyZXNzKQovLyBhcmUga2VwdCBpbiA8UEFDS1NfRElSPi9oZi9hY2NvdW50
cy5qc29uIChvciBIRl9ESVIpLiBFdmVyeSBzdG9yeSBpcyBvcGVuLCBhbmQgZXZlcnkgY2hhcmFj
dGVyIGEgcGxheWVyCi8vIG1heSBoYXZlIGlzIGF0IGxldmVsIDE2IGZyb20gdGhlIHN0YXJ0OyB0
aGUgcHJlbWl1bSBjaGFyYWN0ZXJzIChhbmQgWWFnYSwgd2hvbSB0aGUgZ2FtZSBrZWVwcyBmb3IK
Ly8gaXRzZWxmKSBzdGF5IGxvY2tlZCBmb3IgcGxheWVycywgYnV0IGZvciB0aGUgYWNjb3VudHMg
dGhlIHJlbGF5J3Mgb3duZXIgb3BlbnMgdGhlbSB0byAocHJlbWl1bTogdHJ1ZSwKLy8gc2V0IG9u
IHRoZSBwYWdlIGF0IC9hZG1pbiwgcGFja3MuanMpOiB0aG9zZSBnZXQgdGhlbSBhdCBsZXZlbCAx
NiB0b28uIENvbXB1dGVyIHBsYXllcnMgZ2V0IGFueSBvZiB0aGVtCi8vIChoZi1yb29tLmpzKS4K
J3VzZSBzdHJpY3QnOwoKY29uc3QgY3J5cHRvID0gcmVxdWlyZSgnbm9kZTpjcnlwdG8nKTsKY29u
c3QgZnMgPSByZXF1aXJlKCdub2RlOmZzJyk7CmNvbnN0IHBhdGggPSByZXF1aXJlKCdub2RlOnBh
dGgnKTsKY29uc3QgeyBIZlJvb20sIEhmQ29ubmVjdGlvbiwgQ0hBUkFDVEVSUyB9ID0gcmVxdWly
ZSgnLi9oZi1yb29tLmpzJyk7Cgpjb25zdCBTVE9SSUVTID0gNjsgLy8gR2xvYmFsLnN0b3J5Q2hv
c2VuX21heDogdGhlIGxhc3Qgc3RvcnkgZXBpc29kZQpjb25zdCBNQVhfRVhQRVJJRU5DRSA9IDE2
OTk5OyAvLyBsZXZlbCAxNiAodGhlIGdhbWUncyBoaWdoZXN0OyBtb3JlIGlzIHRha2VuIGZvciBh
IGNoZWF0KSwgOTk5IGV4cGVyaWVuY2UKY29uc3QgU1RBUlRfRVhQRVJJRU5DRSA9IDE2MDAwOyAv
LyBsZXZlbCAxNjogbm9ib2R5IGhhcyB0byBwbGF5IGZvciBsZXZlbHMKLy8gVGhlIGFjY291bnQn
cyB2YWx1ZXMgKGMxLi5jMzAsIG9uZSBwZXIgY2hhcmFjdGVyLCBDSEFSQUNURVJTJyBvcmRlcikg
dGhlIGdhbWUgZ2V0cyBubyBjaGFyYWN0ZXIgZm9yOgovLyB0aGUgcHJlbWl1bSBvbmVzIChsZW8s
IGVhc29uIGFuZCB3aXRoIGl0IGVhc29uMCwgaWN6enksIGhlYXRlciwgcmF5ZSwgbGl2ZXJtb3Jl
KSwgd2hpY2ggYXJlIHRvbyBzdHJvbmcKLy8gZm9yIHBsYXllcnMsIGFuZCB5YWdhICgidW5hdmFp
bGFibGUiKS4gQSB2YWx1ZSBvZiAwIGtlZXBzIGEgY2hhcmFjdGVyIGxvY2tlZDsgYSBub24tcHJl
bWl1bSBhY2NvdW50Ci8vIChzdGF0dXNDb2RlIGJlbG93KSBrZWVwcyB0aGUgcHJlbWl1bSBvbmVz
IGxvY2tlZCB3aGF0ZXZlciB0aGVpciB2YWx1ZS4KY29uc3QgTE9DS0VEID0gbmV3IFNldChbNSwg
NywgOCwgMTQsIDE1LCAxNiwgMThdKTsKY29uc3QgWUFHQSA9IDg7IC8vIGxvY2tlZCBmb3IgZXZl
cnkgYWNjb3VudDogdGhlIGdhbWUgaXRzZWxmIGxldHMgbm9ib2R5IHBsYXkgaGltIChpdHMgc3Rh
dGUgImYiKQpjb25zdCBQTEFZQUJMRSA9IDE5OyAvLyBjMS4uYzE5IGFyZSBjaGFyYWN0ZXJzOyBj
MjAuLmMzMCBhcmUgbm90IHVzZWQKLy8gVGhlIHZhbHVlcyBhbiBhY2NvdW50IGhhczogdGhlIHBs
YXlhYmxlIGNoYXJhY3RlcnMgYXQgbGV2ZWwgMTYgYXQgbGVhc3QsIHRoZSBsb2NrZWQgb25lcyBh
dCAwIC0gZm9yIGFuIGFjY291bnQKLy8gb3BlbmVkIHRvIHRoZSBwcmVtaXVtIGNoYXJhY3RlcnMg
KHByZW1pdW0pLCB0aG9zZSBhdCBsZXZlbCAxNiBhdCBsZWFzdCBhcyB3ZWxsLCBZYWdhIHN0aWxs
IGF0IDAuCmZ1bmN0aW9uIHNldHRsZWRWYWx1ZXModmFsdWVzLCBwcmVtaXVtID0gZmFsc2UpIHsK
ICByZXR1cm4gQXJyYXkuZnJvbSh7IGxlbmd0aDogMzAgfSwgKF8sIGspID0+IHsKICAgIGlmIChr
ID49IFBMQVlBQkxFKSByZXR1cm4gTnVtYmVyKHZhbHVlcyAmJiB2YWx1ZXNba10pIHx8IDA7CiAg
ICBpZiAoTE9DS0VELmhhcyhrKSAmJiAoIXByZW1pdW0gfHwgayA9PT0gWUFHQSkpIHJldHVybiAw
OwogICAgcmV0dXJuIE1hdGgubWluKE1BWF9FWFBFUklFTkNFLCBNYXRoLm1heChTVEFSVF9FWFBF
UklFTkNFLCBOdW1iZXIodmFsdWVzICYmIHZhbHVlc1trXSkgfHwgMCkpOwogIH0pOwp9CgovLyBU
aGUgZ2FtZSBjaGVja3MgbG9naW4gYW5zd2VycyB3aXRoIGEgY29kZSBvdmVyIHRoZSBudW1iZXJz
IGluIHRoZW0gKEdsb2JhbC5Mb2dpblN0YXR1c01lc3NhZ2UpOgovLyB3aXRoIG4gPSB2WzhdLCBt
ID0gdls5KzJuLi4rN10gYW5kIHggPSB2WzE2KzJuLi4rN10sICg5OTk5OTk4IC0geCAtIG0pIC8g
MyBtdXN0IGJlIHRoZSBzdW0gYmVsb3cKLy8gKG9yIHRoYXQgcGx1cyBpZCUxMyArIGlkJTYxICsg
aWQlMTA3LCBmb3IgYSBwcmVtaXVtIGFjY291bnQ6IGV2ZXJ5IGNoYXJhY3RlciwgYWxzbyB0aGUg
cHJlbWl1bSBvbmVzKS4KZnVuY3Rpb24gc3RhdHVzQ29kZSh2YWx1ZXMsIGlkLCBhY2N0eXBlLCBz
dGFnZSwgc2Vzc2lvbiwgcHJlbWl1bSkgewogIGNvbnN0IHN1bSA9ICh2YWx1ZXMucmVkdWNlKChh
LCBiKSA9PiBhICsgYiwgMCkgKyBpZCArIGFjY3R5cGUgKyBzdGFnZSArIHNlc3Npb24gJSAxMDAw
MDAwKSAlIDEwMDAwMDAgKyAxMDAwMDAwOwogIHJldHVybiBlbmNvZGVOdW1iZXIoc3VtICsgKHBy
ZW1pdW0gPyBpZCAlIDEzICsgaWQgJSA2MSArIGlkICUgMTA3IDogMCkpOwp9CgovLyBBIG51bWJl
ciB0aGUgZ2FtZSByZWFkcyBiYWNrIGFzICg5OTk5OTk4IC0geCAtIG0pIC8gMyBmcm9tIHRoZSAy
NS1kaWdpdCBmb3JtIGFib3ZlIChhbmQgY2FwdGNoYQovLyBjb2RlcyBhcyB0aGF0IG1vZHVsbyAx
MDAwMDAwKTogcmFuZG9tIGRpZ2l0cyBhcm91bmQgaXQsIGFzIGhlcm9maWdodGVyLmNvbSBzZW50
LgpmdW5jdGlvbiBlbmNvZGVOdW1iZXIobnVtYmVyKSB7CiAgY29uc3QgZGlnaXQgPSAoKSA9PiBT
dHJpbmcoY3J5cHRvLnJhbmRvbUludCgxMCkpOwogIGNvbnN0IG4gPSBjcnlwdG8ucmFuZG9tSW50
KDEwKTsKICBjb25zdCBtID0gY3J5cHRvLnJhbmRvbUludCgxMDAwMDAwLCAyMDAwMDAwKTsKICBj
b25zdCB4ID0gOTk5OTk5OCAtIDMgKiBudW1iZXIgLSBtOwogIGxldCB0ZXh0ID0gJyc7CiAgZm9y
IChsZXQgayA9IDA7IGsgPCA4OyBrICs9IDEpIHRleHQgKz0gZGlnaXQoKTsKICB0ZXh0ICs9IFN0
cmluZyhuKTsKICBmb3IgKGxldCBrID0gMDsgayA8IG4gKiAyOyBrICs9IDEpIHRleHQgKz0gZGln
aXQoKTsKICB0ZXh0ICs9IFN0cmluZyhtKS5wYWRTdGFydCg3LCAnMCcpICsgU3RyaW5nKHgpLnBh
ZFN0YXJ0KDcsICcwJyk7CiAgZm9yIChsZXQgayA9IDA7IGsgPCAxOCAtIG4gKiAyOyBrICs9IDEp
IHRleHQgKz0gZGlnaXQoKTsKICByZXR1cm4gdGV4dDsKfQoKLy8gV2hhdCB0aGUgZ2FtZSdzIHBy
ZW1pdW0gb2ZmZXIgKGl0IHNob3dzIG9uZSBieSB0aGUgbG9ja2VkIGNoYXJhY3RlcnMpIG9wZW5z
IGluIGEgbmV3IHRhYi4KY29uc3QgUFJFTUlVTV9QQUdFID0gYDwhZG9jdHlwZSBodG1sPgo8aHRt
bCBsYW5nPSJ2aSI+PGhlYWQ+PG1ldGEgY2hhcnNldD0idXRmLTgiPjxtZXRhIG5hbWU9InZpZXdw
b3J0IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lkdGgsIGluaXRpYWwtc2NhbGU9MSI+Cjx0aXRs
ZT5IZXJvIEZpZ2h0ZXI6IFByZW1pdW08L3RpdGxlPgo8c3R5bGU+Ym9keXtmb250OjE3cHgvMS41
NSBzeXN0ZW0tdWksc2Fucy1zZXJpZjttYXgtd2lkdGg6MzZyZW07bWFyZ2luOjNyZW0gYXV0bztw
YWRkaW5nOjAgMTZweDtjb2xvcjojMWQxZDFkO2JhY2tncm91bmQ6I2Y3ZjdmNX0KaDF7Zm9udC1z
aXplOjEuMzVyZW19LmVue2NvbG9yOiM2YTZhNmE7Zm9udC1zaXplOi45NXJlbX0KQG1lZGlhIChw
cmVmZXJzLWNvbG9yLXNjaGVtZTpkYXJrKXtib2R5e2NvbG9yOiNlY2VjZWM7YmFja2dyb3VuZDoj
MWExYTFhfS5lbntjb2xvcjojYTBhMGEwfX08L3N0eWxlPjwvaGVhZD4KPGJvZHk+PGgxPktow7Ru
ZyBj4bqnbiBtdWEgZ8OsIGPhuqM8L2gxPgo8cD5UcsOqbiBtw6F5IGNo4bunIG7DoHksIGPDoWMg
bmjDom4gduG6rXQgUHJlbWl1bSAoTGVvLCBFYXNvbiwgSWN6enksIEhlYXRlciwgUmF5ZSwgTGl2
ZXJtb3JlKSBi4buLIGtow7NhIHbhu5tpIG5nxrDhu51pIGNoxqFpIHbDrCBxdcOhCm3huqFuaDsg
bcOheSAoQ29tIFBsYXllcikgduG6q24gZMO5bmcgxJHGsOG7o2MuIE3hu41pIG5ow6JuIHbhuq10
IGtow6FjIMSR4buBdSDEkcOjIOG7nyBMZXZlbCAxNi48L3A+CjxwPsSQw7NuZyB0cmFuZyBuw6B5
IHbDoCBxdWF5IGzhuqFpIGdhbWUuPC9wPgo8cCBjbGFzcz0iZW4iIGxhbmc9ImVuIj5Ob3RoaW5n
IHRvIGJ1eSBoZXJlOiBvbiB0aGlzIHNlcnZlciB0aGUgcHJlbWl1bSBjaGFyYWN0ZXJzIGFyZSBs
b2NrZWQgZm9yIHBsYXllcnMgKHRoZXkgYXJlIHRvbwpzdHJvbmcpLCBhbmQgY29tcHV0ZXIgcGxh
eWVycyBtYXkgc3RpbGwgaGF2ZSB0aGVtLiBFdmVyeSBvdGhlciBjaGFyYWN0ZXIgaXMgYXQgbGV2
ZWwgMTYuIENsb3NlIHRoaXMgcGFnZSBhbmQgZ28gYmFjawp0byB0aGUgZ2FtZS48L3A+CjwvYm9k
eT48L2h0bWw+CmA7CgpmdW5jdGlvbiB4bWxUZXh0KHZhbHVlKSB7CiAgcmV0dXJuIFN0cmluZyh2
YWx1ZSkucmVwbGFjZSgvWzw+Jl0vZywgKGMpID0+ICh7ICc8JzogJyZsdDsnLCAnPic6ICcmZ3Q7
JywgJyYnOiAnJmFtcDsnIH1bY10pKTsKfQoKLy8gQSBkaXNwbGF5IG5hbWU6IHdoYXQgdGhlIGdh
bWUgYWxsb3dzIGluIG9uZSAobm8gWyBvciBdLCB3aGljaCBpdCB1c2VzIGl0c2VsZiksIGF0IG1v
c3QgMjAgY2hhcmFjdGVycy4KZnVuY3Rpb24gY2xlYW5OYW1lKHZhbHVlKSB7CiAgcmV0dXJuIFN0
cmluZyh2YWx1ZSB8fCAnJykucmVwbGFjZSgvW1tcXTw+JiJcdTAwMDAtXHUwMDFmXS9nLCAnJyku
dHJpbSgpLnNsaWNlKDAsIDIwKTsKfQoKZnVuY3Rpb24gaGFzaFBhc3N3b3JkKHBhc3N3b3JkLCBz
YWx0KSB7CiAgcmV0dXJuIGNyeXB0by5zY3J5cHRTeW5jKFN0cmluZyhwYXNzd29yZCksIHNhbHQs
IDMyKS50b1N0cmluZygnaGV4Jyk7Cn0KCmZ1bmN0aW9uIGNyZWF0ZUFjY291bnRzKGZpbGUsIGxv
ZykgewogIGxldCBhY2NvdW50cyA9IHt9OwogIGxldCBuZXh0SWQgPSAxMDAxOyAvLyBpZHMgdXAg
dG8gMjAgb3BlbiB0aGUgZ2FtZSdzIGRldmVsb3BlciBrZXlzCiAgbGV0IHNhdmVUaW1lciA9IG51
bGw7CiAgaWYgKGZpbGUpIHsKICAgIHRyeSB7CiAgICAgIGNvbnN0IHNhdmVkID0gSlNPTi5wYXJz
ZShmcy5yZWFkRmlsZVN5bmMoZmlsZSwgJ3V0ZjgnKSk7CiAgICAgIGFjY291bnRzID0gc2F2ZWQu
YWNjb3VudHMgfHwge307CiAgICAgIG5leHRJZCA9IE1hdGgubWF4KG5leHRJZCwgTnVtYmVyKHNh
dmVkLm5leHRJZCkgfHwgMCk7CiAgICB9IGNhdGNoIChlcnJvcikgewogICAgICBpZiAoZXJyb3Iu
Y29kZSAhPT0gJ0VOT0VOVCcpIGxvZyhgaGYgYWNjb3VudHM6IGNvdWxkIG5vdCByZWFkICR7Zmls
ZX06ICR7ZXJyb3IubWVzc2FnZX1gKTsKICAgIH0KICB9CiAgY29uc3Qgc2F2ZSA9ICgpID0+IHsK
ICAgIGlmICghZmlsZSB8fCBzYXZlVGltZXIpIHJldHVybjsKICAgIHNhdmVUaW1lciA9IHNldFRp
bWVvdXQoKCkgPT4gewogICAgICBzYXZlVGltZXIgPSBudWxsOwogICAgICB0cnkgewogICAgICAg
IGZzLm1rZGlyU3luYyhwYXRoLmRpcm5hbWUoZmlsZSksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOwog
ICAgICAgIGNvbnN0IHRlbXBvcmFyeSA9IGAke2ZpbGV9LiR7cHJvY2Vzcy5waWR9LnRtcGA7CiAg
ICAgICAgZnMud3JpdGVGaWxlU3luYyh0ZW1wb3JhcnksIEpTT04uc3RyaW5naWZ5KHsgdmVyc2lv
bjogMSwgbmV4dElkLCBhY2NvdW50cyB9LCBudWxsLCAxKSk7CiAgICAgICAgZnMucmVuYW1lU3lu
Yyh0ZW1wb3JhcnksIGZpbGUpOwogICAgICB9IGNhdGNoIChlcnJvcikgewogICAgICAgIGxvZyhg
aGYgYWNjb3VudHM6IGNvdWxkIG5vdCBzYXZlOiAke2Vycm9yLm1lc3NhZ2V9YCk7CiAgICAgIH0K
ICAgIH0sIDUwMCk7CiAgICBpZiAoc2F2ZVRpbWVyLnVucmVmKSBzYXZlVGltZXIudW5yZWYoKTsK
ICB9OwogIHJldHVybiB7CiAgICBnZXQoZW1haWwpIHsgcmV0dXJuIGFjY291bnRzW2VtYWlsXSB8
fCBudWxsOyB9LAogICAgYnlJZChpZCkgeyByZXR1cm4gT2JqZWN0LnZhbHVlcyhhY2NvdW50cyku
ZmluZCgoYWNjb3VudCkgPT4gU3RyaW5nKGFjY291bnQuaWQpID09PSBTdHJpbmcoaWQpKSB8fCBu
dWxsOyB9LAogICAgYnlOYW1lKG5hbWUpIHsgcmV0dXJuIE9iamVjdC52YWx1ZXMoYWNjb3VudHMp
LmZpbmQoKGFjY291bnQpID0+IGFjY291bnQubmFtZS50b0xvd2VyQ2FzZSgpID09PSBuYW1lLnRv
TG93ZXJDYXNlKCkpIHx8IG51bGw7IH0sCiAgICBjcmVhdGUoZW1haWwsIHBhc3N3b3JkLCBuYW1l
LCBjYykgewogICAgICBjb25zdCBzYWx0ID0gY3J5cHRvLnJhbmRvbUJ5dGVzKDEyKS50b1N0cmlu
ZygnaGV4Jyk7CiAgICAgIGxldCB1bmlxdWUgPSBuYW1lIHx8ICdQbGF5ZXInOwogICAgICBmb3Ig
KGxldCBrID0gMjsgdGhpcy5ieU5hbWUodW5pcXVlKTsgayArPSAxKSB1bmlxdWUgPSBgJHtuYW1l
LnNsaWNlKDAsIDE3KX0ke2t9YDsKICAgICAgY29uc3QgYWNjb3VudCA9IHsKICAgICAgICBpZDog
bmV4dElkKyssIG5hbWU6IHVuaXF1ZSwgY2M6IGNjIHx8ICdWTicsIHNhbHQsIGhhc2g6IGhhc2hQ
YXNzd29yZChwYXNzd29yZCwgc2FsdCksCiAgICAgICAgc2Vzc2lvbjogY3J5cHRvLnJhbmRvbUlu
dCgxMDAwMDAsIDEwMDAwMDAwMDApLCB2YWx1ZXM6IHNldHRsZWRWYWx1ZXMobnVsbCksCiAgICAg
ICAgc3RhZ2U6IFNUT1JJRVMsIG5hbWVDaGFuZ2VzOiA5LCBjcmVhdGVkOiBuZXcgRGF0ZSgpLnRv
SVNPU3RyaW5nKCksIC8vIChuYW1lIGNoYW5nZXMgYXJlIG5vdCBjb3VudGVkIGRvd24pCiAgICAg
IH07CiAgICAgIGFjY291bnRzW2VtYWlsXSA9IGFjY291bnQ7CiAgICAgIHNhdmUoKTsKICAgICAg
cmV0dXJuIGFjY291bnQ7CiAgICB9LAogICAgLy8gRm9yIHRoZSBwYWdlIGF0IC9hZG1pbjogZXZl
cnkgYWNjb3VudCAoaXRzIGUtbWFpbCBhZGRyZXNzLCBuYW1lLCBpZCwgd2hldGhlciBpdCBoYXMg
dGhlIHByZW1pdW0gY2hhcmFjdGVycykuCiAgICBsaXN0KCkgewogICAgICByZXR1cm4gT2JqZWN0
LmVudHJpZXMoYWNjb3VudHMpLm1hcCgoW2VtYWlsLCBhY2NvdW50XSkgPT4gKHsKICAgICAgICBp
ZDogYWNjb3VudC5pZCwgbmFtZTogYWNjb3VudC5uYW1lLCBlbWFpbCwgcHJlbWl1bTogYWNjb3Vu
dC5wcmVtaXVtID09PSB0cnVlLAogICAgICAgIGNyZWF0ZWQ6IGFjY291bnQuY3JlYXRlZCB8fCAn
Jywgc2VlbjogYWNjb3VudC5zZWVuIHx8ICcnLAogICAgICB9KSkuc29ydCgoYSwgYikgPT4gYS5u
YW1lLmxvY2FsZUNvbXBhcmUoYi5uYW1lKSk7CiAgICB9LAogICAgLy8gT3BlbnMgdGhlIHByZW1p
dW0gY2hhcmFjdGVycyB0byBhbiBhY2NvdW50IChvciBsb2NrcyB0aGVtIGFnYWluKSwgZnJvbSBp
dHMgbmV4dCBsb2dpbi4KICAgIHNldFByZW1pdW0oaWQsIG9uKSB7CiAgICAgIGNvbnN0IGZvdW5k
ID0gT2JqZWN0LmVudHJpZXMoYWNjb3VudHMpLmZpbmQoKFssIGFjY291bnRdKSA9PiBTdHJpbmco
YWNjb3VudC5pZCkgPT09IFN0cmluZyhpZCkpOwogICAgICBpZiAoIWZvdW5kKSByZXR1cm4gbnVs
bDsKICAgICAgY29uc3QgW2VtYWlsLCBhY2NvdW50XSA9IGZvdW5kOwogICAgICBpZiAob24pIGFj
Y291bnQucHJlbWl1bSA9IHRydWU7CiAgICAgIGVsc2UgZGVsZXRlIGFjY291bnQucHJlbWl1bTsK
ICAgICAgYWNjb3VudC52YWx1ZXMgPSBzZXR0bGVkVmFsdWVzKGFjY291bnQudmFsdWVzLCBvbik7
CiAgICAgIHNhdmUoKTsKICAgICAgcmV0dXJuIHsgaWQ6IGFjY291bnQuaWQsIG5hbWU6IGFjY291
bnQubmFtZSwgZW1haWwsIHByZW1pdW06IG9uIH07CiAgICB9LAogICAgY2hlY2tQYXNzd29yZChh
Y2NvdW50LCBwYXNzd29yZCkgewogICAgICBjb25zdCBleHBlY3RlZCA9IEJ1ZmZlci5mcm9tKGFj
Y291bnQuaGFzaCwgJ2hleCcpOwogICAgICBjb25zdCBnaXZlbiA9IEJ1ZmZlci5mcm9tKGhhc2hQ
YXNzd29yZChwYXNzd29yZCwgYWNjb3VudC5zYWx0KSwgJ2hleCcpOwogICAgICByZXR1cm4gZXhw
ZWN0ZWQubGVuZ3RoID09PSBnaXZlbi5sZW5ndGggJiYgY3J5cHRvLnRpbWluZ1NhZmVFcXVhbChl
eHBlY3RlZCwgZ2l2ZW4pOwogICAgfSwKICAgIHNldFBhc3N3b3JkKGFjY291bnQsIHBhc3N3b3Jk
KSB7CiAgICAgIGFjY291bnQuc2FsdCA9IGNyeXB0by5yYW5kb21CeXRlcygxMikudG9TdHJpbmco
J2hleCcpOwogICAgICBhY2NvdW50Lmhhc2ggPSBoYXNoUGFzc3dvcmQocGFzc3dvcmQsIGFjY291
bnQuc2FsdCk7CiAgICAgIHNhdmUoKTsKICAgIH0sCiAgICBzYXZlLAogICAgZmx1c2goKSB7CiAg
ICAgIGlmICghc2F2ZVRpbWVyKSByZXR1cm47CiAgICAgIGNsZWFyVGltZW91dChzYXZlVGltZXIp
OwogICAgICBzYXZlVGltZXIgPSBudWxsOwogICAgICB0cnkgewogICAgICAgIGZzLm1rZGlyU3lu
YyhwYXRoLmRpcm5hbWUoZmlsZSksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOwogICAgICAgIGZzLndy
aXRlRmlsZVN5bmMoZmlsZSwgSlNPTi5zdHJpbmdpZnkoeyB2ZXJzaW9uOiAxLCBuZXh0SWQsIGFj
Y291bnRzIH0sIG51bGwsIDEpKTsKICAgICAgfSBjYXRjaCAoZXJyb3IpIHsKICAgICAgICBsb2co
YGhmIGFjY291bnRzOiBjb3VsZCBub3Qgc2F2ZTogJHtlcnJvci5tZXNzYWdlfWApOwogICAgICB9
CiAgICB9LAogIH07Cn0KCmZ1bmN0aW9uIGNyZWF0ZUhmKGNvbmZpZywgeyBsb2csIGNsaWVudEFk
ZHJlc3MsIGFsbG93T3JpZ2luLCBidWRnZXQgfSkgewogIGNvbnN0IGZvbGRlciA9IGNvbmZpZy5o
ZkRpciB8fCAoY29uZmlnLnBhY2tzRGlyID8gcGF0aC5qb2luKGNvbmZpZy5wYWNrc0RpciwgJ2hm
JykgOiAnJyk7CiAgY29uc3QgYWNjb3VudHMgPSBjcmVhdGVBY2NvdW50cyhmb2xkZXIgJiYgcGF0
aC5qb2luKGZvbGRlciwgJ2FjY291bnRzLmpzb24nKSwgbG9nKTsKICBjb25zdCByb29tQ291bnQg
PSBNYXRoLm1heCgxLCBNYXRoLm1pbigyMCwgTWF0aC5yb3VuZChjb25maWcuaGZSb29tcyB8fCA0
KSkpOwogIGNvbnN0IHJvb21zID0gW107CiAgZm9yIChsZXQgbnVtYmVyID0gMTsgbnVtYmVyIDw9
IHJvb21Db3VudDsgbnVtYmVyICs9IDEpIHsKICAgIHJvb21zLnB1c2gobmV3IEhmUm9vbSh7IG51
bWJlciwgbmFtZTogYFBob25nICR7bnVtYmVyfWAsIGRlc2NyaXB0aW9uOiBjb25maWcuaGZSb29t
RGVzY3JpcHRpb24gfHwgJ09wZW5MRjIgcmVsYXknLCBsb2cgfSkpOwogIH0KICBjb25zdCBjYXB0
Y2hhcyA9IG5ldyBNYXAoKTsgLy8gY2xpZW50IGtleSAtPiB7IGNvZGUsIHVudGlsIH0KICBjb25z
dCB0cmllcyA9IG5ldyBNYXAoKTsgLy8gY2xpZW50IGFkZHJlc3MgLT4geyBjb3VudCwgdW50aWwg
fTogZmFpbGVkIHBhc3N3b3JkcyBhbmQgY29kZXMKICBjb25zdCBjcmVhdGlvbnMgPSBuZXcgTWFw
KCk7IC8vIGNsaWVudCBhZGRyZXNzIC0+IHsgY291bnQsIHVudGlsIH06IG5ldyBhY2NvdW50cwog
IGNvbnN0IG1heUNyZWF0ZSA9IChhZGRyZXNzKSA9PiB7CiAgICBjb25zdCBub3cgPSBEYXRlLm5v
dygpOwogICAgbGV0IGVudHJ5ID0gY3JlYXRpb25zLmdldChhZGRyZXNzKTsKICAgIGlmICghZW50
cnkgfHwgZW50cnkudW50aWwgPD0gbm93KSB7CiAgICAgIGVudHJ5ID0geyBjb3VudDogMCwgdW50
aWw6IG5vdyArIDM2MDAwMDAgfTsKICAgICAgY3JlYXRpb25zLnNldChhZGRyZXNzLCBlbnRyeSk7
CiAgICB9CiAgICBpZiAoZW50cnkuY291bnQgPj0gMjApIHJldHVybiBmYWxzZTsKICAgIGVudHJ5
LmNvdW50ICs9IDE7CiAgICByZXR1cm4gdHJ1ZTsKICB9OwogIGNvbnN0IExJTUlUID0gJzxlbj5U
b28gbWFueSBuZXcgYWNjb3VudHMgZnJvbSB5b3VyIG5ldHdvcms6IHRyeSBhZ2FpbiBpbiBhbiBo
b3VyLjwvZW4+PGI1PlRvbyBtYW55IG5ldyBhY2NvdW50cyBmcm9tIHlvdXIgbmV0d29yazogdHJ5
IGFnYWluIGluIGFuIGhvdXIuPC9iNT4nOwoKICBmdW5jdGlvbiBsb2dpblhtbChhY2NvdW50LCBy
b290ID0gJ2xvZ2luJykgewogICAgY29uc3QgdmFsdWVzID0gYWNjb3VudC52YWx1ZXM7CiAgICBj
b25zdCBmaWVsZHMgPSB2YWx1ZXMubWFwKCh2YWx1ZSwgaW5kZXgpID0+IGA8YyR7aW5kZXggKyAx
fT4ke3ZhbHVlfTwvYyR7aW5kZXggKyAxfT5gKS5qb2luKCcnKTsKICAgIGNvbnN0IGNvZGUgPSBz
dGF0dXNDb2RlKHZhbHVlcywgYWNjb3VudC5pZCwgMCwgYWNjb3VudC5zdGFnZSwgYWNjb3VudC5z
ZXNzaW9uLCBhY2NvdW50LnByZW1pdW0gPT09IHRydWUpOwogICAgcmV0dXJuIGA8JHtyb290fT4k
e2ZpZWxkc308aT4ke2FjY291bnQuaWR9PC9pPjxuPiR7eG1sVGV4dChhY2NvdW50Lm5hbWUpfTwv
bj48Y2M+JHt4bWxUZXh0KGFjY291bnQuY2MpfTwvY2M+YAogICAgICArIGA8cz4ke2FjY291bnQu
c2Vzc2lvbn08L3M+PGFjY3R5cGU+MDwvYWNjdHlwZT48c3RhZ2U+JHthY2NvdW50LnN0YWdlfTwv
c3RhZ2U+PHY+JHtjb2RlfTwvdj48LyR7cm9vdH0+YDsKICB9CgogIGNvbnN0IHBydW5lID0gKCkg
PT4gewogICAgY29uc3Qgbm93ID0gRGF0ZS5ub3coKTsKICAgIGZvciAoY29uc3QgbWFwIG9mIFt0
cmllcywgY3JlYXRpb25zXSkgZm9yIChjb25zdCBba2V5LCBlbnRyeV0gb2YgbWFwKSBpZiAoZW50
cnkudW50aWwgPD0gbm93KSBtYXAuZGVsZXRlKGtleSk7CiAgICBmb3IgKGNvbnN0IFtrZXksIGVu
dHJ5XSBvZiBjYXB0Y2hhcykgaWYgKGVudHJ5LnVudGlsIDw9IG5vdykgY2FwdGNoYXMuZGVsZXRl
KGtleSk7CiAgfTsKICBjb25zdCBwcnVuZVRpbWVyID0gc2V0SW50ZXJ2YWwocHJ1bmUsIDYwMDAw
MCk7CiAgaWYgKHBydW5lVGltZXIudW5yZWYpIHBydW5lVGltZXIudW5yZWYoKTsKCiAgZnVuY3Rp
b24gdG9vTWFueVRyaWVzKGFkZHJlc3MpIHsKICAgIGNvbnN0IG5vdyA9IERhdGUubm93KCk7CiAg
ICBjb25zdCBlbnRyeSA9IHRyaWVzLmdldChhZGRyZXNzKTsKICAgIHJldHVybiBCb29sZWFuKGVu
dHJ5ICYmIGVudHJ5LnVudGlsID4gbm93ICYmIGVudHJ5LmNvdW50ID49IDMwKTsKICB9CiAgZnVu
Y3Rpb24gZmFpbGVkVHJ5KGFkZHJlc3MpIHsKICAgIGNvbnN0IG5vdyA9IERhdGUubm93KCk7CiAg
ICBsZXQgZW50cnkgPSB0cmllcy5nZXQoYWRkcmVzcyk7CiAgICBpZiAoIWVudHJ5IHx8IGVudHJ5
LnVudGlsIDw9IG5vdykgewogICAgICBlbnRyeSA9IHsgY291bnQ6IDAsIHVudGlsOiBub3cgKyAz
NjAwMDAwIH07CiAgICAgIHRyaWVzLnNldChhZGRyZXNzLCBlbnRyeSk7CiAgICB9CiAgICBlbnRy
eS5jb3VudCArPSAxOwogIH0KCiAgZnVuY3Rpb24gY2hlY2tDYXB0Y2hhKGtleSwgY29kZSkgewog
ICAgY29uc3QgZW50cnkgPSBjYXB0Y2hhcy5nZXQoU3RyaW5nKGtleSB8fCAnJykpOwogICAgY2Fw
dGNoYXMuZGVsZXRlKFN0cmluZyhrZXkgfHwgJycpKTsKICAgIHJldHVybiBCb29sZWFuKGVudHJ5
ICYmIGVudHJ5LnVudGlsID4gRGF0ZS5ub3coKSAmJiBTdHJpbmcoZW50cnkuY29kZSkgPT09IFN0
cmluZyhjb2RlIHx8ICcnKS50cmltKCkpOwogIH0KCiAgY29uc3QgZW1haWwgPSAodmFsdWUpID0+
IFN0cmluZyh2YWx1ZSB8fCAnJykudHJpbSgpLnRvTG93ZXJDYXNlKCkuc2xpY2UoMCwgMTAwKTsK
CiAgLy8gVGhlIGFuc3dlciB0byBvbmUgb2YgdGhlIGFjY291bnQgc2VydmljZXMsIGZyb20gdGhl
IHF1ZXJ5IChhbmQgYSBmb3JtIGJvZHksIGlmIGFueSkuCiAgZnVuY3Rpb24gYW5zd2VyKHNlcnZp
Y2UsIHBhcmFtcywgYWRkcmVzcykgewogICAgY29uc3QgZ2V0ID0gKG5hbWUpID0+IHBhcmFtcy5n
ZXQobmFtZSkgfHwgJyc7CiAgICBpZiAoc2VydmljZSA9PT0gJ3YwLjcvbG9naW4ucGhwJykgewog
ICAgICBjb25zdCBlbSA9IGVtYWlsKGdldCgnZW0nKSk7CiAgICAgIGlmICghZW0pIHJldHVybiAn
PGxvZ2luPjxlcnJvcj5lbTwvZXJyb3I+PC9sb2dpbj4nOwogICAgICBpZiAodG9vTWFueVRyaWVz
KGFkZHJlc3MpKSByZXR1cm4gJzxsb2dpbj48ZXJyb3I+cmVhc29uPC9lcnJvcj48ZW4+VG9vIG1h
bnkgd3JvbmcgcGFzc3dvcmRzOiB0cnkgYWdhaW4gaW4gYW4gaG91ci48L2VuPjxiNT5Ub28gbWFu
eSB3cm9uZyBwYXNzd29yZHM6IHRyeSBhZ2FpbiBpbiBhbiBob3VyLjwvYjU+PC9sb2dpbj4nOwog
ICAgICBsZXQgYWNjb3VudCA9IGFjY291bnRzLmdldChlbSk7CiAgICAgIGlmICghYWNjb3VudCkg
ewogICAgICAgIGlmICghbWF5Q3JlYXRlKGFkZHJlc3MpKSByZXR1cm4gYDxsb2dpbj48ZXJyb3I+
cmVhc29uPC9lcnJvcj4ke0xJTUlUfTwvbG9naW4+YDsKICAgICAgICBhY2NvdW50ID0gYWNjb3Vu
dHMuY3JlYXRlKGVtLCBnZXQoJ3B3JyksIGNsZWFuTmFtZShlbS5zcGxpdCgnQCcpWzBdKSwgJ1ZO
Jyk7CiAgICAgICAgbG9nKGBoZjogbmV3IGFjY291bnQgJHthY2NvdW50LmlkfSAiJHthY2NvdW50
Lm5hbWV9ImApOwogICAgICB9IGVsc2UgaWYgKCFhY2NvdW50cy5jaGVja1Bhc3N3b3JkKGFjY291
bnQsIGdldCgncHcnKSkpIHsKICAgICAgICBmYWlsZWRUcnkoYWRkcmVzcyk7CiAgICAgICAgcmV0
dXJuICc8bG9naW4+PGVycm9yPnB3PC9lcnJvcj48L2xvZ2luPic7CiAgICAgIH0KICAgICAgLy8g
QWNjb3VudHMgbWFkZSBiZWZvcmUgdGhlIGNoYXJhY3RlcnMnIHJ1bGVzIHdlcmUgd2hhdCB0aGV5
IGFyZSBub3cgZm9sbG93IHRoZW0gZnJvbSB0aGVpciBuZXh0IGxvZ2luLCBhcwogICAgICAvLyBk
b2VzIGFuIGFjY291bnQgdGhlIHJlbGF5J3Mgb3duZXIgb3BlbmVkIHRoZSBwcmVtaXVtIGNoYXJh
Y3RlcnMgdG8sIG9yIGxvY2tlZCB0aGVtIGFnYWluIGZvci4KICAgICAgY29uc3Qgc2V0dGxlZCA9
IHNldHRsZWRWYWx1ZXMoYWNjb3VudC52YWx1ZXMsIGFjY291bnQucHJlbWl1bSA9PT0gdHJ1ZSk7
CiAgICAgIGlmIChzZXR0bGVkLnNvbWUoKHZhbHVlLCBrKSA9PiB2YWx1ZSAhPT0gYWNjb3VudC52
YWx1ZXNba10pKSBhY2NvdW50LnZhbHVlcyA9IHNldHRsZWQ7CiAgICAgIGFjY291bnQuc2VlbiA9
IG5ldyBEYXRlKCkudG9JU09TdHJpbmcoKTsKICAgICAgYWNjb3VudHMuc2F2ZSgpOwogICAgICBy
ZXR1cm4gbG9naW5YbWwoYWNjb3VudCk7CiAgICB9CiAgICBpZiAoc2VydmljZSA9PT0gJ3YwLjcv
bHUucGhwJykgewogICAgICBjb25zdCBhY2NvdW50ID0gYWNjb3VudHMuZ2V0KGVtYWlsKGdldCgn
ZW0nKSkpOwogICAgICBpZiAoIWFjY291bnQgfHwgU3RyaW5nKGFjY291bnQuaWQpICE9PSBnZXQo
J2lkJykgfHwgU3RyaW5nKGFjY291bnQuc2Vzc2lvbikgIT09IGdldCgncycpKSByZXR1cm4gJzxs
dT48ZXJyb3I+c2E8L2Vycm9yPjwvbHU+JzsKICAgICAgZm9yIChsZXQgayA9IDE7IGsgPD0gMzsg
ayArPSAxKSB7CiAgICAgICAgY29uc3QgaW5kZXggPSBOdW1iZXIoZ2V0KGBpJHtrfWApKTsKICAg
ICAgICBjb25zdCB0byA9IE51bWJlcihnZXQoYHRvJHtrfWApKTsKICAgICAgICBpZiAoIU51bWJl
ci5pc0ludGVnZXIoaW5kZXgpIHx8IGluZGV4IDwgMSB8fCBpbmRleCA+IENIQVJBQ1RFUlMubGVu
Z3RoIC0gMSB8fCAhTnVtYmVyLmlzRmluaXRlKHRvKSkgY29udGludWU7CiAgICAgICAgYWNjb3Vu
dC52YWx1ZXNbaW5kZXggLSAxXSA9IE1hdGgubWF4KGFjY291bnQudmFsdWVzW2luZGV4IC0gMV0s
IE1hdGgubWluKE1BWF9FWFBFUklFTkNFLCBNYXRoLmZsb29yKHRvKSkpOwogICAgICB9CiAgICAg
IC8vICh1bGksIGEgY2hhcmFjdGVyIGEgc3RvcnkgdW5sb2NrczogZXZlcnkgY2hhcmFjdGVyIGEg
cGxheWVyIG1heSBoYXZlIGlzIHVubG9ja2VkIGFscmVhZHkuKQogICAgICBhY2NvdW50LnZhbHVl
cyA9IHNldHRsZWRWYWx1ZXMoYWNjb3VudC52YWx1ZXMsIGFjY291bnQucHJlbWl1bSA9PT0gdHJ1
ZSk7CiAgICAgIGNvbnN0IHN0YWdlID0gTnVtYmVyKGdldCgnc3RnJykpOwogICAgICBpZiAoTnVt
YmVyLmlzSW50ZWdlcihzdGFnZSkpIGFjY291bnQuc3RhZ2UgPSBNYXRoLm1heChhY2NvdW50LnN0
YWdlLCBNYXRoLm1pbihTVE9SSUVTLCBzdGFnZSkpOwogICAgICBhY2NvdW50cy5zYXZlKCk7CiAg
ICAgIHJldHVybiBsb2dpblhtbChhY2NvdW50LCAnbHUnKTsKICAgIH0KICAgIGlmIChzZXJ2aWNl
ID09PSAnY2FwLnBocCcpIHsKICAgICAgY29uc3Qga2V5ID0gY3J5cHRvLnJhbmRvbUJ5dGVzKDgp
LnRvU3RyaW5nKCdoZXgnKTsKICAgICAgY29uc3QgY29kZSA9IGNyeXB0by5yYW5kb21JbnQoMTAw
MCwgMTAwMDApOwogICAgICBjYXB0Y2hhcy5zZXQoa2V5LCB7IGNvZGUsIHVudGlsOiBEYXRlLm5v
dygpICsgNjAwMDAwIH0pOwogICAgICBpZiAoY2FwdGNoYXMuc2l6ZSA+IDIwMDApIGNhcHRjaGFz
LmRlbGV0ZShjYXB0Y2hhcy5rZXlzKCkubmV4dCgpLnZhbHVlKTsKICAgICAgcmV0dXJuIGA8Y2Fw
PjxjMT4ke2tleX08L2MxPjxjMj4ke2VuY29kZU51bWJlcihjb2RlKX08L2MyPjwvY2FwPmA7CiAg
ICB9CiAgICBpZiAoc2VydmljZSA9PT0gJ3JlZy5waHAnKSB7CiAgICAgIGlmICghY2hlY2tDYXB0
Y2hhKGdldCgnYycpLCBnZXQoJ3MnKSkpIHJldHVybiAnPHJlZz48ZXJyb3I+Y29kZTwvZXJyb3I+
PC9yZWc+JzsKICAgICAgY29uc3QgZW0gPSBlbWFpbChnZXQoJ2VtJykpOwogICAgICBpZiAoIWVt
IHx8IGFjY291bnRzLmdldChlbSkpIHJldHVybiAnPHJlZz48ZXJyb3I+c2FtZWVtYWlsPC9lcnJv
cj48L3JlZz4nOwogICAgICBjb25zdCBuYW1lID0gY2xlYW5OYW1lKGdldCgnbm0nKSk7CiAgICAg
IGlmICghbmFtZSkgcmV0dXJuICc8cmVnPjxlcnJvcj5uYW1lPC9lcnJvcj48L3JlZz4nOwogICAg
ICBpZiAoYWNjb3VudHMuYnlOYW1lKG5hbWUpKSByZXR1cm4gJzxyZWc+PGVycm9yPnNhbWVuYW1l
PC9lcnJvcj48L3JlZz4nOwogICAgICBpZiAoIW1heUNyZWF0ZShhZGRyZXNzKSkgcmV0dXJuIGA8
cmVnPjxlcnJvcj5saW1pdDwvZXJyb3I+JHtMSU1JVH08L3JlZz5gOwogICAgICBjb25zdCBhY2Nv
dW50ID0gYWNjb3VudHMuY3JlYXRlKGVtLCBnZXQoJ3B3JyksIG5hbWUsIFN0cmluZyhnZXQoJ2Nj
JykpLnJlcGxhY2UoL1teQS1aXS9nLCAnJykuc2xpY2UoMCwgMikgfHwgJ1ZOJyk7CiAgICAgIGxv
ZyhgaGY6IG5ldyBhY2NvdW50ICR7YWNjb3VudC5pZH0gIiR7YWNjb3VudC5uYW1lfSIgKHJlZ2lz
dGVyZWQpYCk7CiAgICAgIHJldHVybiBsb2dpblhtbChhY2NvdW50LCAncmVnJyk7CiAgICB9CiAg
ICBjb25zdCBieUlkID0gKCkgPT4gewogICAgICBjb25zdCBhY2NvdW50ID0gYWNjb3VudHMuZ2V0
KGVtYWlsKGdldCgnZW0nKSkpOwogICAgICByZXR1cm4gYWNjb3VudCAmJiBTdHJpbmcoYWNjb3Vu
dC5pZCkgPT09IGdldCgnaWQnKSAmJiBTdHJpbmcoYWNjb3VudC5zZXNzaW9uKSA9PT0gZ2V0KCdz
cycpID8gYWNjb3VudCA6IG51bGw7CiAgICB9OwogICAgaWYgKHNlcnZpY2UgPT09ICduYW1lY2hn
X2xlZnQucGhwJykgewogICAgICBjb25zdCBhY2NvdW50ID0gYWNjb3VudHMuYnlJZChnZXQoJ2lk
JykpOwogICAgICByZXR1cm4gYDxuYW1lY2hnPjxuPiR7YWNjb3VudCA/IGFjY291bnQubmFtZUNo
YW5nZXMgOiAwfTwvbj48L25hbWVjaGc+YDsKICAgIH0KICAgIGlmIChzZXJ2aWNlID09PSAnbmFt
ZWNoZy5waHAnKSB7CiAgICAgIGlmICghY2hlY2tDYXB0Y2hhKGdldCgnYycpLCBnZXQoJ3MnKSkp
IHJldHVybiAnPG5hbWVjaGc+PGVycm9yPmNvZGU8L2Vycm9yPjwvbmFtZWNoZz4nOwogICAgICBj
b25zdCBhY2NvdW50ID0gYnlJZCgpOwogICAgICBpZiAoIWFjY291bnQpIHJldHVybiAnPG5hbWVj
aGc+PGVycm9yPnNhPC9lcnJvcj48L25hbWVjaGc+JzsKICAgICAgaWYgKCFhY2NvdW50cy5jaGVj
a1Bhc3N3b3JkKGFjY291bnQsIGdldCgncHcnKSkpIHsgZmFpbGVkVHJ5KGFkZHJlc3MpOyByZXR1
cm4gJzxuYW1lY2hnPjxlcnJvcj5wd2Q8L2Vycm9yPjwvbmFtZWNoZz4nOyB9CiAgICAgIGNvbnN0
IG5hbWUgPSBjbGVhbk5hbWUoZ2V0KCdubicpKTsKICAgICAgaWYgKCFuYW1lKSByZXR1cm4gJzxu
YW1lY2hnPjxlcnJvcj5uYW1lPC9lcnJvcj48L25hbWVjaGc+JzsKICAgICAgY29uc3Qgb3RoZXIg
PSBhY2NvdW50cy5ieU5hbWUobmFtZSk7CiAgICAgIGlmIChvdGhlciAmJiBvdGhlciAhPT0gYWNj
b3VudCkgcmV0dXJuICc8bmFtZWNoZz48ZXJyb3I+c2FtZW5hbWU8L2Vycm9yPjwvbmFtZWNoZz4n
OwogICAgICBhY2NvdW50Lm5hbWUgPSBuYW1lOwogICAgICBhY2NvdW50cy5zYXZlKCk7CiAgICAg
IHJldHVybiBgPG5hbWVjaGc+PG0+JHthY2NvdW50Lm5hbWVDaGFuZ2VzfTwvbT48L25hbWVjaGc+
YDsKICAgIH0KICAgIGlmIChzZXJ2aWNlID09PSAncHdkY2hnLnBocCcpIHsKICAgICAgaWYgKCFj
aGVja0NhcHRjaGEoZ2V0KCdjJyksIGdldCgncycpKSkgcmV0dXJuICc8cHdkY2hnPjxlcnJvcj5j
b2RlPC9lcnJvcj48L3B3ZGNoZz4nOwogICAgICBjb25zdCBhY2NvdW50ID0gYnlJZCgpOwogICAg
ICBpZiAoIWFjY291bnQpIHJldHVybiAnPHB3ZGNoZz48ZXJyb3I+c2E8L2Vycm9yPjwvcHdkY2hn
Pic7CiAgICAgIGlmICghYWNjb3VudHMuY2hlY2tQYXNzd29yZChhY2NvdW50LCBnZXQoJ3B3Jykp
KSB7IGZhaWxlZFRyeShhZGRyZXNzKTsgcmV0dXJuICc8cHdkY2hnPjxlcnJvcj5wd2Q8L2Vycm9y
PjwvcHdkY2hnPic7IH0KICAgICAgYWNjb3VudHMuc2V0UGFzc3dvcmQoYWNjb3VudCwgZ2V0KCdu
cHcnKSk7CiAgICAgIHJldHVybiAnPHB3ZGNoZz48b2s+MTwvb2s+PC9wd2RjaGc+JzsKICAgIH0K
ICAgIGlmIChzZXJ2aWNlID09PSAncHdkcmV0LnBocCcpIHsKICAgICAgLy8gTm8gZS1tYWlsIGdv
ZXMgb3V0IGZyb20gaGVyZTogd2hvZXZlciBydW5zIHRoZSByZWxheSBjYW4gcmVtb3ZlIHRoZSBh
Y2NvdW50IGluc3RlYWQuCiAgICAgIHJldHVybiAnPHB3ZHJldD48ZXJyb3I+bWFpbDwvZXJyb3I+
PC9wd2RyZXQ+JzsKICAgIH0KICAgIHJldHVybiBudWxsOwogIH0KCiAgZnVuY3Rpb24gcm9vbUxp
c3RYbWwoKSB7CiAgICBsZXQgdGV4dCA9ICc8cm9vbWxpc3Q+JzsKICAgIGZvciAoY29uc3Qgcm9v
bSBvZiByb29tcykgewogICAgICB0ZXh0ICs9IGA8cm9vbT48dD4xPC90Pjxybj4ke3htbFRleHQo
cm9vbS5uYW1lKX08L3JuPjxkYz4ke3htbFRleHQocm9vbS5kZXNjcmlwdGlvbil9PC9kYz48Y2M+
JHtyb29tLmNjfTwvY2M+YAogICAgICAgICsgYDxuPiR7cm9vbS5jb25uZWN0ZWR9PC9uPjxubD4k
e3Jvb20ubGltaXR9PC9ubD48cHBsPiR7eG1sVGV4dChyb29tLnBlb3BsZSgpKX08L3BwbD5gCiAg
ICAgICAgKyBgPGlwPiR7SE9TVH08L2lwPjxwdD4ke1BPUlQgKyByb29tLm51bWJlciAtIDF9PC9w
dD48L3Jvb20+YDsKICAgIH0KICAgIHJldHVybiB0ZXh0ICsgJzwvcm9vbWxpc3Q+JzsKICB9Cgog
IC8vIFJldHVybnMgdHJ1ZSB3aGVuIHRoZSByZXF1ZXN0IHdhcyBvbmUgb2YgdGhlc2UgYW5kIGhh
cyBiZWVuIGFuc3dlcmVkIChvciBpcyBiZWluZyBhbnN3ZXJlZCkuCiAgZnVuY3Rpb24gaGFuZGxl
KHJlcSwgcmVzLCBwYXRobmFtZSkgewogICAgaWYgKCFwYXRobmFtZS5zdGFydHNXaXRoKCcvaGYv
JykpIHJldHVybiBmYWxzZTsKICAgIGNvbnN0IGhlYWRlcnMgPSB7ICdjYWNoZS1jb250cm9sJzog
J25vLXN0b3JlJywgJ3gtY29udGVudC10eXBlLW9wdGlvbnMnOiAnbm9zbmlmZicsIC4uLmFsbG93
T3JpZ2luKHJlcSkgfTsKICAgIGlmIChyZXEubWV0aG9kID09PSAnT1BUSU9OUycpIHsKICAgICAg
cmVzLndyaXRlSGVhZCgyMDQsIHsgLi4uaGVhZGVycywgJ2FjY2Vzcy1jb250cm9sLWFsbG93LW1l
dGhvZHMnOiAnR0VULCBQT1NULCBPUFRJT05TJywgJ2FjY2Vzcy1jb250cm9sLWFsbG93LWhlYWRl
cnMnOiAnY29udGVudC10eXBlJyB9KTsKICAgICAgcmVzLmVuZCgpOwogICAgICByZXR1cm4gdHJ1
ZTsKICAgIH0KICAgIGNvbnN0IHNlbmQgPSAoc3RhdHVzLCB0eXBlLCBib2R5KSA9PiB7CiAgICAg
IHJlcy53cml0ZUhlYWQoc3RhdHVzLCB7IC4uLmhlYWRlcnMsICdjb250ZW50LXR5cGUnOiB0eXBl
IH0pOwogICAgICByZXMuZW5kKGJvZHkpOwogICAgfTsKICAgIGlmIChyZXEubWV0aG9kICE9PSAn
R0VUJyAmJiByZXEubWV0aG9kICE9PSAnUE9TVCcpIHsKICAgICAgc2VuZCg0MDUsICd0ZXh0L3Bs
YWluOyBjaGFyc2V0PXV0Zi04JywgJ21ldGhvZCBub3QgYWxsb3dlZFxuJyk7CiAgICAgIHJldHVy
biB0cnVlOwogICAgfQogICAgY29uc3QgdXJsID0gbmV3IFVSTChyZXEudXJsLCAnaHR0cDovL3Jl
bGF5LmludmFsaWQnKTsKICAgIGNvbnN0IGxvY2FsID0gcGF0aG5hbWUuc2xpY2UoJy9oZi8nLmxl
bmd0aCk7CiAgICBpZiAobG9jYWwgPT09ICd2ZXIudHh0JykgewogICAgICBzZW5kKDIwMCwgJ3Rl
eHQveG1sOyBjaGFyc2V0PXV0Zi04JywgJzx2ZXI+PHJlcyB2ZXJzaW9uPSI3MDAiIGxvY2FsPSIw
IiAvPjwvdmVyPicpOwogICAgICByZXR1cm4gdHJ1ZTsKICAgIH0KICAgIGlmIChsb2NhbCA9PT0g
J3Jvb21zLmpzb24nKSB7CiAgICAgIHNlbmQoMjAwLCAnYXBwbGljYXRpb24vanNvbjsgY2hhcnNl
dD11dGYtOCcsIEpTT04uc3RyaW5naWZ5KHsKICAgICAgICBob3N0OiBIT1NULCByb29tczogcm9v
bXMubWFwKChyb29tKSA9PiAoeyByb29tOiByb29tLm51bWJlciwgcG9ydDogUE9SVCArIHJvb20u
bnVtYmVyIC0gMSwgbmFtZTogcm9vbS5uYW1lLCBwbGF5ZXJzOiByb29tLmNvbm5lY3RlZCwgbGlt
aXQ6IHJvb20ubGltaXQgfSkpLAogICAgICB9KSk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQog
ICAgaWYgKGxvY2FsID09PSAnaGYvcmxnLnBocCcpIHsKICAgICAgc2VuZCgyMDAsICd0ZXh0L3ht
bDsgY2hhcnNldD11dGYtOCcsIHJvb21MaXN0WG1sKCkpOwogICAgICByZXR1cm4gdHJ1ZTsKICAg
IH0KICAgIGlmIChsb2NhbCA9PT0gJ3MvcHJlbWl1bScpIHsKICAgICAgcmVzLnNldEhlYWRlcign
Y29udGVudC1zZWN1cml0eS1wb2xpY3knLCAiZGVmYXVsdC1zcmMgJ25vbmUnOyBzdHlsZS1zcmMg
J3Vuc2FmZS1pbmxpbmUnIik7CiAgICAgIHNlbmQoMjAwLCAndGV4dC9odG1sOyBjaGFyc2V0PXV0
Zi04JywgUFJFTUlVTV9QQUdFKTsKICAgICAgcmV0dXJuIHRydWU7CiAgICB9CiAgICBpZiAobG9j
YWwuc3RhcnRzV2l0aCgncy8nKSkgewogICAgICAvLyBUaGUgZ2FtZSBwb3N0cyBpdHMgZm9ybXMg
d2l0aCB0aGUgdmFsdWVzIGluIHRoZSBhZGRyZXNzOyBhIGJvZHksIGlmIGFueSwgaXMgcmVhZCBh
cyBhIGZvcm0gdG9vLgogICAgICBsZXQgYm9keSA9ICcnOwogICAgICByZXEuc2V0RW5jb2Rpbmco
J3V0ZjgnKTsKICAgICAgcmVxLm9uKCdkYXRhJywgKGNodW5rKSA9PiB7IGlmIChib2R5Lmxlbmd0
aCA8IDgxOTIpIGJvZHkgKz0gY2h1bms7IH0pOwogICAgICByZXEub24oJ2VuZCcsICgpID0+IHsK
ICAgICAgICBjb25zdCBwYXJhbXMgPSBuZXcgVVJMU2VhcmNoUGFyYW1zKHVybC5zZWFyY2gpOwog
ICAgICAgIGlmIChib2R5ICYmIC9eW1x3JS4rPSYtXSokLy50ZXN0KGJvZHkpKSBmb3IgKGNvbnN0
IFtrZXksIHZhbHVlXSBvZiBuZXcgVVJMU2VhcmNoUGFyYW1zKGJvZHkpKSBpZiAoIXBhcmFtcy5o
YXMoa2V5KSkgcGFyYW1zLnNldChrZXksIHZhbHVlKTsKICAgICAgICBsZXQgcmVwbHk7CiAgICAg
ICAgdHJ5IHsKICAgICAgICAgIHJlcGx5ID0gYW5zd2VyKGxvY2FsLnNsaWNlKDIpLCBwYXJhbXMs
IGNsaWVudEFkZHJlc3MocmVxKSk7CiAgICAgICAgfSBjYXRjaCAoZXJyb3IpIHsKICAgICAgICAg
IGxvZyhgaGY6ICR7bG9jYWx9OiAke2Vycm9yLnN0YWNrIHx8IGVycm9yfWApOwogICAgICAgICAg
cmVwbHkgPSAnPGVycm9yPjxlcnJvcj5zZXJ2ZXI8L2Vycm9yPjwvZXJyb3I+JzsKICAgICAgICB9
CiAgICAgICAgaWYgKHJlcGx5ID09PSBudWxsKSBzZW5kKDQwNCwgJ3RleHQvcGxhaW47IGNoYXJz
ZXQ9dXRmLTgnLCAnbm90IGZvdW5kXG4nKTsKICAgICAgICBlbHNlIHNlbmQoMjAwLCAndGV4dC94
bWw7IGNoYXJzZXQ9dXRmLTgnLCByZXBseSk7CiAgICAgIH0pOwogICAgICByZXR1cm4gdHJ1ZTsK
ICAgIH0KICAgIHNlbmQoNDA0LCAndGV4dC9wbGFpbjsgY2hhcnNldD11dGYtOCcsICdub3QgZm91
bmRcbicpOwogICAgcmV0dXJuIHRydWU7CiAgfQoKICAvLyBBIGdhbWUncyBzb2NrZXQgdG8gcm9v
bSBuLCB0aHJvdWdoIHRoZSBwYWdlJ3MgV2ViU29ja2V0OiBpdHMgYnl0ZXMgYXMgYmluYXJ5IG1l
c3NhZ2VzIGJvdGggd2F5cy4gQSBwYWdlCiAgLy8gd2l0aCBkaXJlY3Q9MSAoZGlzdC9wYWdlcy9o
Zi1kaXJlY3QuanMpIGFsc28gcGFzc2VzIHRoZSBnYW1lJ3MgZnJhbWVzIHRvIHRoZSBvdGhlciBw
YWdlcyBvZiB0aGUgcm9vbQogIC8vIGRpcmVjdGx5OyBpdHMgb3duIG1lc3NhZ2VzIGZvciB0aGF0
IGFyZSB0ZXh0IChKU09OKSwgYm90aCB3YXlzLgogIGZ1bmN0aW9uIGNvbm5lY3Qod3MsIHJlcSwg
dXJsKSB7CiAgICBjb25zdCBudW1iZXIgPSBOdW1iZXIodXJsLnNlYXJjaFBhcmFtcy5nZXQoJ3Jv
b20nKSk7CiAgICBjb25zdCByb29tID0gcm9vbXNbbnVtYmVyIC0gMV07CiAgICBpZiAoIU51bWJl
ci5pc0ludGVnZXIobnVtYmVyKSB8fCAhcm9vbSkgewogICAgICB3cy5jbG9zZSg0MDAwLCAnUmVs
YXk6IG5vIHN1Y2ggSGVybyBGaWdodGVyIHJvb20nKTsKICAgICAgcmV0dXJuOwogICAgfQogICAg
Y29uc3QgZGlyZWN0ID0gdXJsLnNlYXJjaFBhcmFtcy5nZXQoJ2RpcmVjdCcpID09PSAnMSc7CiAg
ICBjb25zdCBpZCA9IGRpcmVjdCA/IGNyeXB0by5yYW5kb21CeXRlcyg2KS50b1N0cmluZygnaGV4
JykgOiAnJzsKICAgIGNvbnN0IGNvbm5lY3Rpb24gPSBuZXcgSGZDb25uZWN0aW9uKHJvb20sIHsK
ICAgICAgd3JpdGUodGV4dCkgewogICAgICAgIGlmICh3cy5yZWFkeVN0YXRlICE9PSAxKSByZXR1
cm47CiAgICAgICAgaWYgKHdzLmJ1ZmZlcmVkQW1vdW50ID4gY29uZmlnLm1heEJ1ZmZlcmVkQnl0
ZXMpIHsKICAgICAgICAgIHdzLmNsb3NlKDQwMTYsICdSZWxheTogeW91ciBjb25uZWN0aW9uIGlz
IHRvbyBzbG93IGZvciB0aGUgZ2FtZScpOwogICAgICAgICAgcmV0dXJuOwogICAgICAgIH0KICAg
ICAgICB3cy5zZW5kKEJ1ZmZlci5mcm9tKHRleHQsICd1dGY4JyksIHsgYmluYXJ5OiB0cnVlIH0p
OwogICAgICB9LAogICAgICBzYXkobWVzc2FnZSkgeyBpZiAod3MucmVhZHlTdGF0ZSA9PT0gMSkg
d3Muc2VuZChKU09OLnN0cmluZ2lmeShtZXNzYWdlKSk7IH0sCiAgICAgIGNsb3NlKCkgeyBpZiAo
d3MucmVhZHlTdGF0ZSA9PT0gMCB8fCB3cy5yZWFkeVN0YXRlID09PSAxKSB3cy5jbG9zZSgxMDAw
LCAnUmVsYXk6IHJvb20gbGVmdCcpOyB9LAogICAgfSwgeyBhZGRyZXNzOiBjbGllbnRBZGRyZXNz
KHJlcSksIGJ1aWxkOiBTdHJpbmcodXJsLnNlYXJjaFBhcmFtcy5nZXQoJ2J1aWxkJykgfHwgJycp
LnJlcGxhY2UoL1teXHcuKy1dL2csICcnKS5zbGljZSgwLCA4MCksIGlkLCBkaXJlY3QgfSk7CiAg
ICBpZiAoZGlyZWN0KSB3cy5zZW5kKEpTT04uc3RyaW5naWZ5KHsgdDogJ2hlbGxvJywgdjogMSwg
aWQgfSkpOwogICAgd3Mub24oJ21lc3NhZ2UnLCAoZGF0YSwgaXNCaW5hcnkpID0+IHsKICAgICAg
aWYgKGJ1ZGdldCAmJiAhYnVkZ2V0KHdzLCBkYXRhLmxlbmd0aCkpIHsKICAgICAgICB3cy5jbG9z
ZSg0MDA3LCAnUmVsYXk6IHRvbyBtdWNoIHRyYWZmaWMnKTsKICAgICAgICByZXR1cm47CiAgICAg
IH0KICAgICAgY29uc3QgYnl0ZXMgPSBCdWZmZXIuaXNCdWZmZXIoZGF0YSkgPyBkYXRhIDogQnVm
ZmVyLmZyb20oZGF0YSk7CiAgICAgIGlmIChkaXJlY3QgJiYgaXNCaW5hcnkgPT09IGZhbHNlKSBj
b25uZWN0aW9uLmNvbnRyb2woYnl0ZXMudG9TdHJpbmcoJ3V0ZjgnKSk7CiAgICAgIGVsc2UgY29u
bmVjdGlvbi5yZWNlaXZlKGJ5dGVzKTsKICAgIH0pOwogICAgd3Mub24oJ2Nsb3NlJywgKCkgPT4g
Y29ubmVjdGlvbi5jbG9zZWQoKSk7CiAgfQoKICByZXR1cm4gewogICAgaGFuZGxlLAogICAgY29u
bmVjdCwKICAgIHJvb21zLAogICAgYWNjb3VudHMsCiAgICBkZXNjcmliZTogKCkgPT4gKHsgcm9v
bXM6IHJvb21zLmxlbmd0aCwgcGxheWVyczogcm9vbXMucmVkdWNlKChzdW0sIHJvb20pID0+IHN1
bSArIHJvb20uY29ubmVjdGVkLCAwKSB9KSwKICAgIC8vIFRoZSByb29tcycgam91cm5hbHMgKGpv
aW5zLCBmaWdodHMsIHBhdXNlcywgb3V0LW9mLXN0ZXAgZHVtcHMpLCBuZXdlc3Qgcm9vbSBlbnRy
aWVzIGxhc3QsIGFzIHRleHQuCiAgICBqb3VybmFsOiAoKSA9PiByb29tcy5tYXAoKHJvb20pID0+
IGA9PSAke3Jvb20ubmFtZX0gKCR7cm9vbS5jb25uZWN0ZWR9IHBsYXlpbmcpXG4ke3Jvb20uam91
cm5hbC5qb2luKCdcbicpIHx8ICcobm90aGluZyB5ZXQpJ31gKS5qb2luKCdcblxuJykgKyAnXG4n
LAogICAgY2xvc2UoKSB7CiAgICAgIGNsZWFySW50ZXJ2YWwocHJ1bmVUaW1lcik7CiAgICAgIGZv
ciAoY29uc3Qgcm9vbSBvZiByb29tcykgcm9vbS5jbG9zZSgpOwogICAgICBhY2NvdW50cy5mbHVz
aCgpOwogICAgfSwKICB9Owp9CgovLyBUaGUgYWRkcmVzcyB0aGUgZ2FtZSBpcyBnaXZlbiBmb3Ig
dGhlIHJvb21zOiBhbnkgbmFtZSB3b3JrcywgdGhlIHBhZ2UncyBzb2NrZXQgcHJveHkgbWFwcyBp
dCAod2l0aAovLyB0aGUgcG9ydCwgb25lIHBlciByb29tKSB0byB0aGUgcmVsYXkncyBXZWJTb2Nr
ZXQuCmNvbnN0IEhPU1QgPSAnaGYub3BlbmxmMic7CmNvbnN0IFBPUlQgPSA4ODg4OwoKbW9kdWxl
LmV4cG9ydHMgPSB7IGNyZWF0ZUhmLCBzdGF0dXNDb2RlLCBlbmNvZGVOdW1iZXIsIHNldHRsZWRW
YWx1ZXMsIExPQ0tFRCwgWUFHQSwgSE9TVCwgUE9SVCB9Owo=
LF2_PAYLOAD
}
write_hf_room_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLwovLyBIZXJvIEZpZ2h0ZXIgdjAuNysg
bmV0d29yayByb29tcyBmb3IgdGhlIHJlbGF5OiBhIHJld3JpdGUgb2YgIlJvb20gU2VydmVyIHYw
LjcrIiAodGhlIEphdmEgcm9vbQovLyBzZXJ2ZXIgdGhhdCBIZXJvIEZpZ2h0ZXIncyBwbGF5ZXJz
IHJ1biwgTWFuZ2FEJ3MgdXBkYXRlIG9mIHRoZSBvcmlnaW5hbCBieSBNYXJ0aWFsIFN0dWRpbykg
dGhhdAovLyBzcGVha3MgdGhlIHNhbWUgcHJvdG9jb2wsIHdpdGggdGhlIHNhbWUgcnVsZXMgYW5k
IHRpbWluZywgc28gdGhhdCB0aGUgZ2FtZSBjYW5ub3QgdGVsbCBpdCBhcGFydC4KLy8gVGhlIHdl
YiBwYWdlIHJ1bnMgdGhlIGdhbWUgKGEgRmxhc2ggcHJvZ3JhbSkgaW4gUnVmZmxlLCB3aG9zZSBz
b2NrZXRzIHJlYWNoIHRoZSByZWxheSBhcwovLyBXZWJTb2NrZXRzOiBlYWNoIFdlYlNvY2tldCBt
ZXNzYWdlIGNhcnJpZXMgYnl0ZXMgb2Ygd2hhdCB3b3VsZCBiZSB0aGUgVENQIHN0cmVhbS4KLy8K
Ly8gVGhlIHByb3RvY29sOiBvbmUgWE1MIGVsZW1lbnQgcGVyIGxpbmUsIGJvdGggd2F5cyAoVVRG
LTgsICJcbiIgYWZ0ZXIgZWFjaCkuIFRoZSBzZXJ2ZXIgZ3JlZXRzCi8vIHdpdGggPGluaS8+LCB0
aGUgZ2FtZSBhbnN3ZXJzIDxqb2luPjx2ZXI+NzAwPC92ZXI+PC9qb2luPiwgdGhlIHNlcnZlciBt
ZWFzdXJlcyB0aGUgbGF0ZW5jeSB3aXRoCi8vIHRlbiA8cGluZy8+cywgc2VuZHMgdGhlIHJhbmRv
bSB0YWJsZSBldmVyeSBnYW1lIGluIHRoZSByb29tIHVzZXMgKDEwIHggNTAwIG51bWJlcnMpIGFu
ZCBhc2tzIGZvcgovLyA8aW5mbz4gKGNvbXB1dGVyIG5hbWUsIDMgcGxheWVyIG5hbWVzLCB0aGUg
YWNjb3VudCdzIGNoYXJhY3RlciBsZXZlbHMpLiBUaGVuIHRoZSB3YWl0aW5nIHJvb206Ci8vIGNo
YXQsIHRoZSBtb2RlIGJ1dHRvbnMgd2l0aCBhIDMtc2Vjb25kIGNvdW50ZG93biBldmVyeW9uZSBz
ZWVzLCB0aGUgY2hhcmFjdGVyIG1lbnUgKDI0IG1lbjogMyBwZXIKLy8gY29tcHV0ZXIsIHRoZW4g
Y29tcHV0ZXIgcGxheWVycyBhbmQgc29sZGllcnMpLCB0aGUgZ2FtZSBzZXR0aW5ncy4gSW4gYSBm
aWdodCBldmVyeSBnYW1lIHNlbmRzIGl0cwovLyBrZXlzIGZyYW1lIGJ5IGZyYW1lICg8Zj4sIHR3
byBmcmFtZXMgdGhlbiA8cGsvPik7IHRoZSBzZXJ2ZXIgcGFzc2VzIGVhY2ggZ2FtZSB0aGUgZnJh
bWVzIG9mIHRoZQovLyBvdGhlcnMsIGluIG9yZGVyLCBhcyBzb29uIGFzIGFsbCBvZiB0aGVtIGhh
dmUgc2VudCBhIGZyYW1lIChsb2Nrc3RlcCkuCi8vCi8vIE5hbWVzIGluIGNvbW1lbnRzIGxpa2Ug
Ik1haW4uYWwiIGFyZSB0aGUgb3JpZ2luYWwncyAob2JmdXNjYXRlZCkgb25lcywgdG8gY29tcGFy
ZSB3aXRoIGl0LgondXNlIHN0cmljdCc7Cgpjb25zdCBWRVJTSU9OID0gNzAwOyAvLyBNYWluLmYK
Y29uc3QgTUFYX0xFVkVMID0gMTY7IC8vIE1haW4uZTogaGlnaGVyIGxldmVscyBhcmUgYSBjaGVh
dCAodGhlIGdhbWUgaXMgc2h1dCBvdXQpCmNvbnN0IFNURVAgPSAyOyAvLyBNYWluLmM6IGZyYW1l
cyBwZXIgcGFja2V0LCB0aGUgdW5pdCBvZiBsYXRlbmN5CmNvbnN0IENMSUVOVFMgPSA0OyAvLyBN
YWluLk46IGNvbXB1dGVycyBpbiBhIHJvb20KY29uc3QgU0xPVFMgPSBDTElFTlRTICsgMjsgLy8g
TWFpbi5QOiB0aGUgcm9vbSBsaXN0IGhhcyB0d28gbW9yZSBsaW5lczogdGhlIHJvb20ncyBob3N0
IGFuZCB0aGUgc2VydmVyCmNvbnN0IEhPU1RfU0xPVCA9IFNMT1RTIC0gMjsgLy8gTWFpbi5SCmNv
bnN0IFNFUlZFUl9TTE9UID0gU0xPVFMgLSAxOyAvLyBNYWluLlE6IGNoYXQgbGluZXMgZnJvbSB0
aGUgc2VydmVyCmNvbnN0IE1FTiA9IENMSUVOVFMgKiAzICsgMTI7IC8vIE1haW4uYVc6IDMgcGxh
eWVycyBwZXIgY29tcHV0ZXIsIHRoZW4gY29tcHV0ZXIgcGxheWVycyBhbmQgc29sZGllcnMKY29u
c3QgQ09VTlRET1dOID0gNjsgLy8gVC5jOiBoYWxmIHNlY29uZHMgZnJvbSBhIGNsaWNrIHRvIHRo
ZSBwYWdlIGNoYW5nZQpjb25zdCBGUkFNRVNfS0VQVCA9IDUwMDsgLy8gUi5yOiBmcmFtZXMgZWFj
aCBjb21wdXRlcidzIGFyZSBrZXB0LCBieSBmcmFtZSBudW1iZXIgbW9kdWxvIHRoaXMKCmNvbnN0
IENIQVJBQ1RFUlMgPSBbJ2x1Y2FzJywgJ2RyZXcnLCAnc2hhd24nLCAnamVubnknLCAndGF5bG9y
JywgJ2xlbycsICdsZWdnZScsICdlYXNvbicsICd5YWdhJywgJ2phc29uJywgJ2dvcmRvbicsCiAg
J2dpZ2dzJywgJ3RpdHRvJywgJ3NpbmFuJywgJ2ljenp5JywgJ2hlYXRlcicsICdyYXllJywgJ3Zp
dmlhbicsICdsaXZlcm1vcmUnLCAnZWFzb24wJ107IC8vIE1haW4uYUgsIGkuYwpjb25zdCBCQUNL
R1JPVU5EUyA9IFsnaGlsbF9kcnknLCAnZm9yZXN0X211ZCcsICd0ZW1wbGUnLCAndmlsbGFnZScs
ICd0cmVlc19ncmFzcycsICdyb29tMScsICdyb2NrX2RyeScsICd2aWxsYWdlMicsCiAgJ3N0b3J5
MDEnLCAnc3RvcnkwMmEnLCAnc3RvcnkwMmMnLCAnc3RvcnkwMmInLCAnc3RvcnkwM2EnLCAnc3Rv
cnkwNGInLCAnc3RvcnkwM2InLCAnc3RvcnkwM2IyJywgJ3N0b3J5MDRhJywKICAnc3RvcnkwM2Mn
LCAnc3RvcnkwNWEnLCAnc3RvcnkwNWFfZHJhbWEnLCAnc3RvcnkwNWJfZHJhbWEnLCAnc3Rvcnkw
NmIyJywgJ3ByaXNvbl9kcmFtYScsICdwcmlzb24yJywgJ3N0b3J5MDZhJywKICAnc3RvcnkwNmMn
LCAnc3RvcnkwNmQnLCAnc3RvcnkwNmQyJywgJ3N0b3J5MDdhJywgJ3N0b3J5MDdjJywgJ2Rlc2Vy
dCcsICdzdG9yeTA3YicsICdzdG9yeTA3ZCcsICdoaWxsX211ZCcsCiAgJ3RyZWVzX211ZCcsICdo
aWxsX2dyYXNzJywgJ2ZvcmVzdF9ncmFzcycsICdzdG9yeTA0YycsICdwcmlzb24nLCAnc3Rvcnkw
M2QnLCAnc3RvcnkwNWInLCAnc3RvcnkwNmInLCAndHJlZXNfZHJ5JywKICAnaGlsbF9kcnkyJywg
J2Zsb29yX2RyeScsICdmbG9vcl9waWxsYXInLCAnY2FzdGxlX2Zsb29yMicsICd0ZW1wbGVfZG9v
cicsICd0ZW1wbGVfZW5kJywgJ09MRF92aWxsYWdlMicsCiAgJ3ZpbGxhZ2VUZXN0JywgJ2Rlc2Vy
dG5pZ2h0JywgJ3N0b3J5MDdiMicsICdiYXR0bGUyJywgJ2JhdHRsZTMnLCAnYmF0dGxlNCcsICdi
YXR0bGUydGVhbScsICdiYXR0bGUyb2xkJywKICAnYmF0dGxlM29sZCddOyAvLyBNYWluLmF4CmNv
bnN0IE1VU0lDID0gWycwMS5tcDMnLCAnMDIubXAzJywgJzAzLm1wMycsICcwNC5tcDMnLCAnMDUu
bXAzJywgJzA2Lm1wMycsICcwNy5tcDMnLCAnMDgubXAzJywgJzA5Lm1wMycsICcxMC5tcDMnLAog
ICcxMS5tcDMnLCAnMTIubXAzJywgJzEzLm1wMyddOyAvLyBNYWluLmFYCgovLyAtLS0tIFhNTCwg
YXMgbXVjaCBhcyB0aGUgZ2FtZSdzIG1lc3NhZ2VzIG5lZWQgLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLQovLyBUaGUgb3JpZ2luYWwgcGFyc2VzIGVh
Y2ggbGluZSB3aXRoIGEgRE9NIHBhcnNlciBhbmQgcmVhZHMgdmFsdWVzIGFzIGdldEVsZW1lbnRz
QnlUYWdOYW1lKG5hbWUpCi8vIC5pdGVtKGspLmdldENoaWxkTm9kZXMoKS5pdGVtKDApLmdldE5v
ZGVWYWx1ZSgpOiB0aGUgZmlyc3QgY2hpbGQgbm9kZSAodGV4dCBvciBDREFUQSkgb2YgYW4gZWxl
bWVudC4KLy8gQW55dGhpbmcgaXQgY291bGQgbm90IHBhcnNlIGVuZGVkIHRoZSBjb25uZWN0aW9u
OyBzbyBkb2VzIGFuIFhtbEVycm9yIGhlcmUuCgpjbGFzcyBYbWxFcnJvciBleHRlbmRzIEVycm9y
IHt9Cgpjb25zdCBFTlRJVElFUyA9IHsgbHQ6ICc8JywgZ3Q6ICc+JywgYW1wOiAnJicsIHF1b3Q6
ICciJywgYXBvczogIiciIH07CgpmdW5jdGlvbiBkZWNvZGVFbnRpdGllcyhyYXcpIHsKICByZXR1
cm4gcmF3LnJlcGxhY2UoLyYoI3hbMC05YS1mQS1GXSt8I1swLTldK3xbQS1aYS16XSspO3wmL2cs
IChtYXRjaCwgZW50aXR5KSA9PiB7CiAgICBpZiAoIWVudGl0eSkgdGhyb3cgbmV3IFhtbEVycm9y
KCdiYXJlICYnKTsKICAgIGlmIChlbnRpdHlbMF0gPT09ICcjJykgewogICAgICBjb25zdCBjb2Rl
ID0gZW50aXR5WzFdID09PSAneCcgPyBwYXJzZUludChlbnRpdHkuc2xpY2UoMiksIDE2KSA6IHBh
cnNlSW50KGVudGl0eS5zbGljZSgxKSwgMTApOwogICAgICBpZiAoIShjb2RlID4gMCAmJiBjb2Rl
IDw9IDB4MTBmZmZmKSkgdGhyb3cgbmV3IFhtbEVycm9yKCdiYWQgY2hhcmFjdGVyIHJlZmVyZW5j
ZScpOwogICAgICByZXR1cm4gU3RyaW5nLmZyb21Db2RlUG9pbnQoY29kZSk7CiAgICB9CiAgICBp
ZiAoIShlbnRpdHkgaW4gRU5USVRJRVMpKSB0aHJvdyBuZXcgWG1sRXJyb3IoYHVua25vd24gZW50
aXR5ICR7ZW50aXR5fWApOwogICAgcmV0dXJuIEVOVElUSUVTW2VudGl0eV07CiAgfSk7Cn0KCmNv
bnN0IE5BTUUgPSAvW0EtWmEtel86XVstQS1aYS16MC05XzouXSoveTsKCmZ1bmN0aW9uIHBhcnNl
WG1sKHRleHQpIHsKICBsZXQgYXQgPSAwOwogIGNvbnN0IHNraXBNaXNjID0gKCkgPT4gewogICAg
Zm9yICg7OykgewogICAgICB3aGlsZSAoYXQgPCB0ZXh0Lmxlbmd0aCAmJiAvXHMvLnRlc3QodGV4
dFthdF0pKSBhdCArPSAxOwogICAgICBpZiAodGV4dC5zdGFydHNXaXRoKCc8PycsIGF0KSkgewog
ICAgICAgIGNvbnN0IGVuZCA9IHRleHQuaW5kZXhPZignPz4nLCBhdCArIDIpOwogICAgICAgIGlm
IChlbmQgPCAwKSB0aHJvdyBuZXcgWG1sRXJyb3IoJ3VuY2xvc2VkIGRlY2xhcmF0aW9uJyk7CiAg
ICAgICAgYXQgPSBlbmQgKyAyOwogICAgICB9IGVsc2UgaWYgKHRleHQuc3RhcnRzV2l0aCgnPCEt
LScsIGF0KSkgewogICAgICAgIGNvbnN0IGVuZCA9IHRleHQuaW5kZXhPZignLS0+JywgYXQgKyA0
KTsKICAgICAgICBpZiAoZW5kIDwgMCkgdGhyb3cgbmV3IFhtbEVycm9yKCd1bmNsb3NlZCBjb21t
ZW50Jyk7CiAgICAgICAgYXQgPSBlbmQgKyAzOwogICAgICB9IGVsc2UgcmV0dXJuOwogICAgfQog
IH07CiAgY29uc3QgcmVhZE5hbWUgPSAoKSA9PiB7CiAgICBOQU1FLmxhc3RJbmRleCA9IGF0Owog
ICAgY29uc3QgbWF0Y2ggPSBOQU1FLmV4ZWModGV4dCk7CiAgICBpZiAoIW1hdGNoKSB0aHJvdyBu
ZXcgWG1sRXJyb3IoJ25hbWUgZXhwZWN0ZWQnKTsKICAgIGF0ICs9IG1hdGNoWzBdLmxlbmd0aDsK
ICAgIHJldHVybiBtYXRjaFswXTsKICB9OwogIGNvbnN0IGVsZW1lbnQgPSAoKSA9PiB7CiAgICBp
ZiAodGV4dFthdF0gIT09ICc8JykgdGhyb3cgbmV3IFhtbEVycm9yKCdlbGVtZW50IGV4cGVjdGVk
Jyk7CiAgICBhdCArPSAxOwogICAgY29uc3Qgbm9kZSA9IHsgbmFtZTogcmVhZE5hbWUoKSwgYXR0
cmlidXRlczoge30sIGNoaWxkcmVuOiBbXSB9OwogICAgZm9yICg7OykgewogICAgICBjb25zdCBi
ZWZvcmUgPSBhdDsKICAgICAgd2hpbGUgKGF0IDwgdGV4dC5sZW5ndGggJiYgL1xzLy50ZXN0KHRl
eHRbYXRdKSkgYXQgKz0gMTsKICAgICAgaWYgKHRleHQuc3RhcnRzV2l0aCgnLz4nLCBhdCkpIHsg
YXQgKz0gMjsgcmV0dXJuIG5vZGU7IH0KICAgICAgaWYgKHRleHRbYXRdID09PSAnPicpIHsgYXQg
Kz0gMTsgYnJlYWs7IH0KICAgICAgaWYgKGF0ID09PSBiZWZvcmUpIHRocm93IG5ldyBYbWxFcnJv
cignc3BhY2UgZXhwZWN0ZWQnKTsKICAgICAgY29uc3QgbmFtZSA9IHJlYWROYW1lKCk7CiAgICAg
IHdoaWxlICgvXHMvLnRlc3QodGV4dFthdF0gfHwgJycpKSBhdCArPSAxOwogICAgICBpZiAodGV4
dFthdF0gIT09ICc9JykgdGhyb3cgbmV3IFhtbEVycm9yKCc9IGV4cGVjdGVkJyk7CiAgICAgIGF0
ICs9IDE7CiAgICAgIHdoaWxlICgvXHMvLnRlc3QodGV4dFthdF0gfHwgJycpKSBhdCArPSAxOwog
ICAgICBjb25zdCBxdW90ZSA9IHRleHRbYXRdOwogICAgICBpZiAocXVvdGUgIT09ICciJyAmJiBx
dW90ZSAhPT0gIiciKSB0aHJvdyBuZXcgWG1sRXJyb3IoJ3F1b3RlIGV4cGVjdGVkJyk7CiAgICAg
IGNvbnN0IGVuZCA9IHRleHQuaW5kZXhPZihxdW90ZSwgYXQgKyAxKTsKICAgICAgaWYgKGVuZCA8
IDApIHRocm93IG5ldyBYbWxFcnJvcigndW5jbG9zZWQgYXR0cmlidXRlJyk7CiAgICAgIG5vZGUu
YXR0cmlidXRlc1tuYW1lXSA9IGRlY29kZUVudGl0aWVzKHRleHQuc2xpY2UoYXQgKyAxLCBlbmQp
KTsKICAgICAgYXQgPSBlbmQgKyAxOwogICAgfQogICAgbGV0IHBlbmRpbmcgPSBudWxsOyAvLyBh
ZGphY2VudCBjaGFyYWN0ZXIgZGF0YSBpcyBvbmUgdGV4dCBub2RlCiAgICBjb25zdCBmbHVzaCA9
ICgpID0+IHsgaWYgKHBlbmRpbmcgIT09IG51bGwpIG5vZGUuY2hpbGRyZW4ucHVzaCh7IHRleHQ6
IHBlbmRpbmcgfSk7IHBlbmRpbmcgPSBudWxsOyB9OwogICAgZm9yICg7OykgewogICAgICBpZiAo
YXQgPj0gdGV4dC5sZW5ndGgpIHRocm93IG5ldyBYbWxFcnJvcihgdW5jbG9zZWQgPCR7bm9kZS5u
YW1lfT5gKTsKICAgICAgaWYgKHRleHQuc3RhcnRzV2l0aCgnPC8nLCBhdCkpIHsKICAgICAgICBh
dCArPSAyOwogICAgICAgIGlmIChyZWFkTmFtZSgpICE9PSBub2RlLm5hbWUpIHRocm93IG5ldyBY
bWxFcnJvcihgbWlzbWF0Y2hlZCA8LyR7bm9kZS5uYW1lfT5gKTsKICAgICAgICB3aGlsZSAoL1xz
Ly50ZXN0KHRleHRbYXRdIHx8ICcnKSkgYXQgKz0gMTsKICAgICAgICBpZiAodGV4dFthdF0gIT09
ICc+JykgdGhyb3cgbmV3IFhtbEVycm9yKCc+IGV4cGVjdGVkJyk7CiAgICAgICAgYXQgKz0gMTsK
ICAgICAgICBmbHVzaCgpOwogICAgICAgIHJldHVybiBub2RlOwogICAgICB9CiAgICAgIGlmICh0
ZXh0LnN0YXJ0c1dpdGgoJzwhW0NEQVRBWycsIGF0KSkgewogICAgICAgIGNvbnN0IGVuZCA9IHRl
eHQuaW5kZXhPZignXV0+JywgYXQgKyA5KTsKICAgICAgICBpZiAoZW5kIDwgMCkgdGhyb3cgbmV3
IFhtbEVycm9yKCd1bmNsb3NlZCBDREFUQScpOwogICAgICAgIGZsdXNoKCk7CiAgICAgICAgbm9k
ZS5jaGlsZHJlbi5wdXNoKHsgdGV4dDogdGV4dC5zbGljZShhdCArIDksIGVuZCksIGNkYXRhOiB0
cnVlIH0pOwogICAgICAgIGF0ID0gZW5kICsgMzsKICAgICAgfSBlbHNlIGlmICh0ZXh0LnN0YXJ0
c1dpdGgoJzwhLS0nLCBhdCkpIHsKICAgICAgICBjb25zdCBlbmQgPSB0ZXh0LmluZGV4T2YoJy0t
PicsIGF0ICsgNCk7CiAgICAgICAgaWYgKGVuZCA8IDApIHRocm93IG5ldyBYbWxFcnJvcigndW5j
bG9zZWQgY29tbWVudCcpOwogICAgICAgIGZsdXNoKCk7CiAgICAgICAgYXQgPSBlbmQgKyAzOwog
ICAgICB9IGVsc2UgaWYgKHRleHRbYXRdID09PSAnPCcpIHsKICAgICAgICBmbHVzaCgpOwogICAg
ICAgIG5vZGUuY2hpbGRyZW4ucHVzaChlbGVtZW50KCkpOwogICAgICB9IGVsc2UgewogICAgICAg
IGNvbnN0IGVuZCA9IHRleHQuaW5kZXhPZignPCcsIGF0KTsKICAgICAgICBjb25zdCByYXcgPSB0
ZXh0LnNsaWNlKGF0LCBlbmQgPCAwID8gdGV4dC5sZW5ndGggOiBlbmQpOwogICAgICAgIHBlbmRp
bmcgPSAocGVuZGluZyB8fCAnJykgKyBkZWNvZGVFbnRpdGllcyhyYXcpOwogICAgICAgIGF0ICs9
IHJhdy5sZW5ndGg7CiAgICAgIH0KICAgIH0KICB9OwogIHNraXBNaXNjKCk7CiAgY29uc3Qgcm9v
dCA9IGVsZW1lbnQoKTsKICBza2lwTWlzYygpOwogIGlmIChhdCAhPT0gdGV4dC5sZW5ndGgpIHRo
cm93IG5ldyBYbWxFcnJvcignY29udGVudCBhZnRlciB0aGUgcm9vdCBlbGVtZW50Jyk7CiAgcmV0
dXJuIHJvb3Q7Cn0KCi8vIGdldEVsZW1lbnRzQnlUYWdOYW1lOiB0aGUgZWxlbWVudCBpdHNlbGYg
YW5kIGl0cyBkZXNjZW5kYW50cywgaW4gZG9jdW1lbnQgb3JkZXIuCmZ1bmN0aW9uIGJ5VGFnKG5v
ZGUsIG5hbWUsIGZvdW5kID0gW10pIHsKICBpZiAobm9kZS5uYW1lID09PSBuYW1lKSBmb3VuZC5w
dXNoKG5vZGUpOwogIGZvciAoY29uc3QgY2hpbGQgb2Ygbm9kZS5jaGlsZHJlbikgaWYgKGNoaWxk
Lm5hbWUpIGJ5VGFnKGNoaWxkLCBuYW1lLCBmb3VuZCk7CiAgcmV0dXJuIGZvdW5kOwp9CgovLyBU
aGUgdmFsdWUgb2YgYW4gZWxlbWVudCdzIGZpcnN0IGNoaWxkIG5vZGUgKG51bGwgZm9yIGFuIGVs
ZW1lbnQgY2hpbGQsIGFzIGluIHRoZSBET00pLgpmdW5jdGlvbiB2YWx1ZU9mKG5vZGUpIHsKICBp
ZiAoIW5vZGUpIHRocm93IG5ldyBYbWxFcnJvcignZWxlbWVudCBtaXNzaW5nJyk7CiAgY29uc3Qg
Zmlyc3QgPSBub2RlLmNoaWxkcmVuWzBdOwogIGlmICghZmlyc3QpIHRocm93IG5ldyBYbWxFcnJv
cihgPCR7bm9kZS5uYW1lfT4gaXMgZW1wdHlgKTsKICByZXR1cm4gZmlyc3QubmFtZSA/IG51bGwg
OiBmaXJzdC50ZXh0Owp9CgovLyBJbnRlZ2VyLnBhcnNlSW50LgpmdW5jdGlvbiBpbnQodGV4dCkg
ewogIGlmICh0eXBlb2YgdGV4dCAhPT0gJ3N0cmluZycgfHwgIS9eWy0rXT9cZCskLy50ZXN0KHRl
eHQpKSB0aHJvdyBuZXcgWG1sRXJyb3IoYG5vdCBhIG51bWJlcjogJHt0ZXh0fWApOwogIGNvbnN0
IHZhbHVlID0gTnVtYmVyKHRleHQpOwogIGlmICh2YWx1ZSA+IDIxNDc0ODM2NDcgfHwgdmFsdWUg
PCAtMjE0NzQ4MzY0OCkgdGhyb3cgbmV3IFhtbEVycm9yKCdudW1iZXIgb3V0IG9mIHJhbmdlJyk7
CiAgcmV0dXJuIHZhbHVlOwp9CgpmdW5jdGlvbiB0YWdWYWx1ZShkb2MsIG5hbWUsIGluZGV4ID0g
MCkgewogIHJldHVybiB2YWx1ZU9mKGJ5VGFnKGRvYywgbmFtZSlbaW5kZXhdKTsKfQoKLy8gLS0t
LSBGcmFtZXMgLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tCi8vIEEgZnJhbWUgb2Yg
YSBnYW1lJ3Mga2V5czogPGY+PGM+Y29tcHV0ZXI8L2M+PGk+ZnJhbWU8L2k+IGFuZCwgcGVyIHBs
YXllciBuICgxIHRvIDMpLCBpdHMga2V5cyAoPHBuPiwgPHNuPikKLy8gYW5kIGEgdHJvb3AgY29t
bWFuZCAoPG1uPiB3aGF0LCA8bm4+IHdoaWNoIGhlcm8gdG8gaGlyZSwgPGluPiB3aGljaCB0cm9v
cCkuIFRoZSBnYW1lIHJlYWRzIHRoZSBmcmFtZXMgb2YKLy8gdGhlIG90aGVycyB3aXRoIGEgc2xp
cCAoQ29uc29sZS5yZWNlaXZlRGF0YSk6IHBsYXllciAyJ3MgaGlyZSBudW1iZXIgZnJvbSA8bjE+
LCBub3QgPG4yPi4gQSBjb21wdXRlcidzCi8vIHRyb29wIHBhbmVsIGNvbW1hbmRzIGZvciBpdHMg
Zmlyc3QgcGxheWVyIG9ubHksIHNvIGEgZnJhbWUgaGFzIG9uZSBjb21tYW5kIGF0IG1vc3Q7IGJ1
dCB3aGVuIHRoYXQKLy8gcGxheWVyIGlzIHBsYXllciAyIChhIGNvbXB1dGVyIHdpdGggbm8gcGxh
eWVyIDEsIGFzIHdpdGggVyBBIFMgRCksIGV2ZXJ5IG90aGVyIGdhbWUgaGlyZWQgdGhlIGZpcnN0
Ci8vIGhlcm8gb24gdGhlIGxpc3QgaW5zdGVhZCBvZiB0aGUgb25lIGNob3NlbiwgYW5kIHRoZSBm
aWdodCB3ZW50IG91dCBvZiBzdGVwICgiQmF0dGxlIiwgT1VUIE9GIFNURVAgaW4KLy8gdGhlIGpv
dXJuYWwpLiBTbyBwbGF5ZXIgMidzIG51bWJlciBnb2VzIGluIDxuMT4gdG9vLCB3aGljaCB0aGUg
Z2FtZSB0aGVuIHJlYWRzLiAoZGlzdC9wYWdlcy9oZi1kaXJlY3QuanMKLy8gZG9lcyB0aGUgc2Ft
ZSBmb3IgdGhlIGZyYW1lcyB0aGUgcGFnZXMgcGFzcyBlYWNoIG90aGVyIGRpcmVjdGx5LikKZnVu
Y3Rpb24gZml4Q29tbWFuZE51bWJlcihsaW5lKSB7CiAgaWYgKGxpbmUuaW5kZXhPZignPG0yPicp
IDwgMCB8fCBsaW5lLmluZGV4T2YoJzxuMT4nKSA+PSAwKSByZXR1cm4gbGluZTsKICBjb25zdCBu
dW1iZXIgPSAvPG4yPihbXjxdKik8XC9uMj4vLmV4ZWMobGluZSk7CiAgY29uc3QgZW5kID0gbGlu
ZS5sYXN0SW5kZXhPZignPC9mPicpOwogIGlmICghbnVtYmVyIHx8IGVuZCA8IDApIHJldHVybiBs
aW5lOwogIHJldHVybiBgJHtsaW5lLnNsaWNlKDAsIGVuZCl9PG4xPiR7bnVtYmVyWzFdfTwvbjE+
JHtsaW5lLnNsaWNlKGVuZCl9YDsKfQoKLy8gLS0tLSBBIHJvb20gLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tCgpmdW5jdGlvbiBuZXdNYW4oKSB7IC8vIGFzCiAgcmV0dXJuIHsgY2xp
ZW50OiAtMSwgY29udHJvbGxlcjogLTEsIHRlYW06IDAsIGxldmVsOiAxLCBjaGFyOiAnJywgcmFu
ZG9tOiB0cnVlLCBleGlzdHM6IGZhbHNlLCBjb21tYW5kZXI6IC0xIH07Cn0KCmZ1bmN0aW9uIG5l
d1Nsb3QoKSB7IC8vIFIKICBjb25zdCBsZXZlbHMgPSBuZXcgQXJyYXkoMzApLmZpbGwoMCk7CiAg
bGV2ZWxzWzBdID0gbGV2ZWxzWzFdID0gbGV2ZWxzWzJdID0gMTsKICByZXR1cm4gewogICAgbmFt
ZTogJycsIHBsYXllcnM6IFsnJywgJycsICcnXSwgbGV2ZWxzLCBjYzogJycsIGNvdW50cnk6ICcn
LCBvbmxpbmU6IGZhbHNlLCBoYXNQbGF5ZXI6IGZhbHNlLCBwYXVzZWQ6IGZhbHNlLAogICAgY29u
bmVjdGlvbjogbnVsbCwgcGFnZTogJ1dBSVRST09NJywgZmlnaHRpbmc6IGZhbHNlLCBsYXRlbmN5
OiAwLCBsYXRlbmN5U2hvd246IDAsIGxhdGVuY3lUYXJnZXQ6IDAsCiAgICBzdGFydGVkOiBmYWxz
ZSwgbGFzdFBhY2tldDogLTEsIGxlZnRGcmFtZTogLTEsIGZyYW1lczogbmV3IEFycmF5KEZSQU1F
U19LRVBUKSwgbGFzdE1lc3NhZ2U6IDAsIGxhc3RBY3RpdmU6IDAsCiAgICBzdGVwczogW10sIHRp
bWVzOiBbXSwgLy8gd2hhdCB0aGlzIGdhbWUgcmVwb3J0ZWQgbGF0ZWx5OiBbZnJhbWUsIHJhbmRv
bSBudW1iZXJzIHVzZWRdIGV2ZXJ5IDIwIGZyYW1lcywgYW5kIGl0cyA8dD4gdmFsdWVzCiAgICBh
ZG1pbjogZmFsc2UsIGZsdXNoZXM6IDAsCiAgfTsKfQoKY29uc3Qgc2xlZXAgPSAobXMpID0+IG5l
dyBQcm9taXNlKChyZXNvbHZlKSA9PiBzZXRUaW1lb3V0KHJlc29sdmUsIG1zKSk7CgpjbGFzcyBI
ZlJvb20gewogIGNvbnN0cnVjdG9yKHsgbnVtYmVyLCBuYW1lLCBkZXNjcmlwdGlvbiA9ICcnLCBj
YyA9ICdWTicsIGxpbWl0ID0gQ0xJRU5UUywgcmFuZG9tID0gTWF0aC5yYW5kb20sIGxvZyA9ICgp
ID0+IHt9IH0pIHsKICAgIHRoaXMubnVtYmVyID0gbnVtYmVyOwogICAgdGhpcy5uYW1lID0gbmFt
ZTsgLy8gTWFpbi56CiAgICB0aGlzLmRlc2NyaXB0aW9uID0gZGVzY3JpcHRpb247IC8vIE1haW4u
QQogICAgdGhpcy5jYyA9IGNjOyAvLyBNYWluLkUKICAgIHRoaXMubGltaXQgPSBNYXRoLm1pbihD
TElFTlRTLCBNYXRoLm1heCgyLCBsaW1pdCkpOyAvLyBNYWluLk8KICAgIHRoaXMucGFzc3dvcmQg
PSAnJzsgLy8gTWFpbi5DIC8gTWFpbi5EIChyb29tcyBoZXJlIGhhdmUgbm9uZSkKICAgIHRoaXMu
bGF0ZW5jeUxpbWl0ID0gLTE7IC8vIE1haW4uYUoKICAgIHRoaXMuYWZrTWludXRlcyA9IC0xOyAv
LyBNYWluLmFMCiAgICB0aGlzLnJhbmRvbSA9IHJhbmRvbTsKICAgIHRoaXMubG9nID0gbG9nOwog
ICAgdGhpcy5zbG90cyA9IEFycmF5LmZyb20oeyBsZW5ndGg6IFNMT1RTIH0sIG5ld1Nsb3QpOyAv
LyBNYWluLmFwCiAgICB0aGlzLnNsb3RzW0hPU1RfU0xPVF0ubmFtZSA9ICc8Zm9udCBjb2xvcj0i
I0NDRkZGRiI+Um9vbSBIb3N0PC9mb250Pic7CiAgICB0aGlzLm1lbiA9IFtdOyAvLyBNYWluLmFx
CiAgICB0aGlzLmNvbm5lY3RlZCA9IDA7IC8vIE1haW4uTQogICAgdGhpcy5jb25uZWN0aW9ucyA9
IG5ldyBTZXQoKTsKICAgIC8vIGguYSwgaC5iOiB0aGUgcmFuZG9tIHRhYmxlIGFuZCBpdHMgc3Rh
cnRpbmcgcG9pbnQsIHRoZSBzYW1lIGZvciBldmVyeSBnYW1lIGluIHRoZSByb29tLgogICAgdGhp
cy50YWJsZSA9IEFycmF5LmZyb20oeyBsZW5ndGg6IDUwMDAgfSwgKCkgPT4gdGhpcy5uZXh0SW50
KDEwMDAwKSk7CiAgICB0aGlzLnNlZWQgPSB0aGlzLm5leHRJbnQoNTAwMCk7CiAgICAvLyBUaGUg
am91cm5hbDogd2hhdCBoYXBwZW5lZCBpbiB0aGlzIHJvb20gbGF0ZWx5LCBmb3IgdGhlIGFkbWlu
IHBhZ2UgKGhmLmpzIC9hZG1pbi9hcGkvaGYtam91cm5hbCkuIEpvaW5zLAogICAgLy8gbGVhdmVz
LCBmaWdodHMsIHBhdXNlcywgYW5kIHdoZW4gYSBmaWdodCBnb2VzIG91dCBvZiBzdGVwLCBldmVy
eXRoaW5nIHRoZSB0d28gZ2FtZXMgcmVwb3J0ZWQgYXJvdW5kIHRoYXQKICAgIC8vIGZyYW1lLCBz
byB0aGF0IHRoZSBjYXVzZSBjYW4gYmUgbG9va2VkIGZvciBhZnRlcndhcmRzLgogICAgdGhpcy5q
b3VybmFsID0gW107CiAgICB0aGlzLndpblJlcG9ydGVkID0gZmFsc2U7IC8vIGguYwogICAgdGhp
cy5maWdodHMgPSAwOyAvLyBmaWdodHMgYmVndW4sIG51bWJlcmVkIGZvciB0aGUgcGFnZXMgdGhh
dCBwYXNzIGZyYW1lcyBkaXJlY3RseSAoYW5ub3VuY2VGaWdodCkKICAgIHRoaXMuYnVpbGQgPSBu
dWxsOyAvLyB0aGUgYnVpbGQgb2YgdGhlIGdhbWVzIGluIHRoZSByb29tIChhY2NlcHRzQnVpbGQp
CiAgICB0aGlzLnN0ZXBzID0gbmV3IE1hcCgpOyAvLyBmcmFtZSAtPiB0aGUgcmFuZG9tIG51bWJl
cnMgdXNlZCBieSB0aGVuLCBhcyB0aGUgZmlyc3QgZ2FtZSByZXBvcnRlZCBpdAogICAgdGhpcy5v
dXRPZlN0ZXAgPSBmYWxzZTsKICAgIHRoaXMuc3RhcnRpbmcgPSBmYWxzZTsgLy8gTWFpbi5yOiBh
IGZpZ2h0IGlzIHN0YXJ0aW5nOyBmcmFtZXMgd2FpdCB1bnRpbCBldmVyeSBnYW1lIGhhcyBzdGFy
dGVkCiAgICB0aGlzLmNvdW50ZG93biA9IHsgb246IGZhbHNlLCBjb3VudDogQ09VTlRET1dOLCBh
Y3Rpb246ICcnIH07IC8vIFQuYSwgVC5iLCBULmQKICAgIHRoaXMuZmlnaHRpbmdOb3cgPSBmYWxz
ZTsgLy8gTWFpbi5hbQogICAgdGhpcy5tb2RlID0gJ1dBSVRST09NJzsgLy8gTWFpbi5hawogICAg
dGhpcy5wYWdlID0gJ1dBSVRST09NJzsgLy8gTWFpbi5hbAogICAgdGhpcy5wcmV2aW91c1BhZ2Ug
PSAnJzsgLy8gTWFpbi5hbgogICAgdGhpcy5zdG9yeSA9IDA7IC8vIE1haW4uYW8KICAgIHRoaXMu
YmF0dGxlVHlwZSA9IDExMTE7IC8vIE1haW4uYUMKICAgIHRoaXMucHJlc2V0ID0gLTE7IC8vIE1h
aW4uYUQKICAgIHRoaXMudGVhbXMgPSA0OyAvLyBNYWluLmFFCiAgICB0aGlzLnRlYW1NYXAgPSBb
MCwgMSwgMiwgM107IC8vIE1haW4uYUYKICAgIHRoaXMucmVzZXQoKTsKICAgIHRoaXMuY2xvc2Vk
ID0gZmFsc2U7CiAgICB0aGlzLnRpbWVycyA9IFtdOwogICAgLy8gVGhlIG9yaWdpbmFsJ3MgdGhy
ZWFkczogdGhlIGNvdW50ZG93biAoVCwgZXZlcnkgMTAwIG1zKSwgZnJhbWUgc2VuZGluZyAoYXYs
IGV2ZXJ5IDEwIG1zKSBhbmQKICAgIC8vIHRoZSB3YXRjaGRvZyB0aGF0IHBpbmdzIGFuZCB0aW1l
cyBvdXQgZ2FtZXMgKGFBLCBldmVyeSAyIHMgYWZ0ZXIgMTAgcykuCiAgICB0aGlzLmNvdW50ZG93
blRpbWVyID0gc2V0VGltZW91dCgoKSA9PiB0aGlzLmNvdW50ZG93blRpY2soKSwgMTAwKTsKICAg
IHRoaXMudGltZXJzLnB1c2goc2V0SW50ZXJ2YWwoKCkgPT4gdGhpcy5mbHVzaFRpY2soKSwgMTAp
KTsKICAgIHRoaXMud2F0Y2hkb2dTdGFydCA9IHNldFRpbWVvdXQoKCkgPT4geyB0aGlzLnRpbWVy
cy5wdXNoKHNldEludGVydmFsKCgpID0+IHRoaXMud2F0Y2hkb2coKSwgMjAwMCkpOyB9LCAxMDAw
MCk7CiAgICBmb3IgKGNvbnN0IHRpbWVyIG9mIHRoaXMudGltZXJzKSBpZiAodGltZXIudW5yZWYp
IHRpbWVyLnVucmVmKCk7CiAgfQoKICBuZXh0SW50KGJvdW5kKSB7IHJldHVybiBNYXRoLmZsb29y
KHRoaXMucmFuZG9tKCkgKiBib3VuZCk7IH0KCiAgY2xvc2UoKSB7CiAgICB0aGlzLmNsb3NlZCA9
IHRydWU7CiAgICBjbGVhclRpbWVvdXQodGhpcy5jb3VudGRvd25UaW1lcik7CiAgICBjbGVhclRp
bWVvdXQodGhpcy53YXRjaGRvZ1N0YXJ0KTsKICAgIGZvciAoY29uc3QgdGltZXIgb2YgdGhpcy50
aW1lcnMpIGNsZWFySW50ZXJ2YWwodGltZXIpOwogICAgZm9yIChjb25zdCBjb25uZWN0aW9uIG9m
IFsuLi50aGlzLmNvbm5lY3Rpb25zXSkgY29ubmVjdGlvbi5jbG9zZSgpOwogIH0KCiAgLy8gTWFp
bi5rOiB0aGUgc2V0dGluZ3MgYW5kIHRoZSBtZW4gYSByb29tIHN0YXJ0cyB3aXRoLgogIHJlc2V0
KCkgewogICAgdGhpcy5hbGxvd0pvaW5XaGVuRmlnaHRpbmcgPSB0cnVlOyAvLyBNYWluLlYKICAg
IHRoaXMucGlja011c2ljKCk7CiAgICB0aGlzLm11c2ljUmFuZG9tID0gdHJ1ZTsgLy8gTWFpbi5Y
CiAgICB0aGlzLm11bHRpcGxhbmUgPSB0cnVlOyAvLyBNYWluLmFiCiAgICB0aGlzLmJhY2tncm91
bmQgPSAncm9vbTEnOyAvLyBNYWluLlkKICAgIHRoaXMuYmFja2dyb3VuZENob3NlbiA9ICdyb29t
MSc7IC8vIE1haW4uWgogICAgdGhpcy5iYWNrZ3JvdW5kUmFuZG9tID0gZmFsc2U7IC8vIE1haW4u
VwogICAgdGhpcy5ob3JzZXMgPSAwOyAvLyBNYWluLmFjCiAgICB0aGlzLmdpYW50T2JqZWN0cyA9
IDA7IC8vIE1haW4uYWQKICAgIHRoaXMuZGlmZmljdWx0eSA9IDA7IC8vIE1haW4uYWUKICAgIHRo
aXMubm9ybWFsaXplTGV2ZWwgPSAxOyAvLyBNYWluLmFpCiAgICB0aGlzLmRpbm9zYXVycyA9IDA7
IC8vIE1haW4uYWoKICAgIHRoaXMudGVzdFRyb29wcyA9IDA7IC8vIE1haW4uYWYKICAgIHRoaXMu
c29sZGllck51bWJlciA9IDE7IC8vIE1haW4uYWcKICAgIHRoaXMuc29sZGllclJlc2VydmVkID0g
MTsgLy8gTWFpbi5haAogICAgdGhpcy5zdG9yeSA9IDA7CiAgICB0aGlzLm1vZGUgPSAnV0FJVFJP
T00nOwogICAgdGhpcy5wYWdlID0gJ1dBSVRST09NJzsKICAgIHRoaXMucHJldmlvdXNQYWdlID0g
Jyc7CiAgICB0aGlzLm1lbiA9IEFycmF5LmZyb20oeyBsZW5ndGg6IE1FTiB9LCBuZXdNYW4pOwog
IH0KCiAgLy8gQSBjb21wdXRlciBwbGF5ZXIncyBsZXZlbCB3aXRoIGEgY2hhcmFjdGVyOiB0aGUg
YmVzdCBhIHBsYXllciBpbiB0aGUgcm9vbSBoYXMsIGVsc2UgdGhlIGdhbWUncyBoaWdoZXN0Lgog
IGNvbXB1dGVyTGV2ZWwoY2hhcmFjdGVyKSB7CiAgICBsZXQgbGV2ZWwgPSAwOwogICAgZm9yIChj
b25zdCBzbG90IG9mIHRoaXMub25saW5lKCkpIGlmIChzbG90LmxldmVsc1tjaGFyYWN0ZXJdID4g
bGV2ZWwpIGxldmVsID0gc2xvdC5sZXZlbHNbY2hhcmFjdGVyXTsKICAgIHJldHVybiBsZXZlbCA+
IDAgPyBsZXZlbCA6IE1BWF9MRVZFTDsKICB9CgogIC8vIFdoZXRoZXIgYSBnYW1lIG9mIHRoaXMg
YnVpbGQgKGl0cyBtb3ZpZSBhbmQgUnVmZmxlLCBhcyB0aGUgcGFnZSByZXBvcnRzIHRoZW0pIG1h
eSBqb2luOiB0aGUgc2FtZSBhcwogIC8vIHRoZSBnYW1lcyBpbiB0aGUgcm9vbSwgd2hvc2Ugc2lt
dWxhdGlvbnMgbXVzdCBtYXRjaCBzdGVwIGZvciBzdGVwLgogIGFjY2VwdHNCdWlsZChidWlsZCkg
ewogICAgaWYgKCF0aGlzLm9ubGluZSgpLmxlbmd0aCkgdGhpcy5idWlsZCA9IGJ1aWxkOwogICAg
cmV0dXJuIHRoaXMuYnVpbGQgPT09IGJ1aWxkOwogIH0KCiAgLy8gRXZlcnkgZ2FtZSByZXBvcnRz
LCBldmVyeSAyMCBmcmFtZXMsIGhvdyBtYW55IHJhbmRvbSBudW1iZXJzIGl0IGhhcyB1c2VkIHNv
IGZhciAoPHJwYz4pOyBnYW1lcyB0aGF0CiAgLy8gZGlmZmVyIG5vIGxvbmdlciBzaG93IHRoZSBz
YW1lIGZpZ2h0LiBUaGUgb3JpZ2luYWwgcGFzc2VkIHRoZXNlIG9uIGFuZCB0aGUgZ2FtZXMgdGhl
bXNlbHZlcyBjbG9zZWQKICAvLyB0aGUgY29ubmVjdGlvbiBvbiBhIGRpZmZlcmVuY2UgKCJTeW5j
aHJvbml6YXRpb24gZXJyb3IiKSwgd2hpY2ggdGhyZXcgZXZlcnlvbmUgb3V0IG9mIHRoZSByb29t
OyBoZXJlCiAgLy8gdGhlIHNlcnZlciBjb21wYXJlcyB0aGVtIGFuZCBlbmRzIHRoZSBmaWdodCBp
bnN0ZWFkLCBiYWNrIHRvIHRoZSBtZW51cywgd2l0aCBldmVyeW9uZSBzdGlsbCBpbi4KICBjaGVj
a1N0ZXAoaW5kZXgsIGZyYW1lLCB1c2VkKSB7CiAgICBpZiAoIXRoaXMuZmlnaHRpbmdOb3cgfHwg
dGhpcy5vdXRPZlN0ZXApIHJldHVybjsKICAgIGNvbnN0IHNsb3QgPSB0aGlzLnNsb3RzW2luZGV4
XTsKICAgIHNsb3Quc3RlcHMucHVzaChbZnJhbWUsIHVzZWRdKTsKICAgIGlmIChzbG90LnN0ZXBz
Lmxlbmd0aCA+IDYwKSBzbG90LnN0ZXBzLnNoaWZ0KCk7CiAgICBjb25zdCBzZWVuID0gdGhpcy5z
dGVwcy5nZXQoZnJhbWUpOwogICAgaWYgKCFzZWVuKSB7CiAgICAgIHRoaXMuc3RlcHMuc2V0KGZy
YW1lLCB7IHVzZWQsIGZyb206IGluZGV4IH0pOwogICAgICBpZiAodGhpcy5zdGVwcy5zaXplID4g
NjQpIHRoaXMuc3RlcHMuZGVsZXRlKHRoaXMuc3RlcHMua2V5cygpLm5leHQoKS52YWx1ZSk7CiAg
ICAgIHJldHVybjsKICAgIH0KICAgIGlmIChzZWVuLnVzZWQgPT09IHVzZWQpIHJldHVybjsKICAg
IHRoaXMub3V0T2ZTdGVwID0gdHJ1ZTsKICAgIHRoaXMubG9nKGBoZiByb29tICR7dGhpcy5udW1i
ZXJ9OiBnYW1lcyAke3NlZW4uZnJvbX0gYW5kICR7aW5kZXh9IG91dCBvZiBzdGVwIGF0IGZyYW1l
ICR7ZnJhbWV9OiBlbmRpbmcgdGhlIGZpZ2h0YCk7CiAgICB0aGlzLmpvdE91dE9mU3RlcChzZWVu
LmZyb20sIGluZGV4LCBmcmFtZSk7CiAgICBmb3IgKGNvbnN0IHNsb3Qgb2YgdGhpcy5vbmxpbmUo
KSkgewogICAgICBzbG90LmNvbm5lY3Rpb24ubm90aWNlKCdIYWkgbWF5IGtob25nIGNvbiBraG9w
IG5oYXUgKGRlc3luYyk6IHRyYW4gZGF1IGR1bmcgbGFpLiBCYW0gTmV4dCByb2kgU3RhcnQgRmln
aHQhIGRlIGRhbmggbGFpLicpOwogICAgfQogICAgY29uc3QgY291bnRkb3duID0gdGhpcy5jb3Vu
dGRvd247CiAgICBjb3VudGRvd24ub24gPSB0cnVlOwogICAgY291bnRkb3duLmFjdGlvbiA9ICdx
dWl0Z2FtZSc7CiAgICBjb3VudGRvd24uY291bnQgPSAxOwogIH0KCiAgLy8gLS0tLSBEaXJlY3Qg
bGlua3MgKGRpc3QvcGFnZXMvaGYtZGlyZWN0LmpzKTogcGFnZXMgdGhhdCBzYXkgc28gKGRpcmVj
dD0xKSBhbHNvIHBhc3MgdGhlaXIgZ2FtZSdzIGZyYW1lcwogIC8vIHN0cmFpZ2h0IHRvIHRoZSBv
dGhlciBwYWdlcyBvZiB0aGUgcm9vbSBvdmVyIFdlYlJUQywgYW5kIGVhY2ggZ2FtZSB0YWtlcyB3
aGljaGV2ZXIgY29weSBvZiBhIGZyYW1lCiAgLy8gY29tZXMgZmlyc3Q7IGV2ZXJ5dGhpbmcgZWxz
ZSwgYW5kIGV2ZXJ5IGZyYW1lIHRvbywgc3RpbGwgZ29lcyB0aHJvdWdoIGhlcmUgYXMgYmVmb3Jl
LiBUaGUgcm9vbSB0ZWxscwogIC8vIHRoZXNlIHBhZ2VzIHdobyBlbHNlIGlzIGluIGl0LCBwYXNz
ZXMgb24gd2hhdCB0aGV5IG5lZWQgdG8gc2V0IHVwIGEgbGluaywgYW5kIG51bWJlcnMgdGhlIGZp
Z2h0cywgc28KICAvLyB0aGF0IGEgcGFnZSBuZXZlciB0YWtlcyBhIGZyYW1lIG9mIGFub3RoZXIg
ZmlnaHQuCgogIC8vIFRoZSBnYW1lIHdpdGggdGhpcyBjb25uZWN0aW9uIGlkIGFtb25nIHRob3Nl
IGluIHRoZSByb29tIHRoYXQgcGFzcyBmcmFtZXMgZGlyZWN0bHkuCiAgZGlyZWN0UGVlcihpZCkg
ewogICAgZm9yIChjb25zdCBzbG90IG9mIHRoaXMub25saW5lKCkpIGlmIChzbG90LmNvbm5lY3Rp
b24uZGlyZWN0ICYmIHNsb3QuY29ubmVjdGlvbi5pZCA9PT0gaWQpIHJldHVybiBzbG90LmNvbm5l
Y3Rpb247CiAgICByZXR1cm4gbnVsbDsKICB9CgogIC8vIEVhY2ggc3VjaCBwYWdlIGxlYXJucyB0
aGUgb3RoZXJzICh3aGVuIHRoZSBnYW1lcyBpbiB0aGUgcm9vbSBjaGFuZ2UpLCB0byBsaW5rIHdp
dGggdGhlbS4KICBhbm5vdW5jZVBlZXJzKCkgewogICAgY29uc3QgZ2FtZXMgPSB0aGlzLm9ubGlu
ZSgpLm1hcCgoc2xvdCkgPT4gc2xvdC5jb25uZWN0aW9uKS5maWx0ZXIoKGNvbm5lY3Rpb24pID0+
IGNvbm5lY3Rpb24uZGlyZWN0KTsKICAgIGZvciAoY29uc3QgY29ubmVjdGlvbiBvZiBnYW1lcykg
ewogICAgICBjb25uZWN0aW9uLnNheSh7IHQ6ICdwZWVycycsIGNpZDogY29ubmVjdGlvbi5pbmRl
eCwgcGVlcnM6IGdhbWVzLmZpbHRlcigob3RoZXIpID0+IG90aGVyICE9PSBjb25uZWN0aW9uKQog
ICAgICAgIC5tYXAoKG90aGVyKSA9PiAoeyBpZDogb3RoZXIuaWQsIGNpZDogb3RoZXIuaW5kZXgs
IG5hbWU6IG90aGVyLm5hbWUgfSkpIH0pOwogICAgfQogIH0KCiAgLy8gQSBmaWdodCBiZWdpbnMg
KGp1c3QgYmVmb3JlIDxhbGxzdGFydGVkZ2FtZT4pOiBpdHMgbnVtYmVyIGFuZCB0aGUgcGFnZXMg
ZmlnaHRpbmcgaW4gaXQ7IGluIHRoZSBqb3VybmFsLAogIC8vIHRoZSBkaXJlY3QgbGlua3MgaXQg
bWF5IHVzZS4KICBhbm5vdW5jZUZpZ2h0KCkgewogICAgdGhpcy5maWdodHMgKz0gMTsKICAgIGNv
bnN0IGZpZ2h0aW5nID0gdGhpcy5vbmxpbmUoKS5maWx0ZXIoKHNsb3QpID0+IHNsb3QucGFnZSAh
PT0gJ1dBSVRST09NJykubWFwKChzbG90KSA9PiBzbG90LmNvbm5lY3Rpb24pOwogICAgY29uc3Qg
aWRzID0gZmlnaHRpbmcuZmlsdGVyKChjb25uZWN0aW9uKSA9PiBjb25uZWN0aW9uLmRpcmVjdCku
bWFwKChjb25uZWN0aW9uKSA9PiBjb25uZWN0aW9uLmlkKTsKICAgIGZvciAoY29uc3Qgc2xvdCBv
ZiB0aGlzLm9ubGluZSgpKSBzbG90LmNvbm5lY3Rpb24uc2F5KHsgdDogJ2ZpZ2h0JywgbjogdGhp
cy5maWdodHMsIGlkcyB9KTsKICAgIGlmIChmaWdodGluZy5sZW5ndGggPCAyKSByZXR1cm47CiAg
ICBjb25zdCBsaW5rcyA9IFtdOwogICAgZm9yIChjb25zdCBhIG9mIGZpZ2h0aW5nKSB7CiAgICAg
IGZvciAoY29uc3QgYiBvZiBmaWdodGluZykgewogICAgICAgIGlmIChhLmluZGV4ID49IGIuaW5k
ZXggfHwgIShhLmxpbmtzLmhhcyhiLmlkKSB8fCBiLmxpbmtzLmhhcyhhLmlkKSkpIGNvbnRpbnVl
OwogICAgICAgIGNvbnN0IG1zID0gW2EubGlua3MuZ2V0KGIuaWQpLCBiLmxpbmtzLmdldChhLmlk
KV0uZmlsdGVyKE51bWJlci5pc0Zpbml0ZSk7CiAgICAgICAgbGlua3MucHVzaChgJHthLm5hbWV9
LSR7Yi5uYW1lfSR7bXMubGVuZ3RoID8gYCAke01hdGgubWluKC4uLm1zKX0gbXNgIDogJyd9YCk7
CiAgICAgIH0KICAgIH0KICAgIHRoaXMuam90KGBmaWdodCAke3RoaXMuZmlnaHRzfTogZGlyZWN0
IGxpbmtzICR7bGlua3Muam9pbignLCAnKSB8fCAnbm9uZSd9YCk7CiAgfQoKICAvLyBBIGxpbmUg
aW4gdGhlIHJvb20ncyBqb3VybmFsIChrZXB0OiB0aGUgbGFzdCA0MDApLgogIGpvdCh0ZXh0KSB7
CiAgICBjb25zdCBzdGFtcCA9IG5ldyBEYXRlKCkudG9JU09TdHJpbmcoKS5zbGljZSgwLCAxOSku
cmVwbGFjZSgnVCcsICcgJyk7CiAgICB0aGlzLmpvdXJuYWwucHVzaChgJHtzdGFtcH0gJHt0ZXh0
fWApOwogICAgaWYgKHRoaXMuam91cm5hbC5sZW5ndGggPiA0MDApIHRoaXMuam91cm5hbC5zcGxp
Y2UoMCwgdGhpcy5qb3VybmFsLmxlbmd0aCAtIDQwMCk7CiAgfQoKICAvLyBUaGUgZmlnaHQgYXMg
aXQgd2FzIHNldCB1cCwgZm9yIHRoZSBqb3VybmFsLgogIGRlc2NyaWJlRmlnaHQoKSB7CiAgICBj
b25zdCBtZW4gPSB0aGlzLm1lbi5maWx0ZXIoKG1hbikgPT4gbWFuLmV4aXN0cykubWFwKChtYW4s
IGspID0+IHsKICAgICAgY29uc3Qgd2hvID0gbWFuLmNsaWVudCA+PSAwID8gYCR7dGhpcy5zbG90
c1ttYW4uY2xpZW50XS5uYW1lfS9QJHttYW4uY29udHJvbGxlciArIDF9YCA6IChtYW4uY29tbWFu
ZGVyID49IDAgPyBgc29sZGllciBvZiAke21hbi5jb21tYW5kZXJ9YCA6ICdjb21wdXRlcicpOwog
ICAgICByZXR1cm4gYCR7bWFuLmNoYXIgfHwgJz8nfSBsdiR7bWFuLmxldmVsfSB0ZWFtJHttYW4u
dGVhbX0gKCR7d2hvfSlgOwogICAgfSk7CiAgICByZXR1cm4gYCR7dGhpcy5tb2RlfSR7dGhpcy5t
b2RlID09PSAnQkFUVExFTU9ERScgPyAnICcgKyB0aGlzLmJhdHRsZVR5cGUgOiAnJ30gZGlmZmlj
dWx0eSAke3RoaXMuZGlmZmljdWx0eX0gbm9ybWFsaXplICR7dGhpcy5ub3JtYWxpemVMZXZlbH1g
CiAgICAgICsgYCBkaW5vc2F1cnMgJHt0aGlzLmRpbm9zYXVyc30gYmFja2dyb3VuZCAke3RoaXMu
YmFja2dyb3VuZH07IG1lbjogJHttZW4uam9pbignLCAnKX07IGxhdGVuY2llczogJHt0aGlzLnBl
b3BsZSgpfWA7CiAgfQoKICAvLyBXaGF0IGJvdGggZ2FtZXMgcmVwb3J0ZWQgYXJvdW5kIHRoZSBm
cmFtZSB0aGV5IHdlbnQgb3V0IG9mIHN0ZXA6IHRoZWlyIHJhbmRvbSBjb3VudHMgKGV2ZXJ5IDIw
IGZyYW1lcyksCiAgLy8gdGhlaXIgPHQ+IHRpbWluZyByZXBvcnRzICg1OTQwID0gZnVsbCBzcGVl
ZCksIGFuZCB0aGUga2V5IGZyYW1lcyB0aGV5IHNlbnQganVzdCBiZWZvcmUuCiAgam90T3V0T2ZT
dGVwKGEsIGIsIGZyYW1lKSB7CiAgICB0aGlzLmpvdChgT1VUIE9GIFNURVAgYXQgZnJhbWUgJHtm
cmFtZX06ICR7dGhpcy5zbG90c1thXS5uYW1lfSAoZ2FtZSAke2F9KSBhbmQgJHt0aGlzLnNsb3Rz
W2JdLm5hbWV9IChnYW1lICR7Yn0pOyAke3RoaXMuZGVzY3JpYmVGaWdodCgpfWApOwogICAgZm9y
IChjb25zdCBpbmRleCBvZiBbYSwgYl0pIHsKICAgICAgY29uc3Qgc2xvdCA9IHRoaXMuc2xvdHNb
aW5kZXhdOwogICAgICBjb25zdCBzdGVwcyA9IHNsb3Quc3RlcHMuc2xpY2UoLTEyKS5tYXAoKFtm
LCB1c2VkXSkgPT4gYCR7Zn06JHt1c2VkfWApLmpvaW4oJyAnKTsKICAgICAgdGhpcy5qb3QoYCAg
Z2FtZSAke2luZGV4fSAke3Nsb3QubmFtZX06IGxhdGVuY3kgJHtzbG90LmxhdGVuY3l9IGxhc3Qg
cGFja2V0ICR7c2xvdC5sYXN0UGFja2V0fSBwYXVzZWQgJHtzbG90LnBhdXNlZH07IHJhbmRvbSBj
b3VudHMgJHtzdGVwc307IHQgJHtzbG90LnRpbWVzLnNsaWNlKC04KS5qb2luKCcgJyl9YCk7CiAg
ICAgIGNvbnN0IGxpbmVzID0gW107CiAgICAgIGZvciAobGV0IGYgPSBNYXRoLm1heCgwLCBmcmFt
ZSAtIDQ0KTsgZiA8PSBNYXRoLm1pbihzbG90Lmxhc3RQYWNrZXQsIGZyYW1lICsgNCk7IGYgKz0g
MSkgewogICAgICAgIGNvbnN0IGxpbmUgPSBzbG90LmZyYW1lc1tmICUgRlJBTUVTX0tFUFRdOwog
ICAgICAgIGlmICghbGluZSkgY29udGludWU7CiAgICAgICAgY29uc3QgYm9keSA9IGxpbmUucmVw
bGFjZSgvXjxmPjxjPlxkKzxcL2M+PGk+KFxkKyk8XC9pPi8sICckMSAnKS5yZXBsYWNlKC88XC9m
PiQvLCAnJyk7CiAgICAgICAgaWYgKCEvXlxkKyAoPHMxPltAXl08XC9zMT4pPyQvLnRlc3QoYm9k
eSkgfHwgLzxtXGQ+Ly50ZXN0KGJvZHkpKSBsaW5lcy5wdXNoKGJvZHkpOwogICAgICB9CiAgICAg
IHRoaXMuam90KGAgIGdhbWUgJHtpbmRleH0ga2V5IGZyYW1lcyAke2ZyYW1lIC0gNDR9Li4ke2Zy
YW1lICsgNH0gKG9ubHkgdGhvc2Ugd2l0aCBjaGFuZ2VzKTogJHtsaW5lcy5qb2luKCcgfCAnKSB8
fCAnbm9uZSd9YCk7CiAgICB9CiAgfQoKICBwaWNrQmFja2dyb3VuZCgpIHsgdGhpcy5iYWNrZ3Jv
dW5kID0gQkFDS0dST1VORFNbdGhpcy5uZXh0SW50KEJBQ0tHUk9VTkRTLmxlbmd0aCldOyB9IC8v
IE1haW4uYQogIHBpY2tNdXNpYygpIHsgdGhpcy5tdXNpYyA9IE1VU0lDW3RoaXMubmV4dEludChN
VVNJQy5sZW5ndGgpXTsgfSAvLyBNYWluLmIKCiAgLy8gTWFpbi5mOiBjb3VudHMgdGhlIGNvbXB1
dGVyczsgYSByb29tIG5vYm9keSBwbGF5cyBpbiBhbnkgbW9yZSBzdGFydHMgb3Zlci4KICByZWNv
dW50KCkgewogICAgbGV0IGVtcHR5ID0gdHJ1ZTsKICAgIHRoaXMuY29ubmVjdGVkID0gMDsKICAg
IGZvciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBDTElFTlRTOyBpbmRleCArPSAxKSB7CiAgICAg
IGNvbnN0IHNsb3QgPSB0aGlzLnNsb3RzW2luZGV4XTsKICAgICAgaWYgKHNsb3Qub25saW5lKSB0
aGlzLmNvbm5lY3RlZCArPSAxOwogICAgICBpZiAodGhpcy5wYWdlID09PSAnV0FJVFJPT00nKSB7
CiAgICAgICAgaWYgKHNsb3Qub25saW5lKSBlbXB0eSA9IGZhbHNlOwogICAgICB9IGVsc2UgaWYg
KHNsb3Qub25saW5lICYmIHNsb3QucGFnZSAhPT0gJ1dBSVRST09NJykgewogICAgICAgIGVtcHR5
ID0gZmFsc2U7CiAgICAgIH0KICAgIH0KICAgIGlmIChlbXB0eSkgewogICAgICB0aGlzLnJlc2V0
KCk7CiAgICAgIHRoaXMuYnJvYWRjYXN0R2FtZVNldHRpbmcoLTEpOwogICAgICB0aGlzLmJyb2Fk
Y2FzdFNldHRpbmcoLTEpOwogICAgICB0aGlzLmJyb2FkY2FzdFN0YXR1cygpOwogICAgICB0aGlz
LmJyb2FkY2FzdE1lbigxKTsKICAgIH0KICB9CgogIG9ubGluZSgpIHsKICAgIGNvbnN0IGxpc3Qg
PSBbXTsKICAgIGZvciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBDTElFTlRTOyBpbmRleCArPSAx
KSBpZiAodGhpcy5zbG90c1tpbmRleF0ub25saW5lKSBsaXN0LnB1c2godGhpcy5zbG90c1tpbmRl
eF0pOwogICAgcmV0dXJuIGxpc3Q7CiAgfQoKICBicm9hZGNhc3QodGV4dCkgeyBmb3IgKGNvbnN0
IHNsb3Qgb2YgdGhpcy5vbmxpbmUoKSkgc2xvdC5jb25uZWN0aW9uLnNlbmQodGV4dCk7IH0gLy8g
aC5hKFN0cmluZykKICBicm9hZGNhc3RMaXN0KGpvaW5lZCwgcXVpdCkgeyBmb3IgKGNvbnN0IHNs
b3Qgb2YgdGhpcy5vbmxpbmUoKSkgc2xvdC5jb25uZWN0aW9uLnNlbmRMaXN0KGpvaW5lZCwgcXVp
dCk7IH0gLy8gaC5hKGludCwgaW50KQogIGJyb2FkY2FzdFNldHRpbmcoY2lkKSB7IGZvciAoY29u
c3Qgc2xvdCBvZiB0aGlzLm9ubGluZSgpKSBzbG90LmNvbm5lY3Rpb24uc2VuZFNldHRpbmcoY2lk
KTsgfSAvLyBoLmIoaW50KQogIGJyb2FkY2FzdEdhbWVTZXR0aW5nKGNpZCkgeyBmb3IgKGNvbnN0
IHNsb3Qgb2YgdGhpcy5vbmxpbmUoKSkgc2xvdC5jb25uZWN0aW9uLnNlbmRHYW1lU2V0dGluZyhj
aWQpOyB9IC8vIGguYyhpbnQpCiAgYnJvYWRjYXN0U3RhdHVzKCkgeyAvLyBoLmUKICAgIGZvciAo
Y29uc3Qgc2xvdCBvZiB0aGlzLm9ubGluZSgpKSB7CiAgICAgIHNsb3QuY29ubmVjdGlvbi5zZW5k
KGA8c3RhdHVzPjxtb2RlPiR7dGhpcy5tb2RlfTwvbW9kZT48cGFnZT4ke3RoaXMucGFnZX08L3Bh
Z2U+PHByZXBhZ2U+JHt0aGlzLnByZXZpb3VzUGFnZX08L3ByZXBhZ2U+YAogICAgICAgICsgYDxz
dG9yeWk+JHt0aGlzLnN0b3J5fTwvc3RvcnlpPjwvc3RhdHVzPmApOwogICAgfQogIH0KICAvLyBo
LmEoaW50KTogc29sZGllcnMgd2hvc2UgY29tbWFuZGVyJ3MgY29tcHV0ZXIgbGVmdCBnbyB0b287
IHRoZW4gZXZlcnlvbmUgZ2V0cyB0aGUgbWVuLgogIGJyb2FkY2FzdE1lbihjaGFuZ2VkKSB7CiAg
ICBmb3IgKGNvbnN0IG1hbiBvZiB0aGlzLm1lbikgewogICAgICBpZiAoIW1hbi5leGlzdHMgfHwg
bWFuLmNvbW1hbmRlciA9PT0gLTEpIGNvbnRpbnVlOwogICAgICBjb25zdCBjb21tYW5kZXIgPSB0
aGlzLm1lblttYW4uY29tbWFuZGVyXTsKICAgICAgaWYgKGNvbW1hbmRlci5jbGllbnQgIT09IC0x
ICYmICF0aGlzLnNsb3RzW2NvbW1hbmRlci5jbGllbnRdLm9ubGluZSkgbWFuLmV4aXN0cyA9IGZh
bHNlOwogICAgfQogICAgZm9yIChjb25zdCBzbG90IG9mIHRoaXMub25saW5lKCkpIHNsb3QuY29u
bmVjdGlvbi5zZW5kTWVuKGNoYW5nZWQpOwogIH0KICBicm9hZGNhc3RDb3VudCgpIHsgLy8gaC5j
KCkKICAgIHRoaXMuYnJvYWRjYXN0KGA8c3RhcnRjb3VudD48YWN0aW9uPiR7dGhpcy5jb3VudGRv
d24uYWN0aW9ufTwvYWN0aW9uPjxjb3VudD4ke3RoaXMuY291bnRkb3duLmNvdW50fTwvY291bnQ+
YAogICAgICArIGA8cGFnZT4ke3RoaXMucGFnZX08L3BhZ2U+PC9zdGFydGNvdW50PmApOwogIH0K
ICBicm9hZGNhc3RDbGljayhjaWQsIHdoYXQpIHsgdGhpcy5icm9hZGNhc3QoYDxjaGF0Mj48Yz4k
e2NpZH08L2M+PG0+JHt3aGF0fTwvbT48L2NoYXQyPmApOyB9IC8vIGguYShpbnQsIFN0cmluZykK
ICBuZXdTZWVkKCkgeyAvLyBoLmYKICAgIHRoaXMuc2VlZCA9IHRoaXMubmV4dEludCg1MDAwKTsK
ICAgIHRoaXMuYnJvYWRjYXN0KGA8cnA+PHJwPiR7dGhpcy5zZWVkfTwvcnA+PC9ycD5gKTsKICB9
CgogIC8vIGguYSgpOiB0aGUgZnJhbWVzIG9mIHRoZSBmaWdodCBzdGFydCBvdmVyLgogIHJlc2V0
RnJhbWVzKCkgewogICAgdGhpcy5zdGVwcy5jbGVhcigpOwogICAgdGhpcy5vdXRPZlN0ZXAgPSBm
YWxzZTsKICAgIGZvciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBDTElFTlRTOyBpbmRleCArPSAx
KSB7CiAgICAgIGNvbnN0IHNsb3QgPSB0aGlzLnNsb3RzW2luZGV4XTsKICAgICAgc2xvdC5mbHVz
aGVzID0gMDsKICAgICAgc2xvdC5wYXVzZWQgPSBmYWxzZTsKICAgICAgc2xvdC5maWdodGluZyA9
IGZhbHNlOwogICAgICBzbG90Lmxhc3RQYWNrZXQgPSAtMTsKICAgICAgc2xvdC5sZWZ0RnJhbWUg
PSAtMTsKICAgICAgaWYgKHNsb3QuY29ubmVjdGlvbikgc2xvdC5jb25uZWN0aW9uLnJlc2V0RnJh
bWVzKCk7CiAgICB9CiAgfQoKICAvLyBoLmIoKTogbGF0ZW5jaWVzIGVhc2UgdG93YXJkcyB0aGVp
ciB0YXJnZXRzLgogIGVhc2VMYXRlbmNpZXMoKSB7CiAgICBmb3IgKGxldCBpbmRleCA9IDA7IGlu
ZGV4IDwgQ0xJRU5UUzsgaW5kZXggKz0gMSkgewogICAgICBjb25zdCBzbG90ID0gdGhpcy5zbG90
c1tpbmRleF07CiAgICAgIGlmIChzbG90Lm9ubGluZSkgc2xvdC5sYXRlbmN5ID0gTWF0aC50cnVu
Yygoc2xvdC5sYXRlbmN5VGFyZ2V0ICsgc2xvdC5sYXRlbmN5ICogMykgLyA0KTsKICAgIH0KICAg
IHRoaXMuYnJvYWRjYXN0TGlzdCgtMSwgLTEpOwogIH0KCiAgLy8gVC5hKCk6IGEgZmlnaHQgc3Rh
cnRzOyBmcmFtZXMgd2FpdCBmb3IgZXZlcnkgZ2FtZS4KICBzdGFydEZpZ2h0KCkgewogICAgZm9y
IChjb25zdCBzbG90IG9mIHRoaXMuc2xvdHMpIHNsb3Quc3RhcnRlZCA9IGZhbHNlOwogICAgdGhp
cy5zdGFydGluZyA9IHRydWU7CiAgfQoKICAvLyBUaGUgY291bnRkb3duIHRocmVhZCAoVCk6IGV2
ZXJ5IDEwMCBtcywgYW5kIDQwMCBtcyBtb3JlIGFmdGVyIGEgc3RlcCBvZiBhIGNvdW50ZG93bi4K
ICBjb3VudGRvd25UaWNrKCkgewogICAgaWYgKHRoaXMuY2xvc2VkKSByZXR1cm47CiAgICBsZXQg
ZGVsYXkgPSAxMDA7CiAgICB0cnkgewogICAgICBpZiAodGhpcy5zdGFydGluZykgewogICAgICAg
IHRoaXMuc3RhcnRpbmcgPSBmYWxzZTsKICAgICAgICBmb3IgKGNvbnN0IHNsb3Qgb2YgdGhpcy5z
bG90cykgewogICAgICAgICAgaWYgKHNsb3Qub25saW5lICYmICFzbG90LnN0YXJ0ZWQgJiYgc2xv
dC5wYWdlICE9PSAnV0FJVFJPT00nKSB0aGlzLnN0YXJ0aW5nID0gdHJ1ZTsKICAgICAgICB9CiAg
ICAgICAgaWYgKCF0aGlzLnN0YXJ0aW5nKSB7CiAgICAgICAgICBmb3IgKGNvbnN0IHNsb3Qgb2Yg
dGhpcy5zbG90cykgaWYgKHNsb3QuY29ubmVjdGlvbikgc2xvdC5jb25uZWN0aW9uLnJlc2V0RnJh
bWVzKCk7CiAgICAgICAgICB0aGlzLnN0ZXBzLmNsZWFyKCk7CiAgICAgICAgICB0aGlzLm91dE9m
U3RlcCA9IGZhbHNlOwogICAgICAgICAgLy8gRWFjaCBnYW1lIHJlcG9ydHMgaXRzIGV4cGVyaWVu
Y2UgYWZ0ZXIgYSBmaWdodCBhbmQgd2FpdHMgZm9yIHRoZSBhbnN3ZXIgYmVmb3JlIGl0IHN0YXJ0
cyB0aGUKICAgICAgICAgIC8vIG5leHQsIHNlbmRpbmcgaXRzIGNoYXJhY3RlcnMnIGxldmVscyAo
PGluZm8+KSBvbiB0aGUgd2F5OyBhIHJlc3RhcnQgc2VuZHMgdGhlIG1lbiBiZWZvcmUKICAgICAg
ICAgIC8vIHRob3NlIGNvbWUuIFNvIGV2ZXJ5IGdhbWUgZ2V0cyB0aGUgbWVuIGFnYWluIG5vdywg
d2l0aCB0aGUgc2FtZSBsZXZlbHMgZm9yIGV2ZXJ5b25lIChlYWNoCiAgICAgICAgICAvLyBnYW1l
IGJ1aWxkcyB0aGUgZmlnaHQgZnJvbSB0aGlzIGxpc3Qgb25jZSA8YWxsc3RhcnRlZGdhbWU+IGNv
bWVzKS4KICAgICAgICAgIHRoaXMuYnJvYWRjYXN0TWVuKDApOwogICAgICAgICAgdGhpcy5uZXdT
ZWVkKCk7CiAgICAgICAgICB0aGlzLmFubm91bmNlRmlnaHQoKTsKICAgICAgICAgIHRoaXMuYnJv
YWRjYXN0KCc8YWxsc3RhcnRlZGdhbWU+PC9hbGxzdGFydGVkZ2FtZT4nKTsKICAgICAgICB9CiAg
ICAgIH0KICAgICAgY29uc3QgY291bnRkb3duID0gdGhpcy5jb3VudGRvd247CiAgICAgIGlmIChj
b3VudGRvd24ub24pIHsKICAgICAgICBjb3VudGRvd24uY291bnQgLT0gMTsKICAgICAgICBpZiAo
Y291bnRkb3duLmNvdW50IDw9IDApIHsKICAgICAgICAgIHRoaXMuY291bnRkb3duRG9uZShjb3Vu
dGRvd24uYWN0aW9uKTsKICAgICAgICAgIHRoaXMuYnJvYWRjYXN0Q291bnQoKTsKICAgICAgICAg
IGNvdW50ZG93bi5jb3VudCA9IENPVU5URE9XTjsKICAgICAgICAgIGNvdW50ZG93bi5vbiA9IGZh
bHNlOwogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICB0aGlzLmJyb2FkY2FzdENvdW50KCk7CiAg
ICAgICAgfQogICAgICAgIGRlbGF5ICs9IDQwMDsKICAgICAgfQogICAgfSBjYXRjaCAoZXJyb3Ip
IHsKICAgICAgdGhpcy5sb2coYGhmIHJvb20gJHt0aGlzLm51bWJlcn06IGNvdW50ZG93bjogJHtl
cnJvci5zdGFjayB8fCBlcnJvcn1gKTsKICAgIH0KICAgIHRoaXMuY291bnRkb3duVGltZXIgPSBz
ZXRUaW1lb3V0KCgpID0+IHRoaXMuY291bnRkb3duVGljaygpLCBkZWxheSk7CiAgfQoKICBlbnRl
clBhZ2UocGFnZSwgcHJldmlvdXMpIHsKICAgIHRoaXMucGFnZSA9IHBhZ2U7CiAgICB0aGlzLmZp
Z2h0aW5nTm93ID0gZmFsc2U7CiAgICB0aGlzLnByZXZpb3VzUGFnZSA9IHByZXZpb3VzOwogIH0K
CiAgY291bnRkb3duRG9uZShhY3Rpb24pIHsKICAgIGNvbnN0IHBhZ2UgPSB0aGlzLnBhZ2U7CiAg
ICBjb25zdCBtb2RlID0gdGhpcy5tb2RlOwogICAgaWYgKGFjdGlvbiA9PT0gJ2NsaWNrdnMnICYm
IHBhZ2UgPT09ICdXQUlUUk9PTScpIHsKICAgICAgdGhpcy5tb2RlID0gJ1ZTTU9ERSc7CiAgICAg
IHRoaXMuZW50ZXJQYWdlKCdDSEFSTUVOVScsICdXQUlUUk9PTScpOwogICAgICB0aGlzLmJhdHRs
ZVR5cGUgPSAxMTExOwogICAgICB0aGlzLnByZXNldCA9IC0xOwogICAgICBpZiAodGhpcy5iYWNr
Z3JvdW5kQ2hvc2VuID09PSAncmFuZG9tJykgewogICAgICAgIHRoaXMuYmFja2dyb3VuZCA9IEJB
Q0tHUk9VTkRTW3RoaXMubmV4dEludChCQUNLR1JPVU5EUy5sZW5ndGgpXTsKICAgICAgICB0aGlz
LmJhY2tncm91bmRSYW5kb20gPSB0cnVlOwogICAgICB9IGVsc2UgewogICAgICAgIHRoaXMuYmFj
a2dyb3VuZCA9IHRoaXMuYmFja2dyb3VuZENob3NlbjsKICAgICAgICB0aGlzLmJhY2tncm91bmRS
YW5kb20gPSBmYWxzZTsKICAgICAgfQogICAgICB0aGlzLmFmdGVyUGFnZUNoYW5nZSgpOwogICAg
fSBlbHNlIGlmIChhY3Rpb24gPT09ICdjbGlja3N0b3J5JyAmJiBwYWdlID09PSAnV0FJVFJPT00n
KSB7CiAgICAgIHRoaXMubW9kZSA9ICdTVE9SWU1PREUnOwogICAgICB0aGlzLmVudGVyUGFnZSgn
U1RPUllNRU5VJywgJ1dBSVRST09NJyk7CiAgICAgIHRoaXMuYWZ0ZXJQYWdlQ2hhbmdlKCk7CiAg
ICB9IGVsc2UgaWYgKGFjdGlvbiA9PT0gJ2NsaWNrYmF0dGxlJyAmJiBwYWdlID09PSAnV0FJVFJP
T00nKSB7CiAgICAgIHRoaXMubW9kZSA9ICdCQVRUTEVNT0RFJzsKICAgICAgdGhpcy5lbnRlclBh
Z2UoJ0JBVFRMRVNFVFRJTkdNRU5VJywgJ1dBSVRST09NJyk7CiAgICAgIHRoaXMuYmF0dGxlVHlw
ZSA9IDExMTE7CiAgICAgIHRoaXMucHJlc2V0ID0gLTE7CiAgICAgIHRoaXMudGVhbXMgPSA0Owog
ICAgICB0aGlzLmJhY2tncm91bmQgPSAnYmF0dGxlNCc7CiAgICAgIHRoaXMuYmFja2dyb3VuZFJh
bmRvbSA9IGZhbHNlOwogICAgICB0aGlzLmFmdGVyUGFnZUNoYW5nZSgpOwogICAgfSBlbHNlIGlm
IChhY3Rpb24gPT09ICdjbGlja25leHQnICYmIHBhZ2UgPT09ICdCQVRUTEVTRVRUSU5HTUVOVScp
IHsKICAgICAgdGhpcy5lbnRlclBhZ2UoJ0NIQVJNRU5VJywgJ0JBVFRMRVNFVFRJTkdNRU5VJyk7
CiAgICAgIGZvciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBNRU47IGluZGV4ICs9IDEpIHsKICAg
ICAgICBjb25zdCBtYW4gPSB0aGlzLm1lbltpbmRleF07CiAgICAgICAgaWYgKG1hbi5leGlzdHMg
JiYgbWFuLnRlYW0gPj0gdGhpcy50ZWFtcykgbWFuLnRlYW0gJT0gdGhpcy50ZWFtczsKICAgICAg
ICBpZiAoaW5kZXggPCBNRU4gLSAxICYmIG1hbi5jb250cm9sbGVyID49IDApIHsKICAgICAgICAg
IGZvciAobGV0IG90aGVyID0gaW5kZXggKyAxOyBvdGhlciA8IE1FTjsgb3RoZXIgKz0gMSkgewog
ICAgICAgICAgICBjb25zdCBuZXh0ID0gdGhpcy5tZW5bb3RoZXJdOwogICAgICAgICAgICBpZiAo
bmV4dC5leGlzdHMgJiYgbmV4dC5jb250cm9sbGVyID49IDAgJiYgbmV4dC5jbGllbnQgPT09IG1h
bi5jbGllbnQpIG5leHQudGVhbSA9IG1hbi50ZWFtOwogICAgICAgICAgfQogICAgICAgIH0KICAg
ICAgfQogICAgICB0aGlzLmFmdGVyUGFnZUNoYW5nZSgpOwogICAgfSBlbHNlIGlmIChhY3Rpb24g
PT09ICdjbGlja25leHQnICYmIHBhZ2UgPT09ICdTVE9SWU1FTlUnKSB7CiAgICAgIHRoaXMuZW50
ZXJQYWdlKCdDSEFSTUVOVScsICdTVE9SWU1FTlUnKTsKICAgICAgdGhpcy5hZnRlclBhZ2VDaGFu
Z2UoKTsKICAgIH0gZWxzZSBpZiAoYWN0aW9uID09PSAnY2xpY2tuZXh0JyAmJiBwYWdlID09PSAn
Q0hBUk1FTlUnICYmIG1vZGUgPT09ICdWU01PREUnKSB7CiAgICAgIHRoaXMuZW50ZXJQYWdlKCdH
QU1FU0VUVElOR01FTlUnLCAnQ0hBUk1FTlUnKTsKICAgICAgdGhpcy5icm9hZGNhc3RMaXN0KC0x
LCAtMSk7CiAgICAgIHRoaXMuYnJvYWRjYXN0TWVuKDEpOwogICAgICBpZiAodGhpcy5iYWNrZ3Jv
dW5kUmFuZG9tKSB0aGlzLnBpY2tCYWNrZ3JvdW5kKCk7CiAgICAgIGlmICh0aGlzLm11c2ljUmFu
ZG9tKSB0aGlzLnBpY2tNdXNpYygpOwogICAgICB0aGlzLmJyb2FkY2FzdEdhbWVTZXR0aW5nKC0x
KTsKICAgICAgdGhpcy5icm9hZGNhc3RTdGF0dXMoKTsKICAgIH0gZWxzZSBpZiAoYWN0aW9uID09
PSAnY2xpY2tuZXh0JyAmJiBwYWdlID09PSAnQ0hBUk1FTlUnICYmIChtb2RlID09PSAnU1RPUllN
T0RFJyB8fCBtb2RlID09PSAnQkFUVExFTU9ERScpKSB7CiAgICAgIHRoaXMuZmlnaHQoJ0NIQVJN
RU5VJyk7CiAgICB9IGVsc2UgaWYgKGFjdGlvbiA9PT0gJ2NsaWNrZmlnaHQnICYmIHBhZ2UgPT09
ICdHQU1FU0VUVElOR01FTlUnKSB7CiAgICAgIHRoaXMuZmlnaHQoJ0dBTUVTRVRUSU5HTUVOVScp
OwogICAgfSBlbHNlIGlmIChhY3Rpb24gPT09ICdxdWl0Z2FtZScgJiYgdGhpcy5maWdodGluZ05v
dykgewogICAgICB0aGlzLnF1aXRUb01lbnUoKTsKICAgIH0gZWxzZSBpZiAoYWN0aW9uID09PSAn
cmVzdGFydGdhbWUnICYmIHRoaXMuZmlnaHRpbmdOb3cpIHsKICAgICAgaWYgKHRoaXMub25saW5l
KCkuc29tZSgoc2xvdCkgPT4gc2xvdC5wYWdlID09PSAnV0FJVFJPT00nKSkgewogICAgICAgIHRo
aXMucXVpdFRvTWVudSgpOwogICAgICB9IGVsc2UgewogICAgICAgIHRoaXMuc3RhcnRGaWdodCgp
OwogICAgICAgIHRoaXMucmVzZXRGcmFtZXMoKTsKICAgICAgICB0aGlzLmJyb2FkY2FzdCgnPHJl
c3RhcnRnYW1lPjwvcmVzdGFydGdhbWU+Jyk7CiAgICAgICAgdGhpcy5icm9hZGNhc3RMaXN0KC0x
LCAtMSk7CiAgICAgICAgdGhpcy5icm9hZGNhc3RNZW4oMSk7CiAgICAgICAgdGhpcy5yZXNldEZy
YW1lcygpOwogICAgICAgIHRoaXMuZWFzZUxhdGVuY2llcygpOwogICAgICAgIHRoaXMuYnJvYWRj
YXN0R2FtZVNldHRpbmcoLTEpOwogICAgICAgIHRoaXMuYnJvYWRjYXN0KCc8cmVzdGFydGdhbWU+
PC9yZXN0YXJ0Z2FtZT4nKTsKICAgICAgfQogICAgfSBlbHNlIGlmIChhY3Rpb24gPT09ICduZXh0
c3RhZ2UnICYmIHRoaXMuZmlnaHRpbmdOb3cpIHsKICAgICAgaWYgKHRoaXMub25saW5lKCkuc29t
ZSgoc2xvdCkgPT4gc2xvdC5wYWdlID09PSAnV0FJVFJPT00nKSkgewogICAgICAgIHRoaXMucGFn
ZSA9ICdTVE9SWU1FTlUnOwogICAgICAgIHRoaXMuZmlnaHRpbmdOb3cgPSBmYWxzZTsKICAgICAg
ICB0aGlzLnByZXZpb3VzUGFnZSA9ICdGSUdIVElORyc7CiAgICAgICAgdGhpcy5xdWl0QnJvYWRj
YXN0cygpOwogICAgICB9IGVsc2UgewogICAgICAgIHRoaXMuc3RhcnRGaWdodCgpOwogICAgICAg
IGlmICh0aGlzLnN0b3J5IDwgNikgdGhpcy5zdG9yeSArPSAxOwogICAgICAgIHRoaXMuYnJvYWRj
YXN0TGlzdCgtMSwgLTEpOwogICAgICAgIHRoaXMuYnJvYWRjYXN0TWVuKDEpOwogICAgICAgIHRo
aXMucmVzZXRGcmFtZXMoKTsKICAgICAgICB0aGlzLmVhc2VMYXRlbmNpZXMoKTsKICAgICAgICB0
aGlzLmJyb2FkY2FzdEdhbWVTZXR0aW5nKC0xKTsKICAgICAgICB0aGlzLmJyb2FkY2FzdCgnPG5l
eHRzdGFnZT48L25leHRzdGFnZT4nKTsKICAgICAgfQogICAgfQogIH0KCiAgYWZ0ZXJQYWdlQ2hh
bmdlKCkgewogICAgdGhpcy5icm9hZGNhc3RMaXN0KC0xLCAtMSk7CiAgICB0aGlzLmJyb2FkY2Fz
dE1lbigxKTsKICAgIHRoaXMuYnJvYWRjYXN0R2FtZVNldHRpbmcoLTEpOwogICAgdGhpcy5icm9h
ZGNhc3RTdGF0dXMoKTsKICB9CgogIGZpZ2h0KHByZXZpb3VzKSB7CiAgICB0aGlzLnN0YXJ0Rmln
aHQoKTsKICAgIHRoaXMucGFnZSA9ICdGSUdIVElORyc7CiAgICB0aGlzLmZpZ2h0aW5nTm93ID0g
dHJ1ZTsKICAgIHRoaXMucHJldmlvdXNQYWdlID0gcHJldmlvdXM7CiAgICBmb3IgKGNvbnN0IHNs
b3Qgb2YgdGhpcy5zbG90cykgeyBzbG90LnN0ZXBzID0gW107IHNsb3QudGltZXMgPSBbXTsgfQog
ICAgdGhpcy5qb3QoYGZpZ2h0IHN0YXJ0czogJHt0aGlzLmRlc2NyaWJlRmlnaHQoKX1gKTsKICAg
IHRoaXMuYnJvYWRjYXN0TGlzdCgtMSwgLTEpOwogICAgdGhpcy5icm9hZGNhc3RNZW4oMSk7CiAg
ICB0aGlzLnJlc2V0RnJhbWVzKCk7CiAgICB0aGlzLmVhc2VMYXRlbmNpZXMoKTsKICAgIHRoaXMu
YnJvYWRjYXN0R2FtZVNldHRpbmcoLTEpOwogICAgdGhpcy5icm9hZGNhc3RTdGF0dXMoKTsKICB9
CgogIHF1aXRUb01lbnUoKSB7CiAgICB0aGlzLmpvdChgZmlnaHQgZW5kcyAoYmFjayB0byB0aGUg
bWVudXMpJHt0aGlzLm91dE9mU3RlcCA/ICcgYWZ0ZXIgZ29pbmcgb3V0IG9mIHN0ZXAnIDogJyd9
OyBsYXN0IHBhY2tldHMgJHt0aGlzLm9ubGluZSgpLm1hcCgoc2xvdCkgPT4gYCR7c2xvdC5uYW1l
fSAke3Nsb3QubGFzdFBhY2tldH1gKS5qb2luKCcsICcpfWApOwogICAgaWYgKHRoaXMubW9kZSA9
PT0gJ1ZTTU9ERScpIHRoaXMuZW50ZXJQYWdlKCdDSEFSTUVOVScsICdGSUdIVElORycpOwogICAg
ZWxzZSBpZiAodGhpcy5tb2RlID09PSAnU1RPUllNT0RFJykgdGhpcy5lbnRlclBhZ2UoJ1NUT1JZ
TUVOVScsICdGSUdIVElORycpOwogICAgZWxzZSBpZiAodGhpcy5tb2RlID09PSAnQkFUVExFTU9E
RScpIHRoaXMuZW50ZXJQYWdlKCdCQVRUTEVTRVRUSU5HTUVOVScsICdGSUdIVElORycpOwogICAg
dGhpcy5xdWl0QnJvYWRjYXN0cygpOwogIH0KCiAgcXVpdEJyb2FkY2FzdHMoKSB7CiAgICB0aGlz
LnJlc2V0RnJhbWVzKCk7CiAgICB0aGlzLmJyb2FkY2FzdFN0YXR1cygpOwogICAgdGhpcy5icm9h
ZGNhc3RMaXN0KC0xLCAtMSk7CiAgICB0aGlzLmJyb2FkY2FzdE1lbigxKTsKICAgIHRoaXMucmVz
ZXRGcmFtZXMoKTsKICAgIHRoaXMuYnJvYWRjYXN0R2FtZVNldHRpbmcoLTEpOwogICAgdGhpcy5i
cm9hZGNhc3RTdGF0dXMoKTsKICB9CgogIC8vIFRoZSBmcmFtZSBzZW5kZXJzIChhdiwgb25lIHBl
ciBjb21wdXRlcik6IGV2ZXJ5IDEwIG1zOyBhIHNlbmQgaXMgZHVlIGFmdGVyIGFub3RoZXIgZ2Ft
ZSdzIHBhY2tldAogIC8vIGFuZCwgYmVzaWRlcywgZXZlcnkgMTAwIHRvIDIwMCBtcy4KICBmbHVz
aFRpY2soKSB7CiAgICBpZiAodGhpcy5zdGFydGluZykgcmV0dXJuOwogICAgZm9yIChsZXQgaW5k
ZXggPSAwOyBpbmRleCA8IENMSUVOVFM7IGluZGV4ICs9IDEpIHsKICAgICAgY29uc3Qgc2xvdCA9
IHRoaXMuc2xvdHNbaW5kZXhdOwogICAgICBzbG90LnRpY2tDb3VudCA9IChzbG90LnRpY2tDb3Vu
dCB8fCAwKSArIDE7CiAgICAgIGlmIChzbG90LnRpY2tDb3VudCA9PT0gMjApIHsKICAgICAgICBz
bG90LnRpY2tDb3VudCA9IHRoaXMubmV4dEludCgxMCk7CiAgICAgICAgc2xvdC5mbHVzaGVzICs9
IDE7CiAgICAgIH0KICAgICAgaWYgKHNsb3QuZmx1c2hlcyA8PSAwKSBjb250aW51ZTsKICAgICAg
aWYgKHNsb3QuZmlnaHRpbmcgJiYgc2xvdC5jb25uZWN0aW9uKSBzbG90LmNvbm5lY3Rpb24uc2Vu
ZEZyYW1lcygpOwogICAgICBzbG90LmZsdXNoZXMgLT0gMTsKICAgIH0KICB9CgogIC8vIFRoZSB3
YXRjaGRvZyAoYUEpOiBwaW5ncyBxdWlldCBnYW1lcywgYW5kIHRha2VzIG91dCBnYW1lcyBzaWxl
bnQgZm9yIDM1IHMgKG9yIGlkbGUgdG9vIGxvbmcpLgogIHdhdGNoZG9nKCkgewogICAgY29uc3Qg
bm93ID0gRGF0ZS5ub3coKTsKICAgIGZvciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBDTElFTlRT
OyBpbmRleCArPSAxKSB7CiAgICAgIGNvbnN0IHNsb3QgPSB0aGlzLnNsb3RzW2luZGV4XTsKICAg
ICAgaWYgKCFzbG90Lm9ubGluZSkgY29udGludWU7CiAgICAgIGNvbnN0IGFmayA9IHRoaXMuYWZr
TWludXRlcyAqIDYwMDAwOwogICAgICBpZiAoc2xvdC5sYXN0TWVzc2FnZSA8IG5vdyAtIDM1MDAw
IHx8IChhZmsgPiA2MDAwMCAmJiBzbG90Lmxhc3RBY3RpdmUgPCBub3cgLSBhZmspKSB7CiAgICAg
ICAgdGhpcy5sb2coYGhmIHJvb20gJHt0aGlzLm51bWJlcn06ICR7c2xvdC5uYW1lfSAke3Nsb3Qu
bGFzdE1lc3NhZ2UgPCBub3cgLSAzNTAwMCA/ICd0aW1lZCBvdXQnIDogJ3dhcyBpZGxlJ31gKTsK
ICAgICAgICB0aGlzLmpvdChgJHtzbG90Lm5hbWV9ICR7c2xvdC5sYXN0TWVzc2FnZSA8IG5vdyAt
IDM1MDAwID8gYHRpbWVkIG91dCAoc2lsZW50IGZvciAke01hdGgucm91bmQoKG5vdyAtIHNsb3Qu
bGFzdE1lc3NhZ2UpIC8gMTAwMCl9IHMpYCA6ICd3YXMgaWRsZSB0b28gbG9uZyd9JHt0aGlzLmZp
Z2h0aW5nTm93ID8gYCBkdXJpbmcgYSBmaWdodCwgbGFzdCBwYWNrZXQgJHtzbG90Lmxhc3RQYWNr
ZXR9YCA6ICcnfWApOwogICAgICAgIGNvbnN0IGNvbm5lY3Rpb24gPSBzbG90LmNvbm5lY3Rpb247
CiAgICAgICAgY29ubmVjdGlvbi5sZWF2ZSgpOwogICAgICAgIGNvbm5lY3Rpb24ua2lja2VkID0g
dHJ1ZTsKICAgICAgICBjb25uZWN0aW9uLmNsb3NlKCk7CiAgICAgICAgY29udGludWU7CiAgICAg
IH0KICAgICAgaWYgKHNsb3QubGFzdE1lc3NhZ2UgPCBub3cgLSAyMDAwMCkgc2xvdC5jb25uZWN0
aW9uLnNlbmQoJzxwaW5nPjwvcGluZz4nKTsKICAgIH0KICB9CgogIC8vIFRoZSBsaW5lIHRoZSBy
b29tIGxpc3Qgc2hvd3MgZm9yIHRoaXMgcm9vbS4KICBwZW9wbGUoKSB7CiAgICByZXR1cm4gdGhp
cy5vbmxpbmUoKS5tYXAoKHNsb3QpID0+IGAke3Nsb3QubmFtZX0oJHtzbG90LmxhdGVuY3lTaG93
biAtIDF9KWApLmpvaW4oJywgJyk7CiAgfQp9CgovLyAtLS0tIE9uZSBjb21wdXRlciBpbiBhIHJv
b20gKHRoZSBvcmlnaW5hbCdzIHRocmVhZCAiaSIpIC0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0KCmNvbnN0IE1FU1NBR0VfTElNSVQgPSAxNjM4NDsgLy8gYSBwYWdl
J3Mgb3duIG1lc3NhZ2UgKGNvbnRyb2wpLCBpbiBjaGFyYWN0ZXJzCgpjbGFzcyBIZkNvbm5lY3Rp
b24gewogIC8vIHNvY2tldDogeyB3cml0ZSh0ZXh0KSwgY2xvc2UoKSwgc2F5KG1lc3NhZ2UpPyB9
OyBmZWVkIGl0IHRoZSByZWNlaXZlZCBieXRlcyB3aXRoIHJlY2VpdmUoKSwgdGhlIHBhZ2UncyBv
d24KICAvLyBtZXNzYWdlcyAodGV4dCwgd2l0aCBkaXJlY3QpIHdpdGggY29udHJvbCgpLCBhbmQg
Y2xvc2VkKCkgYXQgdGhlIGVuZC4KICBjb25zdHJ1Y3Rvcihyb29tLCBzb2NrZXQsIHsgYWRkcmVz
cyA9ICcnLCBidWlsZCA9ICcnLCBpZCA9ICcnLCBkaXJlY3QgPSBmYWxzZSB9ID0ge30pIHsKICAg
IHRoaXMucm9vbSA9IHJvb207CiAgICB0aGlzLnNvY2tldCA9IHNvY2tldDsKICAgIHRoaXMuYWRk
cmVzcyA9IGFkZHJlc3M7CiAgICB0aGlzLmJ1aWxkID0gYnVpbGQ7IC8vIHRoZSBwYWdlJ3MgbW92
aWUgYW5kIFJ1ZmZsZSAoYWNjZXB0c0J1aWxkKQogICAgdGhpcy5pZCA9IGlkOyAvLyB0aGUgcm9v
bSdzIG5hbWUgZm9yIHRoaXMgY29ubmVjdGlvbiwgZm9yIHRoZSBwYWdlcycgZGlyZWN0IGxpbmtz
CiAgICB0aGlzLmRpcmVjdCA9IEJvb2xlYW4oZGlyZWN0ICYmIGlkKTsgLy8gdGhlIHBhZ2UgcGFz
c2VzIGZyYW1lcyBkaXJlY3RseSB0b28gKFJvb20gIkRpcmVjdCBsaW5rcyIpCiAgICB0aGlzLmxp
bmtzID0gbmV3IE1hcCgpOyAvLyBpZCBvZiBhbm90aGVyIGdhbWUgLT4gcm91bmQgdHJpcCBpbiBt
cyAob3IgbnVsbCksIHRoZSBkaXJlY3QgbGlua3MgdGhpcyBwYWdlIHJlcG9ydGVkCiAgICB0aGlz
LmluZGV4ID0gLTE7IC8vIG4KICAgIHRoaXMubmFtZSA9ICcnOyAvLyBvCiAgICB0aGlzLmNjID0g
Jyc7IC8vIHAKICAgIHRoaXMucGxheWVycyA9IFsnJywgJycsICcnXTsgLy8gcgogICAgdGhpcy5s
YXN0RnJhbWUgPSAtMTsgLy8gczogdGhlIGxhc3QgZnJhbWUgb2YgdGhpcyBnYW1lJ3MsIGluIG9y
ZGVyCiAgICB0aGlzLm5leHRGcmFtZSA9IDA7IC8vIHQ6IHRoZSBuZXh0IGZyYW1lIHRvIHNlbmQg
dGhpcyBnYW1lCiAgICB0aGlzLnF1ZXVlZCA9ICcnOyAvLyB2OiA8cnBjPiBsaW5lcyBmcm9tIHRo
ZSBvdGhlcnMsIHNlbnQgd2l0aCB0aGUgbmV4dCBmcmFtZXMgKG5vbmUgbm93OiBSb29tLmNoZWNr
U3RlcCkKICAgIHRoaXMuY2hlYXQgPSAwOyAvLyB4CiAgICB0aGlzLmtpY2tlZCA9IGZhbHNlOyAv
LyBiCiAgICB0aGlzLmVuZGVkID0gZmFsc2U7CiAgICB0aGlzLmxpbmVzID0gW107CiAgICB0aGlz
LndhaXRpbmcgPSBudWxsOwogICAgdGhpcy5idWZmZXIgPSBCdWZmZXIuYWxsb2MoMCk7CiAgICBy
b29tLmNvbm5lY3Rpb25zLmFkZCh0aGlzKTsKICAgIHRoaXMuZG9uZSA9IHRoaXMucnVuKCk7CiAg
fQoKICAvLyAtLS0tIGJ5dGVzIGluIGFuZCBvdXQKICByZWNlaXZlKGNodW5rKSB7CiAgICBpZiAo
dGhpcy5lbmRlZCkgcmV0dXJuOwogICAgdGhpcy5idWZmZXIgPSB0aGlzLmJ1ZmZlci5sZW5ndGgg
PyBCdWZmZXIuY29uY2F0KFt0aGlzLmJ1ZmZlciwgY2h1bmtdKSA6IEJ1ZmZlci5mcm9tKGNodW5r
KTsKICAgIGxldCBzdGFydCA9IDA7CiAgICBmb3IgKGxldCBhdCA9IHRoaXMuYnVmZmVyLmluZGV4
T2YoMTApOyBhdCA+PSAwOyBhdCA9IHRoaXMuYnVmZmVyLmluZGV4T2YoMTAsIHN0YXJ0KSkgewog
ICAgICBsZXQgbGluZSA9IHRoaXMuYnVmZmVyLnRvU3RyaW5nKCd1dGY4Jywgc3RhcnQsIGF0KTsK
ICAgICAgaWYgKGxpbmUuZW5kc1dpdGgoJ1xyJykpIGxpbmUgPSBsaW5lLnNsaWNlKDAsIC0xKTsK
ICAgICAgc3RhcnQgPSBhdCArIDE7CiAgICAgIHRoaXMucHVzaExpbmUobGluZSk7CiAgICB9CiAg
ICB0aGlzLmJ1ZmZlciA9IHRoaXMuYnVmZmVyLnN1YmFycmF5KHN0YXJ0KTsKICAgIGlmICh0aGlz
LmJ1ZmZlci5sZW5ndGggPiAyNjIxNDQpIHRoaXMuY2xvc2UoKTsgLy8gbm8gbGluZSBpcyB0aGF0
IGxvbmcKICB9CgogIGNsb3NlZCgpIHsKICAgIGlmICh0aGlzLmVuZGVkKSByZXR1cm47CiAgICB0
aGlzLmVuZGVkID0gdHJ1ZTsKICAgIHRoaXMucHVzaExpbmUobnVsbCk7CiAgfQoKICBwdXNoTGlu
ZShsaW5lKSB7CiAgICBpZiAodGhpcy53YWl0aW5nKSB7CiAgICAgIGNvbnN0IHJlc29sdmUgPSB0
aGlzLndhaXRpbmc7CiAgICAgIHRoaXMud2FpdGluZyA9IG51bGw7CiAgICAgIHJlc29sdmUobGlu
ZSk7CiAgICB9IGVsc2UgewogICAgICB0aGlzLmxpbmVzLnB1c2gobGluZSk7CiAgICB9CiAgfQoK
ICByZWFkTGluZSgpIHsgLy8gQnVmZmVyZWRSZWFkZXIucmVhZExpbmU6IG51bGwgYXQgdGhlIGVu
ZAogICAgaWYgKHRoaXMubGluZXMubGVuZ3RoKSByZXR1cm4gUHJvbWlzZS5yZXNvbHZlKHRoaXMu
bGluZXMuc2hpZnQoKSk7CiAgICBpZiAodGhpcy5lbmRlZCkgcmV0dXJuIFByb21pc2UucmVzb2x2
ZShudWxsKTsKICAgIHJldHVybiBuZXcgUHJvbWlzZSgocmVzb2x2ZSkgPT4geyB0aGlzLndhaXRp
bmcgPSByZXNvbHZlOyB9KTsKICB9CgogIHNlbmQodGV4dCkgeyAvLyBpLmEoU3RyaW5nKQogICAg
aWYgKHRoaXMuZW5kZWQpIHJldHVybjsKICAgIHRyeSB7IHRoaXMuc29ja2V0LndyaXRlKHRleHQg
KyAnXG4nKTsgfSBjYXRjaCB7IC8qIHRoZSBjbG9zaW5nIGZvbGxvd3MgKi8gfQogIH0KCiAgLy8g
QSBtZXNzYWdlIHRvIHRoZSBwYWdlIGl0c2VsZiAobm90IHRvIHRoZSBnYW1lKSwgZm9yIGl0cyBk
aXJlY3QgbGlua3MuCiAgc2F5KG1lc3NhZ2UpIHsKICAgIGlmICghdGhpcy5kaXJlY3QgfHwgdGhp
cy5lbmRlZCB8fCB0eXBlb2YgdGhpcy5zb2NrZXQuc2F5ICE9PSAnZnVuY3Rpb24nKSByZXR1cm47
CiAgICB0cnkgeyB0aGlzLnNvY2tldC5zYXkobWVzc2FnZSk7IH0gY2F0Y2ggeyAvKiB0aGUgY2xv
c2luZyBmb2xsb3dzICovIH0KICB9CgogIC8vIEEgbWVzc2FnZSBvZiB0aGUgcGFnZSdzIG93bjog
d2hhdCBhbm90aGVyIHBhZ2UgbmVlZHMgdG8gc2V0IHVwIGEgZGlyZWN0IGxpbmsgd2l0aCBpdCAo
cGFzc2VkIG9uKSwgb3IKICAvLyBob3cgaXRzIGxpbmtzIHdlbnQgKGZvciB0aGUgam91cm5hbCku
CiAgY29udHJvbCh0ZXh0KSB7CiAgICBpZiAoIXRoaXMuZGlyZWN0IHx8IHRoaXMuZW5kZWQgfHwg
dGhpcy5pbmRleCA8IDAgfHwgdGV4dC5sZW5ndGggPiBNRVNTQUdFX0xJTUlUKSByZXR1cm47CiAg
ICBsZXQgbWVzc2FnZTsKICAgIHRyeSB7IG1lc3NhZ2UgPSBKU09OLnBhcnNlKHRleHQpOyB9IGNh
dGNoIHsgcmV0dXJuOyB9CiAgICBpZiAoIW1lc3NhZ2UgfHwgdHlwZW9mIG1lc3NhZ2UgIT09ICdv
YmplY3QnKSByZXR1cm47CiAgICBjb25zdCByb29tID0gdGhpcy5yb29tOwogICAgaWYgKG1lc3Nh
Z2UudCA9PT0gJ3BpbmcnKSB7IC8vIHRoZSBwYWdlIHRpbWVzIGl0cyB3YXkgaGVyZSAoZm9yIGl0
cyBjb3JuZXIgb2YgdGhlIGdhbWUpCiAgICAgIHRoaXMuc2F5KHsgdDogJ3BvbmcnLCBhdDogTnVt
YmVyLmlzRmluaXRlKG1lc3NhZ2UuYXQpID8gbWVzc2FnZS5hdCA6IDAgfSk7CiAgICAgIHJldHVy
bjsKICAgIH0KICAgIGlmIChtZXNzYWdlLnQgPT09ICdmcmFtZXMnKSB7IC8vIGFmdGVyIGEgZmln
aHQ6IGhvdyBtYW55IG9mIHRoZSBvdGhlcnMnIGZyYW1lcyBjYW1lIGRpcmVjdGx5CiAgICAgIGNv
bnN0IGRpcmVjdCA9IE1hdGgubWF4KDAsIE1hdGgudHJ1bmMoTnVtYmVyKG1lc3NhZ2UuZGlyZWN0
KSB8fCAwKSk7CiAgICAgIGNvbnN0IHJlbGF5ZWQgPSBNYXRoLm1heCgwLCBNYXRoLnRydW5jKE51
bWJlcihtZXNzYWdlLnJlbGF5KSB8fCAwKSk7CiAgICAgIGlmIChkaXJlY3QgKyByZWxheWVkID4g
MCkgcm9vbS5qb3QoYCR7dGhpcy5uYW1lfTogJHtkaXJlY3R9IG9mIHRoZSBvdGhlcnMnIGZyYW1l
cyBjYW1lIGRpcmVjdGx5LCAke3JlbGF5ZWR9IHRocm91Z2ggdGhlIHJlbGF5YCk7CiAgICAgIHJl
dHVybjsKICAgIH0KICAgIGNvbnN0IG90aGVyID0gcm9vbS5kaXJlY3RQZWVyKFN0cmluZyhtZXNz
YWdlLnRvIHx8IG1lc3NhZ2Uud2l0aCB8fCAnJykpOwogICAgaWYgKCFvdGhlciB8fCBvdGhlciA9
PT0gdGhpcykgcmV0dXJuOwogICAgaWYgKG1lc3NhZ2UudCA9PT0gJ3NpZ25hbCcpIHsKICAgICAg
b3RoZXIuc2F5KHsgdDogJ3NpZ25hbCcsIGZyb206IHRoaXMuaWQsIGRhdGE6IG1lc3NhZ2UuZGF0
YSB9KTsKICAgIH0gZWxzZSBpZiAobWVzc2FnZS50ID09PSAnbGluaycpIHsKICAgICAgY29uc3Qg
bXMgPSBOdW1iZXIobWVzc2FnZS5tcyk7CiAgICAgIGlmIChtZXNzYWdlLm9wZW4pIHsKICAgICAg
ICBjb25zdCBrbm93biA9IHRoaXMubGlua3MuaGFzKG90aGVyLmlkKTsKICAgICAgICB0aGlzLmxp
bmtzLnNldChvdGhlci5pZCwgTnVtYmVyLmlzRmluaXRlKG1zKSAmJiBtcyA+PSAwID8gTWF0aC5y
b3VuZChtcykgOiBudWxsKTsKICAgICAgICBpZiAoIWtub3duKSByb29tLmpvdChgJHt0aGlzLm5h
bWV9OiBkaXJlY3QgbGluayB0byAke290aGVyLm5hbWV9JHtOdW1iZXIuaXNGaW5pdGUobXMpICYm
IG1zID49IDAgPyBgICgke01hdGgucm91bmQobXMpfSBtcylgIDogJyd9YCk7CiAgICAgIH0gZWxz
ZSBpZiAodGhpcy5saW5rcy5kZWxldGUob3RoZXIuaWQpKSB7CiAgICAgICAgcm9vbS5qb3QoYCR7
dGhpcy5uYW1lfTogZGlyZWN0IGxpbmsgdG8gJHtvdGhlci5uYW1lfSBjbG9zZWRgKTsKICAgICAg
fQogICAgfQogIH0KCiAgY2xvc2UoKSB7CiAgICBpZiAoIXRoaXMuc29ja2V0Q2xvc2VkKSB7CiAg
ICAgIHRoaXMuc29ja2V0Q2xvc2VkID0gdHJ1ZTsKICAgICAgdHJ5IHsgdGhpcy5zb2NrZXQuY2xv
c2UoKTsgfSBjYXRjaCB7IC8qIGFscmVhZHkgY2xvc2VkICovIH0KICAgIH0KICAgIHRoaXMuY2xv
c2VkKCk7CiAgfQoKICBnZXQgc2xvdCgpIHsgcmV0dXJuIHRoaXMucm9vbS5zbG90c1t0aGlzLmlu
ZGV4XTsgfQoKICAvLyAtLS0tIHRoZSBjb252ZXJzYXRpb24KICBhc3luYyBydW4oKSB7CiAgICB0
cnkgewogICAgICBhd2FpdCB0aGlzLmNvbnZlcnNhdGlvbigpOwogICAgfSBjYXRjaCAoZXJyb3Ip
IHsKICAgICAgaWYgKCEoZXJyb3IgaW5zdGFuY2VvZiBYbWxFcnJvcikpIHRoaXMucm9vbS5sb2co
YGhmIHJvb20gJHt0aGlzLnJvb20ubnVtYmVyfTogJHtlcnJvci5zdGFjayB8fCBlcnJvcn1gKTsK
ICAgIH0gZmluYWxseSB7CiAgICAgIHRoaXMubGVhdmUoKTsgLy8gaS5oCiAgICAgIHRoaXMucm9v
bS5jb25uZWN0aW9ucy5kZWxldGUodGhpcyk7CiAgICAgIHRoaXMuY2xvc2UoKTsKICAgIH0KICB9
CgogIGFzeW5jIGNvbnZlcnNhdGlvbigpIHsKICAgIGNvbnN0IHJvb20gPSB0aGlzLnJvb207CiAg
ICBhd2FpdCBzbGVlcCgyNTApOwogICAgdGhpcy5zZW5kKCc8aW5pPjwvaW5pPicpOwogICAgYXdh
aXQgc2xlZXAoMjUwKTsKICAgIGlmIChyb29tLmNsb3NlZCkgcmV0dXJuOwogICAgbGV0IGxpbmUg
PSBhd2FpdCB0aGlzLnJlYWRMaW5lKCk7CiAgICBpZiAobGluZSA9PT0gbnVsbCkgcmV0dXJuOwog
ICAgY29uc3Qgam9pbiA9IHBhcnNlWG1sKGxpbmUpOwogICAgY29uc3QgdmVyc2lvbnMgPSBieVRh
Zyhqb2luLCAndmVyJyk7CiAgICBpZiAoIXZlcnNpb25zLmxlbmd0aCkgcmV0dXJuOwogICAgaWYg
KGludCh2YWx1ZU9mKHZlcnNpb25zWzBdKSkgIT09IFZFUlNJT04pIHJldHVybiB0aGlzLnJlZnVz
ZSgndicpOwogICAgaWYgKCFyb29tLmFjY2VwdHNCdWlsZCh0aGlzLmJ1aWxkKSkgewogICAgICBy
b29tLmxvZyhgaGYgcm9vbSAke3Jvb20ubnVtYmVyfTogYSBnYW1lIG9mIGFub3RoZXIgYnVpbGQg
KCR7dGhpcy5idWlsZCB8fCAnbm9uZSd9LCB0aGUgcm9vbSBoYXMgJHtyb29tLmJ1aWxkfSkgdHVy
bmVkIGF3YXlgKTsKICAgICAgcmV0dXJuIHRoaXMucmVmdXNlKCd2Jyk7CiAgICB9CiAgICBpZiAo
cm9vbS5jb25uZWN0ZWQgPj0gcm9vbS5saW1pdCkgcmV0dXJuIHRoaXMucmVmdXNlKCdmJyk7CiAg
ICBpZiAoIXJvb20uYWxsb3dKb2luV2hlbkZpZ2h0aW5nICYmIHJvb20uZmlnaHRpbmdOb3cpIHJl
dHVybiB0aGlzLnJlZnVzZSgncCcpOwogICAgaWYgKHJvb20ucGFzc3dvcmQpIHsKICAgICAgdGhp
cy5zZW5kKCc8cmVxX3B3PjwvcmVxX3B3PicpOwogICAgICBsaW5lID0gYXdhaXQgdGhpcy5yZWFk
TGluZSgpOwogICAgICBpZiAobGluZSA9PT0gbnVsbCkgcmV0dXJuOwogICAgICBpZiAocm9vbS5w
YXNzd29yZCAhPT0gdGFnVmFsdWUocGFyc2VYbWwobGluZSksICdwd2QnKSkgcmV0dXJuIHRoaXMu
cmVmdXNlKCdwd2QnKTsKICAgIH0KICAgIGNvbnN0IGxhdGVuY3kgPSBhd2FpdCB0aGlzLm1lYXN1
cmUoKTsKICAgIGlmIChsYXRlbmN5ID09PSBudWxsKSByZXR1cm47CiAgICBpZiAocm9vbS5sYXRl
bmN5TGltaXQgIT09IC0xICYmIGxhdGVuY3kgPiByb29tLmxhdGVuY3lMaW1pdCkgcmV0dXJuIHRo
aXMucmVmdXNlKCdsJyk7CiAgICB0aGlzLnNlbmQoYDxtYXhjbGllbnRzPjxtYXhjbGllbnRzPiR7
cm9vbS5saW1pdH08L21heGNsaWVudHM+PC9tYXhjbGllbnRzPmApOwogICAgdGhpcy5zZW5kKGA8
cnA+PHJwPiR7cm9vbS5zZWVkfTwvcnA+PC9ycD5gKTsKICAgIGZvciAobGV0IHBhcnQgPSAwOyBw
YXJ0IDwgMTA7IHBhcnQgKz0gMSkgewogICAgICBsZXQgdGV4dCA9IGA8cmFuZD48aT4ke3BhcnQg
KiA1MDB9PC9pPmA7CiAgICAgIGZvciAobGV0IGsgPSAwOyBrIDwgNTAwOyBrICs9IDEpIHRleHQg
Kz0gYDxuPiR7cm9vbS50YWJsZVtrICsgcGFydCAqIDUwMF19PC9uPmA7CiAgICAgIHRoaXMuc2Vu
ZCh0ZXh0ICsgJzwvcmFuZD4nKTsKICAgIH0KICAgIHRoaXMuc2VuZCgnPHJlcV9pbmZvPjwvcmVx
X2luZm8+Jyk7CiAgICBsaW5lID0gYXdhaXQgdGhpcy5yZWFkTGluZSgpOwogICAgaWYgKGxpbmUg
PT09IG51bGwgfHwgcm9vbS5jbG9zZWQpIHJldHVybjsKICAgIHJvb20ucmVjb3VudCgpOwogICAg
aWYgKHJvb20uY29ubmVjdGVkID49IHJvb20ubGltaXQpIHJldHVybiB0aGlzLnJlZnVzZSgnZicp
OwogICAgZm9yIChsZXQgaW5kZXggPSAwOyBpbmRleCA8IENMSUVOVFM7IGluZGV4ICs9IDEpIHsK
ICAgICAgaWYgKCFyb29tLnNsb3RzW2luZGV4XS5vbmxpbmUpIHsgdGhpcy5pbmRleCA9IGluZGV4
OyBicmVhazsgfQogICAgfQogICAgaWYgKHRoaXMuaW5kZXggPCAwKSByZXR1cm4gdGhpcy5yZWZ1
c2UoJ2YnKTsKICAgIGNvbnN0IGluZm8gPSBwYXJzZVhtbChsaW5lKTsKICAgIHRoaXMubmFtZSA9
IHRhZ1ZhbHVlKGluZm8sICduYW1lJyk7CiAgICBjb25zdCBjY3MgPSBieVRhZyhpbmZvLCAnY2Mn
KTsKICAgIHRoaXMuY2MgPSBjY3MubGVuZ3RoID8gdmFsdWVPZihjY3NbMF0pIDogJyc7CiAgICBj
b25zdCBzbG90ID0gdGhpcy5zbG90OwogICAgZm9yIChsZXQgayA9IDA7IGsgPCAzOyBrICs9IDEp
IHRoaXMucGxheWVyc1trXSA9IHRhZ1ZhbHVlKGluZm8sICdwJywgayk7CiAgICBmb3IgKGxldCBr
ID0gMDsgayA8IDMwOyBrICs9IDEpIHsKICAgICAgc2xvdC5sZXZlbHNba10gPSBpbnQodGFnVmFs
dWUoaW5mbywgJ2wnLCBrKSk7CiAgICAgIGlmIChzbG90LmxldmVsc1trXSA+IE1BWF9MRVZFTCkg
dGhpcy5jaGVhdCA9IDE7CiAgICB9CiAgICBzbG90LmxldmVsc1syMF0gPSBzbG90LmxldmVsc1s4
XTsKICAgIHNsb3QubmFtZSA9IHRoaXMubmFtZTsKICAgIHNsb3QuY2MgPSB0aGlzLmNjOwogICAg
c2xvdC5jb3VudHJ5ID0gdGhpcy5jYyB8fCAndW5rbm93bic7CiAgICBzbG90LnBsYXllcnMgPSBb
Li4udGhpcy5wbGF5ZXJzXTsKICAgIHNsb3QubGFzdE1lc3NhZ2UgPSBzbG90Lmxhc3RBY3RpdmUg
PSBEYXRlLm5vdygpOwogICAgc2xvdC5jb25uZWN0aW9uID0gdGhpczsKICAgIHNsb3Qub25saW5l
ID0gdHJ1ZTsKICAgIHNsb3QucGF1c2VkID0gZmFsc2U7CiAgICBzbG90Lmhhc1BsYXllciA9IGZh
bHNlOwogICAgc2xvdC5sYXRlbmN5ID0gc2xvdC5sYXRlbmN5VGFyZ2V0ID0gc2xvdC5sYXRlbmN5
U2hvd24gPSBsYXRlbmN5OwogICAgc2xvdC5wYWdlID0gJ1dBSVRST09NJzsKICAgIHNsb3QuYWRt
aW4gPSBmYWxzZTsKICAgIHJvb20ucmVjb3VudCgpOwogICAgdGhpcy5zZW5kU2V0dGluZygtMSk7
CiAgICB0aGlzLnNlbmRHYW1lU2V0dGluZygtMSk7CiAgICB0aGlzLnNlbmRMaXN0KC0xLCAtMSk7
CiAgICB0aGlzLnNlbmRNZW4oMSk7CiAgICBpZiAoIXJvb20uZmlnaHRpbmdOb3cpIHsKICAgICAg
aWYgKHJvb20ucGFnZSAhPT0gJ1dBSVRST09NJykgewogICAgICAgIGlmIChyb29tLm1vZGUgPT09
ICdWU01PREUnKSByb29tLnBhZ2UgPSAnQ0hBUk1FTlUnOwogICAgICB9IGVsc2UgewogICAgICAg
IHJvb20ucGFnZSA9ICdXQUlUUk9PTSc7CiAgICAgICAgcm9vbS5tb2RlID0gJ1dBSVRST09NJzsK
ICAgICAgfQogICAgfQogICAgcm9vbS5icm9hZGNhc3RTdGF0dXMoKTsKICAgIHJvb20ubG9nKGBo
ZiByb29tICR7cm9vbS5udW1iZXJ9OiAke3RoaXMubmFtZX0gKGxhdGVuY3kgJHtsYXRlbmN5IC0g
MX0pIGpvaW5zYCk7CiAgICByb29tLmpvdChgJHt0aGlzLm5hbWV9IGpvaW5zIChsYXRlbmN5ICR7
bGF0ZW5jeSAtIDF9LCBidWlsZCAke3RoaXMuYnVpbGQgfHwgJ3Vua25vd24nfSwgZnJvbSAke3Ro
aXMuYWRkcmVzcyB8fCAnPyd9JHt0aGlzLmRpcmVjdCA/ICcsIGRpcmVjdCBsaW5rcycgOiAnJ30p
JHtyb29tLmZpZ2h0aW5nTm93ID8gJyBkdXJpbmcgYSBmaWdodCcgOiAnJ31gKTsKICAgIHJvb20u
YnJvYWRjYXN0TGlzdCh0aGlzLmluZGV4LCAtMSk7CiAgICByb29tLmFubm91bmNlUGVlcnMoKTsK
ICAgIGlmIChyb29tLmNvbm5lY3RlZCA9PT0gMiAmJiByb29tLmZpZ2h0aW5nTm93KSB7CiAgICAg
IHJvb20uY291bnRkb3duLm9uID0gdHJ1ZTsKICAgICAgcm9vbS5jb3VudGRvd24uYWN0aW9uID0g
J3F1aXRnYW1lJzsKICAgICAgcm9vbS5jb3VudGRvd24uY291bnQgPSAxOwogICAgfQogICAgdGhp
cy5ub3RpY2UoJ1Jvb20gU2VydmVyIHYwLjcrLjxiciAvPlR5cGUgL2hlbHAgZm9yIGNvbW1hbmRz
LicpOwogICAgaWYgKHJvb20uZmlnaHRpbmdOb3cgJiYgcm9vbS5jb25uZWN0ZWQgPiAyKSB7CiAg
ICAgIGlmIChyb29tLm1vZGUgPT09ICdWU01PREUnKSB0aGlzLm5vdGljZSgnUGxheWVycyBhcmUg
aW4gVlMgTW9kZS4nKTsKICAgICAgZWxzZSBpZiAocm9vbS5tb2RlID09PSAnQkFUVExFTU9ERScp
IHRoaXMubm90aWNlKCdQbGF5ZXJzIGFyZSBpbiBCYXR0bGUgTW9kZS4nKTsKICAgICAgZWxzZSBp
ZiAocm9vbS5tb2RlID09PSAnU1RPUllNT0RFJykgdGhpcy5ub3RpY2UoYFBsYXllcnMgYXJlIGlu
IFN0b3J5ICR7cm9vbS5zdG9yeSArIDF9YCk7CiAgICB9CiAgICBpZiAodGhpcy5jaGVhdCA9PT0g
MSkgcmV0dXJuOyAvLyBsZXZlbHMgYWJvdmUgdGhlIGdhbWUncyBoaWdoZXN0OiBvdXQgKHRoZSBm
aW5hbGx5IGxlYXZlcykKICAgIGZvciAobGluZSA9IGF3YWl0IHRoaXMucmVhZExpbmUoKTsgbGlu
ZSAhPT0gbnVsbDsgbGluZSA9IGF3YWl0IHRoaXMucmVhZExpbmUoKSkgewogICAgICBpZiAodGhp
cy5pbmRleCA8IDApIHJldHVybjsKICAgICAgY29uc3Qgbm93ID0gRGF0ZS5ub3coKTsKICAgICAg
c2xvdC5sYXN0TWVzc2FnZSA9IG5vdzsKICAgICAgaWYgKGxpbmUgIT09ICc8cGluZ29rPjwvcGlu
Z29rPicpIHNsb3QubGFzdEFjdGl2ZSA9IG5vdzsKICAgICAgaWYgKHRoaXMua2lja2VkIHx8IHRo
aXMuY2hlYXQgPT09IDEpIHJldHVybjsKICAgICAgYXdhaXQgdGhpcy5oYW5kbGUobGluZSk7CiAg
ICAgIGlmICh0aGlzLmtpY2tlZCkgcmV0dXJuOwogICAgfQogIH0KCiAgcmVmdXNlKHJlYXNvbikg
ewogICAgdGhpcy5zZW5kKGA8ZXJyb3I+PHJlYXNvbj4ke3JlYXNvbn08L3JlYXNvbj48L2Vycm9y
PmApOwogICAgcmV0dXJuIHRoaXMucmVhZExpbmUoKTsKICB9CgogIC8vIFRlbiBwaW5nczogdGhl
IGxhdGVuY3kgaXMgdGhlIHNob3J0ZXN0IHJvdW5kIHRyaXAsIGluIGZyYW1lcyAoYSBtdWx0aXBs
ZSBvZiBTVEVQKSwgd2l0aCBhIG1hcmdpbi4KICBhc3luYyBtZWFzdXJlKCkgewogICAgbGV0IGJl
c3QgPSA1MDAwOwogICAgZm9yIChsZXQgayA9IDA7IGsgPCAxMDsgayArPSAxKSB7CiAgICAgIGNv
bnN0IHNlbnQgPSBEYXRlLm5vdygpOwogICAgICB0aGlzLnNlbmQoJzxwaW5nPjwvcGluZz4nKTsK
ICAgICAgaWYgKGF3YWl0IHRoaXMucmVhZExpbmUoKSA9PT0gbnVsbCkgcmV0dXJuIG51bGw7CiAg
ICAgIGNvbnN0IHRvb2sgPSBEYXRlLm5vdygpIC0gc2VudDsKICAgICAgaWYgKHRvb2sgPCBiZXN0
KSBiZXN0ID0gdG9vazsKICAgICAgYXdhaXQgc2xlZXAodG9vayA8IDUwMCA/IHRvb2sgOiA1MDAp
OwogICAgfQogICAgaWYgKGJlc3QgPD0gMCkgYmVzdCA9IDE7CiAgICBiZXN0ICs9IDE1OwogICAg
cmV0dXJuIFNURVAgKyBNYXRoLmNlaWwoKGJlc3QgKiAxLjcgKyAwLjE2KSAvIDMzIC8gU1RFUCkg
KiBTVEVQOwogIH0KCiAgYXN5bmMgaGFuZGxlKGxpbmUpIHsKICAgIGNvbnN0IHJvb20gPSB0aGlz
LnJvb207CiAgICBjb25zdCBzbG90ID0gdGhpcy5zbG90OwogICAgY29uc3QgZG9jID0gcGFyc2VY
bWwobGluZSk7CiAgICBjb25zdCBraW5kID0gZG9jLm5hbWU7CiAgICBpZiAoa2luZCA9PT0gJ2Yn
KSB7IC8vIGEgZnJhbWUgb2YgdGhpcyBnYW1lJ3Mga2V5cwogICAgICBjb25zdCBmcmFtZSA9IGlu
dCh0YWdWYWx1ZShkb2MsICdpJykpOwogICAgICBpZiAoZnJhbWUgPT09IDEpIHJvb20ud2luUmVw
b3J0ZWQgPSBmYWxzZTsKICAgICAgaWYgKHRoaXMubGFzdEZyYW1lICsgMSA9PT0gZnJhbWUpIHsK
ICAgICAgICBzbG90LmZyYW1lc1tmcmFtZSAlIEZSQU1FU19LRVBUXSA9IGZpeENvbW1hbmROdW1i
ZXIobGluZSk7CiAgICAgICAgdGhpcy5sYXN0RnJhbWUgPSBmcmFtZTsKICAgICAgfQogICAgICBy
ZXR1cm47CiAgICB9CiAgICBpZiAoa2luZCA9PT0gJ3BrJykgeyAvLyB0aGUgZW5kIG9mIGEgcGFj
a2V0OiB0aGUgb3RoZXJzIG1heSBnZXQgdGhpcyBnYW1lJ3MgZnJhbWVzCiAgICAgIHNsb3QubGFz
dFBhY2tldCA9IHRoaXMubGFzdEZyYW1lOwogICAgICB0aGlzLnJlcXVlc3RGbHVzaGVzKHRydWUp
OwogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAoa2luZCA9PT0gJ3QnKSB7CiAgICAgIHNsb3Qu
dGltZXMucHVzaChpbnQodGFnVmFsdWUoZG9jLCAnZCcpKSk7CiAgICAgIGlmIChzbG90LnRpbWVz
Lmxlbmd0aCA+IDIwKSBzbG90LnRpbWVzLnNoaWZ0KCk7CiAgICAgIHJldHVybjsKICAgIH0KICAg
IGlmIChraW5kID09PSAncnBjJykgewogICAgICByb29tLmNoZWNrU3RlcCh0aGlzLmluZGV4LCBp
bnQodGFnVmFsdWUoZG9jLCAnY2wnKSksIGludCh0YWdWYWx1ZShkb2MsICdycCcpKSk7CiAgICAg
IHJldHVybjsKICAgIH0KICAgIGlmIChraW5kID09PSAnY2hhdCcpIHsKICAgICAgY29uc3QgZnJv
bSA9IGludCh0YWdWYWx1ZShkb2MsICdjJykpOwogICAgICBpZiAoZnJvbSA8IDAgfHwgZnJvbSA+
PSBTTE9UUykgdGhyb3cgbmV3IFhtbEVycm9yKCdubyBzdWNoIGNvbXB1dGVyJyk7CiAgICAgIGlm
ICh0aGlzLmNvbW1hbmQodGFnVmFsdWUoZG9jLCAnbScpKSkgcm9vbS5icm9hZGNhc3QobGluZSk7
CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChraW5kID09PSAncGF1c2VnYW1lJyB8fCBraW5k
ID09PSAncmVzdW1lZ2FtZScpIHsKICAgICAgc2xvdC5wYXVzZWQgPSBraW5kID09PSAncGF1c2Vn
YW1lJzsKICAgICAgaWYgKHJvb20uZmlnaHRpbmdOb3cpIHJvb20uam90KGAke3Nsb3QubmFtZX0g
JHtraW5kID09PSAncGF1c2VnYW1lJyA/ICdwYXVzZXMnIDogJ3Jlc3VtZXMnfSBhdCBmcmFtZSAk
e3Nsb3QubGFzdFBhY2tldH1gKTsKICAgICAgcm9vbS5icm9hZGNhc3RMaXN0KC0xLCAtMSk7CiAg
ICAgIHJldHVybjsKICAgIH0KICAgIGlmIChraW5kID09PSAnc3RhcnRjb3VudCcpIHJldHVybiB0
aGlzLnN0YXJ0Q291bnQoZG9jKTsKICAgIGlmIChraW5kID09PSAnY2FuY2VsY291bnQnKSB7CiAg
ICAgIGNvbnN0IGNvdW50ZG93biA9IHJvb20uY291bnRkb3duOwogICAgICBpZiAoY291bnRkb3du
Lm9uICYmIChjb3VudGRvd24uYWN0aW9uID09PSAnY2xpY2tmaWdodCcgfHwgY291bnRkb3duLmFj
dGlvbiA9PT0gdGFnVmFsdWUoZG9jLCAnYWN0aW9uJykpKSB7CiAgICAgICAgY291bnRkb3duLm9u
ID0gZmFsc2U7CiAgICAgICAgY291bnRkb3duLmFjdGlvbiA9ICcnOwogICAgICAgIGNvdW50ZG93
bi5jb3VudCA9IENPVU5URE9XTjsKICAgICAgICByb29tLmJyb2FkY2FzdENsaWNrKHRoaXMuaW5k
ZXgsICdjbGlja2NhbmNlbCcpOwogICAgICAgIHJvb20uYnJvYWRjYXN0KCc8Y2FuY2VsY291bnQ+
PC9jYW5jZWxjb3VudD4nKTsKICAgICAgfQogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAoa2lu
ZCA9PT0gJ3NldHRpbmcnKSB7CiAgICAgIGlmIChyb29tLnBhZ2UgPT09ICdXQUlUUk9PTScpIHsK
ICAgICAgICBjb25zdCBhbGxvdyA9IGJ5VGFnKGRvYywgJ3dhaXR3aGVuZmlnaHQnKTsKICAgICAg
ICBpZiAoYWxsb3cubGVuZ3RoKSByb29tLmFsbG93Sm9pbldoZW5GaWdodGluZyA9IHZhbHVlT2Yo
YWxsb3dbMF0pID09PSAnMSc7CiAgICAgICAgcm9vbS5icm9hZGNhc3RTZXR0aW5nKHRoaXMuaW5k
ZXgpOwogICAgICB9CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChraW5kID09PSAnZ2FtZXNl
dHRpbmcnKSByZXR1cm4gdGhpcy5nYW1lU2V0dGluZyhkb2MpOwogICAgaWYgKGtpbmQgPT09ICdj
bGlja2JhY2snKSByZXR1cm4gdGhpcy5jbGlja0JhY2soZG9jKTsKICAgIGlmIChraW5kID09PSAn
cGFnZScpIHsKICAgICAgc2xvdC5wYWdlID0gdmFsdWVPZihkb2MpOwogICAgICBzbG90LmZpZ2h0
aW5nID0gc2xvdC5wYWdlID09PSAnRklHSFRJTkcnOwogICAgICByb29tLmJyb2FkY2FzdExpc3Qo
LTEsIC0xKTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKGtpbmQgPT09ICdpbmZvJykgcmV0
dXJuIHRoaXMudXBkYXRlSW5mbyhkb2MpOwogICAgaWYgKGtpbmQgPT09ICdhZGRwbGF5ZXInKSBy
ZXR1cm4gdGhpcy5hZGRQbGF5ZXIoZG9jKTsKICAgIGlmIChraW5kID09PSAnZGVsbWFuJykgewog
ICAgICBpZiAocm9vbS5wYWdlICE9PSAnQ0hBUk1FTlUnKSByZXR1cm47CiAgICAgIGNvbnN0IGlu
ZGV4ID0gaW50KHZhbHVlT2YoZG9jKSk7CiAgICAgIGNvbnN0IG1hbiA9IHJvb20ubWVuW2luZGV4
XTsKICAgICAgaWYgKCFtYW4pIHRocm93IG5ldyBYbWxFcnJvcignbm8gc3VjaCBtYW4nKTsKICAg
ICAgaWYgKG1hbi5leGlzdHMgJiYgKChtYW4uY29udHJvbGxlciA9PT0gLTEgJiYgIXJvb20uY291
bnRkb3duLm9uKSB8fCBtYW4uY2xpZW50ID09PSB0aGlzLmluZGV4KSkgewogICAgICAgIG1hbi5l
eGlzdHMgPSBmYWxzZTsKICAgICAgICBmb3IgKGNvbnN0IG90aGVyIG9mIHJvb20ubWVuKSBpZiAo
b3RoZXIuZXhpc3RzICYmIG90aGVyLmNvbW1hbmRlciA9PT0gaW5kZXgpIG90aGVyLmV4aXN0cyA9
IGZhbHNlOwogICAgICAgIHJvb20uYnJvYWRjYXN0TWVuKDEpOwogICAgICB9CiAgICAgIHJldHVy
bjsKICAgIH0KICAgIGlmIChraW5kID09PSAnYWRkY29tJykgewogICAgICBpZiAocm9vbS5wYWdl
ICE9PSAnQ0hBUk1FTlUnKSByZXR1cm47CiAgICAgIGlmICghcm9vbS5jb3VudGRvd24ub24gJiYg
dGhpcy5hZGRDb21wdXRlcigpKSB7CiAgICAgICAgdGhpcy5saW1pdE1lbigpOwogICAgICAgIHJv
b20uYnJvYWRjYXN0TWVuKDEpOwogICAgICB9CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChr
aW5kID09PSAnYWRkc29sZGllcicpIHJldHVybiB0aGlzLmFkZFNvbGRpZXIoZG9jKTsKICAgIGlm
IChraW5kID09PSAncmVkb3JhbmRvbScpIHsKICAgICAgaWYgKHJvb20ucGFnZSAhPT0gJ0NIQVJN
RU5VJykgcmV0dXJuOwogICAgICBpZiAoIXJvb20uY291bnRkb3duLm9uKSB7CiAgICAgICAgZm9y
IChsZXQgaW5kZXggPSAwOyBpbmRleCA8IE1FTjsgaW5kZXggKz0gMSkgaWYgKHJvb20ubWVuW2lu
ZGV4XS5leGlzdHMgJiYgcm9vbS5tZW5baW5kZXhdLnJhbmRvbSkgdGhpcy5waWNrQ2hhcmFjdGVy
KGluZGV4KTsKICAgICAgICByb29tLmJyb2FkY2FzdE1lbigwKTsKICAgICAgfQogICAgICByZXR1
cm47CiAgICB9CiAgICBpZiAoa2luZCA9PT0gJ21hbnRlYW0nKSB7CiAgICAgIGlmIChyb29tLnBh
Z2UgIT09ICdDSEFSTUVOVScpIHJldHVybjsKICAgICAgY29uc3QgaW5kZXggPSBpbnQodGFnVmFs
dWUoZG9jLCAnaScpKTsKICAgICAgY29uc3QgbWFuID0gcm9vbS5tZW5baW5kZXhdOwogICAgICBp
ZiAoIW1hbikgdGhyb3cgbmV3IFhtbEVycm9yKCdubyBzdWNoIG1hbicpOwogICAgICBpZiAobWFu
LmV4aXN0cyAmJiAobWFuLmNvbnRyb2xsZXIgPT09IC0xIHx8IG1hbi5jbGllbnQgPT09IHRoaXMu
aW5kZXgpKSB7CiAgICAgICAgY29uc3QgdGVhbSA9IGludCh0YWdWYWx1ZShkb2MsICd0ZWFtJykp
OwogICAgICAgIG1hbi50ZWFtID0gdGVhbTsKICAgICAgICBmb3IgKGNvbnN0IG90aGVyIG9mIHJv
b20ubWVuKSBpZiAob3RoZXIuZXhpc3RzICYmIG90aGVyLmNvbW1hbmRlciA9PT0gaW5kZXgpIG90
aGVyLnRlYW0gPSB0ZWFtOwogICAgICAgIGlmIChyb29tLm1vZGUgPT09ICdCQVRUTEVNT0RFJyAm
JiBtYW4uY29udHJvbGxlciA+PSAwKSB7CiAgICAgICAgICByb29tLm1lbi5mb3JFYWNoKChvdGhl
ciwgaykgPT4geyBpZiAoayAhPT0gaW5kZXggJiYgb3RoZXIuZXhpc3RzICYmIG90aGVyLmNsaWVu
dCA9PT0gbWFuLmNsaWVudCkgb3RoZXIudGVhbSA9IHRlYW07IH0pOwogICAgICAgIH0KICAgICAg
ICByb29tLmJyb2FkY2FzdE1lbigwKTsKICAgICAgfQogICAgICByZXR1cm47CiAgICB9CiAgICBp
ZiAoa2luZCA9PT0gJ21hbmNoYXInKSByZXR1cm4gdGhpcy5jaG9vc2VDaGFyYWN0ZXIoZG9jKTsK
ICAgIGlmIChraW5kID09PSAnaW5jcmVhc2VsYXRlbmN5JykgewogICAgICBzbG90LmxhdGVuY3kg
Kz0gMjsKICAgICAgc2xvdC5sYXRlbmN5VGFyZ2V0ICs9IDI7CiAgICAgIHJvb20uYnJvYWRjYXN0
TGlzdCgtMSwgLTEpOwogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAoa2luZCA9PT0gJ3JlbWVh
c3VyZScpIHsKICAgICAgbGV0IGJlc3QgPSA1MDAwOwogICAgICBmb3IgKGxldCBrID0gMDsgayA8
IDEwOyBrICs9IDEpIHsKICAgICAgICBjb25zdCBzZW50ID0gRGF0ZS5ub3coKTsKICAgICAgICB0
aGlzLnNlbmQoJzxwaW5nPjwvcGluZz4nKTsKICAgICAgICBmb3IgKGxldCByZXBseSA9IGF3YWl0
IHRoaXMucmVhZExpbmUoKTsgcmVwbHkgIT09ICc8cGluZ29rPjwvcGluZ29rPic7IHJlcGx5ID0g
YXdhaXQgdGhpcy5yZWFkTGluZSgpKSB7CiAgICAgICAgICBpZiAocmVwbHkgPT09IG51bGwpIHRo
cm93IG5ldyBYbWxFcnJvcignY2xvc2VkJyk7CiAgICAgICAgfQogICAgICAgIGNvbnN0IHRvb2sg
PSBEYXRlLm5vdygpIC0gc2VudDsKICAgICAgICBpZiAodG9vayA8IGJlc3QpIGJlc3QgPSB0b29r
OwogICAgICAgIGF3YWl0IHNsZWVwKHRvb2sgPCA1MDAgPyB0b29rIDogNTAwKTsKICAgICAgfQog
ICAgICBpZiAoYmVzdCA8PSAwKSBiZXN0ID0gMTsKICAgICAgYmVzdCArPSAxNTsKICAgICAgc2xv
dC5sYXRlbmN5ID0gU1RFUCArIE1hdGguY2VpbCgoYmVzdCAqIDEuNyArIDAuMTYpIC8gMzMgLyBT
VEVQKSAqIFNURVA7CiAgICAgIHNsb3QubGF0ZW5jeVRhcmdldCA9IHNsb3QubGF0ZW5jeTsKICAg
ICAgc2xvdC5sYXRlbmN5U2hvd24gPSBzbG90LmxhdGVuY3k7CiAgICAgIHJvb20uYnJvYWRjYXN0
TGlzdCgtMSwgLTEpOwogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAoa2luZCA9PT0gJ3N0YXJ0
ZWRnYW1lJykgewogICAgICBzbG90LmZpZ2h0aW5nID0gdHJ1ZTsKICAgICAgc2xvdC5oYXNQbGF5
ZXIgPSBmYWxzZTsKICAgICAgdGhpcy5yZXNldEZyYW1lcygpOwogICAgICBmb3IgKGxldCBrID0g
MDsgayA8IDM7IGsgKz0gMSkgewogICAgICAgIGlmICghcm9vbS5tZW5bdGhpcy5pbmRleCAqIDMg
KyBrXS5leGlzdHMpIHsgc2xvdC5oYXNQbGF5ZXIgPSB0cnVlOyBicmVhazsgfQogICAgICB9CiAg
ICAgIHNsb3Quc3RhcnRlZCA9IHRydWU7CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmIChraW5k
ID09PSAnd2ludGVhbScpIHsKICAgICAgY29uc3QgdGVhbSA9IGludCh0YWdWYWx1ZShkb2MsICd3
aW50ZWFtJykpOwogICAgICBpZiAoIXJvb20ud2luUmVwb3J0ZWQpIHsKICAgICAgICByb29tLndp
blJlcG9ydGVkID0gdHJ1ZTsKICAgICAgICByb29tLmxvZyhgaGYgcm9vbSAke3Jvb20ubnVtYmVy
fTogJHtyb29tLm1vZGV9IHdvbiBieSAke3RlYW19YCk7CiAgICAgICAgcm9vbS5qb3QoYCR7cm9v
bS5tb2RlfSB3b24gYnkgdGVhbSAke3RlYW19IChyZXBvcnRlZCBieSAke3Nsb3QubmFtZX0gYXQg
ZnJhbWUgJHtzbG90Lmxhc3RQYWNrZXR9KWApOwogICAgICB9CiAgICB9CiAgfQoKICAvLyBpLmko
KTogdGhpcyBnYW1lJ3MgcGFja2V0IGNhbWUgKG5vdzogdHJ1ZSkgb3IgaXQgbGVmdDsgZWFjaCBv
dGhlciBmaWdodGluZyBnYW1lIGdldHMgYSBzZW5kLiBUaGUKICAvLyBvcmlnaW5hbCdzIGZyYW1l
IHNlbmRlcnMgbG9va2VkIGV2ZXJ5IDEwIG1zOyBhIHBhY2tldCdzIGZyYW1lcyBnbyBvbiBhdCBv
bmNlIGhlcmUsIHVwIHRvIDEwIG1zIHNvb25lci4KICByZXF1ZXN0Rmx1c2hlcyhub3cgPSBmYWxz
ZSkgewogICAgY29uc3Qgcm9vbSA9IHRoaXMucm9vbTsKICAgIGlmICghcm9vbS5maWdodGluZ05v
dykgcmV0dXJuOwogICAgZm9yIChsZXQgaW5kZXggPSAwOyBpbmRleCA8IENMSUVOVFM7IGluZGV4
ICs9IDEpIHsKICAgICAgY29uc3Qgb3RoZXIgPSByb29tLnNsb3RzW2luZGV4XTsKICAgICAgaWYg
KGluZGV4ID09PSB0aGlzLmluZGV4IHx8ICFvdGhlci5maWdodGluZykgY29udGludWU7CiAgICAg
IGlmIChub3cgJiYgIXJvb20uc3RhcnRpbmcgJiYgb3RoZXIuY29ubmVjdGlvbikgb3RoZXIuY29u
bmVjdGlvbi5zZW5kRnJhbWVzKCk7CiAgICAgIGVsc2Ugb3RoZXIuZmx1c2hlcyArPSAxOwogICAg
fQogIH0KCiAgLy8gaS5iKCk6IHRoZSBmcmFtZXMgb2YgdGhlIG90aGVycyB0aGlzIGdhbWUgaGFz
IG5vdCBoYWQsIGFzIGxvbmcgYXMgZXZlcnkgb3RoZXIgZ2FtZSBzZW50IHRoZW0uCiAgc2VuZEZy
YW1lcygpIHsKICAgIGNvbnN0IHJvb20gPSB0aGlzLnJvb207CiAgICBsZXQgdGV4dCA9ICcnOwog
ICAgZm9yICg7OykgewogICAgICBjb25zdCB0ID0gdGhpcy5uZXh0RnJhbWU7CiAgICAgIGxldCBj
b21wbGV0ZSA9IHRydWU7CiAgICAgIGxldCBhbnkgPSBmYWxzZTsKICAgICAgZm9yIChsZXQgaW5k
ZXggPSAwOyBpbmRleCA8IENMSUVOVFM7IGluZGV4ICs9IDEpIHsKICAgICAgICBpZiAoaW5kZXgg
PT09IHRoaXMuaW5kZXgpIGNvbnRpbnVlOwogICAgICAgIGNvbnN0IG90aGVyID0gcm9vbS5zbG90
c1tpbmRleF07CiAgICAgICAgaWYgKCFvdGhlci5maWdodGluZyAmJiBvdGhlci5sZWZ0RnJhbWUg
PCB0KSBjb250aW51ZTsKICAgICAgICBhbnkgPSB0cnVlOwogICAgICAgIGlmIChvdGhlci5sYXN0
UGFja2V0IDwgdCkgeyBjb21wbGV0ZSA9IGZhbHNlOyBicmVhazsgfQogICAgICB9CiAgICAgIGlm
ICghY29tcGxldGUgfHwgIWFueSkgYnJlYWs7CiAgICAgIGxldCBwYXJ0ID0gJyc7CiAgICAgIGZv
ciAobGV0IGluZGV4ID0gMDsgaW5kZXggPCBDTElFTlRTOyBpbmRleCArPSAxKSB7CiAgICAgICAg
aWYgKGluZGV4ID09PSB0aGlzLmluZGV4KSBjb250aW51ZTsKICAgICAgICBjb25zdCBvdGhlciA9
IHJvb20uc2xvdHNbaW5kZXhdOwogICAgICAgIGlmICgob3RoZXIuZmlnaHRpbmcgfHwgb3RoZXIu
bGVmdEZyYW1lID49IHQpICYmIG90aGVyLmxhc3RQYWNrZXQgPj0gdCkgcGFydCArPSBvdGhlci5m
cmFtZXNbdCAlIEZSQU1FU19LRVBUXSB8fCAnJzsKICAgICAgfQogICAgICBpZiAoIXBhcnQpIGJy
ZWFrOwogICAgICB0ZXh0ICs9IHBhcnQ7CiAgICAgIHRoaXMubmV4dEZyYW1lICs9IDE7CiAgICB9
CiAgICBpZiAoIXRleHQpIHJldHVybjsKICAgIGlmICh0aGlzLnF1ZXVlZCkgewogICAgICB0ZXh0
ICs9IHRoaXMucXVldWVkOwogICAgICB0aGlzLnF1ZXVlZCA9ICcnOwogICAgfQogICAgdGhpcy5z
ZW5kKHRleHQpOwogIH0KCiAgcmVzZXRGcmFtZXMoKSB7IC8vIGkuYygpCiAgICB0aGlzLmxhc3RG
cmFtZSA9IC0xOwogICAgdGhpcy5uZXh0RnJhbWUgPSAwOwogICAgdGhpcy5xdWV1ZWQgPSAnJzsK
ICB9CgogIC8vIGkuYSgpOiB0aGlzIGNvbXB1dGVyIGxlYXZlcyB0aGUgcm9vbS4KICBsZWF2ZSgp
IHsKICAgIGlmICh0aGlzLmluZGV4ID09PSAtMSkgcmV0dXJuOwogICAgY29uc3Qgcm9vbSA9IHRo
aXMucm9vbTsKICAgIGNvbnN0IGluZGV4ID0gdGhpcy5pbmRleDsKICAgIHRoaXMucmVxdWVzdEZs
dXNoZXMoKTsKICAgIGNvbnN0IHNsb3QgPSByb29tLnNsb3RzW2luZGV4XTsKICAgIGlmIChzbG90
Lm9ubGluZSAmJiBzbG90LmNvbm5lY3Rpb24gPT09IHRoaXMpIHsKICAgICAgZm9yIChjb25zdCBt
YW4gb2Ygcm9vbS5tZW4pIHsKICAgICAgICBpZiAobWFuLmNsaWVudCAhPT0gaW5kZXggJiYgKG1h
bi5jb21tYW5kZXIgPCBpbmRleCAqIDMgfHwgbWFuLmNvbW1hbmRlciA+IGluZGV4ICogMyArIDIp
KSBjb250aW51ZTsKICAgICAgICBPYmplY3QuYXNzaWduKG1hbiwgbmV3TWFuKCksIHsgcmFuZG9t
OiB0cnVlIH0pOwogICAgICAgIG1hbi5jaGFyID0gJyc7CiAgICAgIH0KICAgICAgc2xvdC5hZG1p
biA9IGZhbHNlOwogICAgICBzbG90Lm9ubGluZSA9IGZhbHNlOwogICAgICBpZiAoc2xvdC5sYXN0
UGFja2V0ID4gMCkgc2xvdC5sZWZ0RnJhbWUgPSBzbG90Lmxhc3RQYWNrZXQ7CiAgICAgIHNsb3Qu
ZmlnaHRpbmcgPSBmYWxzZTsKICAgICAgc2xvdC5oYXNQbGF5ZXIgPSBmYWxzZTsKICAgICAgc2xv
dC5jb25uZWN0aW9uID0gbnVsbDsKICAgICAgaWYgKCFyb29tLmZpZ2h0aW5nTm93KSByb29tLmJy
b2FkY2FzdE1lbigxKTsKICAgICAgcm9vbS5icm9hZGNhc3RMaXN0KC0xLCBpbmRleCk7CiAgICAg
IHRoaXMuaW5kZXggPSAtMTsKICAgICAgcm9vbS5sb2coYGhmIHJvb20gJHtyb29tLm51bWJlcn06
ICR7dGhpcy5uYW1lfSBsZWF2ZXNgKTsKICAgICAgcm9vbS5qb3QoYCR7dGhpcy5uYW1lfSBsZWF2
ZXMke3RoaXMua2lja2VkID8gJyAodGFrZW4gb3V0KScgOiAnJ30ke3Jvb20uZmlnaHRpbmdOb3cg
PyBgIGR1cmluZyBhIGZpZ2h0LCBhdCBmcmFtZSAke3Nsb3QubGVmdEZyYW1lfWAgOiAnJ31gKTsK
ICAgICAgcm9vbS5yZWNvdW50KCk7CiAgICAgIHJvb20uYW5ub3VuY2VQZWVycygpOwogICAgfQog
ICAgdGhpcy5pbmRleCA9IC0xOwogIH0KCiAgLy8gLS0tLSB3aGF0IHRoZSBzZXJ2ZXIgc2VuZHMg
b25lIGdhbWUKICBzZW5kU2V0dGluZyhjaWQpIHsgLy8gaS5hKGludCkKICAgIHRoaXMuc2VuZChg
PHNldHRpbmc+JHtjaWQgIT09IC0xID8gYDxjPiR7Y2lkfTwvYz5gIDogJyd9PHdhaXR3aGVuZmln
aHQ+JHt0aGlzLnJvb20uYWxsb3dKb2luV2hlbkZpZ2h0aW5nID8gMSA6IDB9PC93YWl0d2hlbmZp
Z2h0Pjwvc2V0dGluZz5gKTsKICB9CgogIHNlbmRHYW1lU2V0dGluZyhjaWQpIHsgLy8gaS5iKGlu
dCkKICAgIGNvbnN0IHJvb20gPSB0aGlzLnJvb207CiAgICB0aGlzLnNlbmQoYDxnYW1lc2V0dGlu
Zz4ke2NpZCAhPT0gLTEgPyBgPGM+JHtjaWR9PC9jPmAgOiAnJ308YmdpZD4ke3Jvb20uYmFja2dy
b3VuZH08L2JnaWQ+PG11c2ljaWQ+JHtyb29tLm11c2ljfTwvbXVzaWNpZD5gCiAgICAgICsgYDxt
cD4ke3Jvb20ubXVsdGlwbGFuZSA/IDEgOiAwfTwvbXA+PGJncmFuZG9tPiR7cm9vbS5iYWNrZ3Jv
dW5kUmFuZG9tID8gMSA6IDB9PC9iZ3JhbmRvbT5gCiAgICAgICsgYDxtdXNpY3JhbmRvbT4ke3Jv
b20ubXVzaWNSYW5kb20gPyAxIDogMH08L211c2ljcmFuZG9tPjxob3JzZT4ke3Jvb20uaG9yc2Vz
fTwvaG9yc2U+YAogICAgICArIGA8Z2lhbnRvYmo+JHtyb29tLmdpYW50T2JqZWN0c308L2dpYW50
b2JqPjxkaWZmPiR7cm9vbS5kaWZmaWN1bHR5fTwvZGlmZj48bm9ybGV2PiR7cm9vbS5ub3JtYWxp
emVMZXZlbH08L25vcmxldj5gCiAgICAgICsgYDxkaW5vPiR7cm9vbS5kaW5vc2F1cnN9PC9kaW5v
Pjx0ZXN0dHJvb3A+JHtyb29tLnRlc3RUcm9vcHN9PC90ZXN0dHJvb3A+PHNvbGRpZXJudW1iZXI+
JHtyb29tLnNvbGRpZXJOdW1iZXJ9PC9zb2xkaWVybnVtYmVyPmAKICAgICAgKyBgPHNvbGRpZXJy
ZXNlcnZlZD4ke3Jvb20uc29sZGllclJlc2VydmVkfTwvc29sZGllcnJlc2VydmVkPjxzdG9yeWk+
JHtyb29tLnN0b3J5fTwvc3RvcnlpPmAKICAgICAgKyBgPGJhdHRsZXR5cGU+JHtyb29tLmJhdHRs
ZVR5cGV9PC9iYXR0bGV0eXBlPjxwcmVzZXR0eXBlPiR7cm9vbS5wcmVzZXR9PC9wcmVzZXR0eXBl
PjwvZ2FtZXNldHRpbmc+YCk7CiAgfQoKICBzZW5kTGlzdChqb2luZWQsIHF1aXQpIHsgLy8gaS5h
KGludCwgaW50KQogICAgbGV0IHRleHQgPSBgPGxpc3Q+PGNpZD4ke3RoaXMuaW5kZXh9PC9jaWQ+
YDsKICAgIGlmIChqb2luZWQgIT09IC0xKSB0ZXh0ICs9IGA8am9pbl9jaWQ+JHtqb2luZWR9PC9q
b2luX2NpZD5gOwogICAgaWYgKHF1aXQgIT09IC0xKSB0ZXh0ICs9IGA8cXVpdF9jaWQ+JHtxdWl0
fTwvcXVpdF9jaWQ+YDsKICAgIGZvciAoY29uc3Qgc2xvdCBvZiB0aGlzLnJvb20uc2xvdHMpIHsK
ICAgICAgdGV4dCArPSBgPGluZm8+PG5hbWU+PCFbQ0RBVEFbJHtzbG90Lm5hbWV9XV0+PC9uYW1l
PjxvbmxpbmU+JHtzbG90Lm9ubGluZSA/IDEgOiAwfTwvb25saW5lPmAKICAgICAgICArIGA8aGFz
cGxheWVyPiR7c2xvdC5oYXNQbGF5ZXIgPyAxIDogMH08L2hhc3BsYXllcj48Y2M+JHtzbG90LmNj
fTwvY2M+PHBhdXNlZ2FtZT4ke3Nsb3QucGF1c2VkID8gMSA6IDB9PC9wYXVzZWdhbWU+YAogICAg
ICAgICsgYDxsYXRlbmN5PiR7c2xvdC5sYXRlbmN5fTwvbGF0ZW5jeT48cGFnZT4ke3Nsb3QucGFn
ZX08L3BhZ2U+YDsKICAgICAgZm9yIChsZXQgayA9IDA7IGsgPCAzOyBrICs9IDEpIHRleHQgKz0g
YDxwPjwhW0NEQVRBWyR7c2xvdC5wbGF5ZXJzW2tdfV1dPjwvcD5gOwogICAgICB0ZXh0ICs9IGA8
bGVhdmVfZj4ke3Nsb3QubGVmdEZyYW1lfTwvbGVhdmVfZj48L2luZm8+YDsKICAgIH0KICAgIHRo
aXMuc2VuZCh0ZXh0ICsgJzwvbGlzdD4nKTsKICB9CgogIHNlbmRNZW4oY2hhbmdlZCkgeyAvLyBp
LmMoaW50KQogICAgbGV0IHRleHQgPSBgPG1hbmxpc3Q+PG51bWNoYW5nZWQ+JHtjaGFuZ2VkfTwv
bnVtY2hhbmdlZD5gOwogICAgZm9yIChjb25zdCBtYW4gb2YgdGhpcy5yb29tLm1lbikgewogICAg
ICB0ZXh0ICs9IGA8bWFuPjxjaWQ+JHttYW4uY2xpZW50fTwvY2lkPjxjb24+JHttYW4uY29udHJv
bGxlcn08L2Nvbj48dGVhbT4ke21hbi50ZWFtfTwvdGVhbT48Y2hhcj4ke21hbi5jaGFyfTwvY2hh
cj5gCiAgICAgICAgKyBgPGx2PiR7bWFuLmxldmVsfTwvbHY+PGNvbW0+JHttYW4uY29tbWFuZGVy
fTwvY29tbT48cmFuZD4ke21hbi5yYW5kb20gPyAxIDogMH08L3JhbmQ+PGV4aXN0PiR7bWFuLmV4
aXN0cyA/IDEgOiAwfTwvZXhpc3Q+PC9tYW4+YDsKICAgIH0KICAgIHRoaXMuc2VuZCh0ZXh0ICsg
JzwvbWFubGlzdD4nKTsKICB9CgogIG5vdGljZSh0ZXh0KSB7IC8vIGkuYihTdHJpbmcpOiBhIGxp
bmUgZnJvbSB0aGUgc2VydmVyIHRvIHRoaXMgZ2FtZSBvbmx5CiAgICB0aGlzLnNlbmQoYDxjaGF0
PjxjPiR7U0VSVkVSX1NMT1R9PC9jPjxtPjwhW0NEQVRBWzxmb250IGNvbG9yPSIjRkZGRkFBIj4k
e3RleHR9PC9mb250Pl1dPjwvbT48L2NoYXQ+YCk7CiAgfQoKICBhbm5vdW5jZSh0ZXh0KSB7IC8v
IGkuZShTdHJpbmcpOiBhIGxpbmUgZnJvbSB0aGUgc2VydmVyIHRvIGV2ZXJ5b25lCiAgICB0aGlz
LnJvb20uYnJvYWRjYXN0KGA8Y2hhdD48Yz4ke1NFUlZFUl9TTE9UfTwvYz48bT48IVtDREFUQVs8
Zm9udCBjb2xvcj0iI0ZGQ0NGRiI+JHt0ZXh0fTwvZm9udD5dXT48L20+PC9jaGF0PmApOwogIH0K
CiAgLy8gLS0tLSB0aGUgd2FpdGluZyByb29tIGFuZCB0aGUgbWVudXMKICBzdGFydENvdW50KGRv
YykgewogICAgY29uc3Qgcm9vbSA9IHRoaXMucm9vbTsKICAgIGNvbnN0IGNvdW50ZG93biA9IHJv
b20uY291bnRkb3duOwogICAgaWYgKGNvdW50ZG93bi5vbikgcmV0dXJuOwogICAgY29uc3QgYWN0
aW9uID0gdGFnVmFsdWUoZG9jLCAnYWN0aW9uJyk7CiAgICBjb25zdCBwYWdlID0gdGFnVmFsdWUo
ZG9jLCAncGFnZScpOwogICAgbGV0IHRvZ2V0aGVyID0gdHJ1ZTsKICAgIGZvciAoY29uc3Qgc2xv
dCBvZiByb29tLm9ubGluZSgpKSB7CiAgICAgIGlmIChwYWdlID09PSAnRklHSFRJTkcnID8gc2xv
dC5wYWdlICE9PSAnRklHSFRJTkcnICYmIHNsb3QucGFnZSAhPT0gJ1dBSVRST09NJyA6IHNsb3Qu
cGFnZSAhPT0gcGFnZSkgeyB0b2dldGhlciA9IGZhbHNlOyBicmVhazsgfQogICAgfQogICAgaWYg
KHJvb20ucGFnZSAhPT0gcGFnZSB8fCAhdG9nZXRoZXIpIHJldHVybjsKICAgIGNvbnN0IHN0YXJ0
ID0gKHdoYXQsIGNvdW50ID0gQ09VTlRET1dOLCBzaG93biA9IHdoYXQpID0+IHsKICAgICAgY291
bnRkb3duLm9uID0gdHJ1ZTsKICAgICAgY291bnRkb3duLmFjdGlvbiA9IHdoYXQ7CiAgICAgIGNv
dW50ZG93bi5jb3VudCA9IGNvdW50OwogICAgICByb29tLmJyb2FkY2FzdENsaWNrKHRoaXMuaW5k
ZXgsIHNob3duKTsKICAgIH07CiAgICBjb25zdCB6ZXJvID0gKCkgPT4gYnlUYWcoZG9jLCAnemVy
bycpLmxlbmd0aCAmJiB2YWx1ZU9mKGJ5VGFnKGRvYywgJ3plcm8nKVswXSkgPT09ICd0cnVlJzsK
ICAgIGlmIChyb29tLnBhZ2UgPT09ICdXQUlUUk9PTScgJiYgKGFjdGlvbiA9PT0gJ2NsaWNrdnMn
IHx8IGFjdGlvbiA9PT0gJ2NsaWNrc3RvcnknIHx8IGFjdGlvbiA9PT0gJ2NsaWNrYmF0dGxlJykp
IHsKICAgICAgc3RhcnQoYWN0aW9uKTsKICAgIH0gZWxzZSBpZiAocm9vbS5wYWdlID09PSAnQ0hB
Uk1FTlUnICYmIGFjdGlvbiA9PT0gJ2NsaWNrbmV4dCcpIHsKICAgICAgaWYgKHRoaXMuY2FuU3Rh
cnQoKSkgc3RhcnQoYWN0aW9uLCBDT1VOVERPV04sIHJvb20ubW9kZSA9PT0gJ0JBVFRMRU1PREUn
IHx8IHJvb20ubW9kZSA9PT0gJ1NUT1JZTU9ERScgPyAnY2xpY2tmaWdodCcgOiBhY3Rpb24pOwog
ICAgfSBlbHNlIGlmICgocm9vbS5wYWdlID09PSAnU1RPUllNRU5VJyB8fCByb29tLnBhZ2UgPT09
ICdCQVRUTEVTRVRUSU5HTUVOVScpICYmIGFjdGlvbiA9PT0gJ2NsaWNrbmV4dCcpIHsKICAgICAg
c3RhcnQoYWN0aW9uKTsKICAgIH0gZWxzZSBpZiAocm9vbS5wYWdlID09PSAnR0FNRVNFVFRJTkdN
RU5VJyAmJiBhY3Rpb24gPT09ICdjbGlja2ZpZ2h0JykgewogICAgICBzdGFydChhY3Rpb24pOwog
ICAgfSBlbHNlIGlmIChyb29tLmZpZ2h0aW5nTm93ICYmIGFjdGlvbiA9PT0gJ3F1aXRnYW1lJykg
ewogICAgICBjb25zdCBpc1plcm8gPSB6ZXJvKCk7CiAgICAgIHN0YXJ0KGFjdGlvbiwgaXNaZXJv
ID8gMSA6IENPVU5URE9XTiAqIDIpOwogICAgfSBlbHNlIGlmIChyb29tLmZpZ2h0aW5nTm93ICYm
IGFjdGlvbiA9PT0gJ3Jlc3RhcnRnYW1lJykgewogICAgICBpZiAocm9vbS5iYWNrZ3JvdW5kUmFu
ZG9tKSByb29tLnBpY2tCYWNrZ3JvdW5kKCk7CiAgICAgIGZvciAobGV0IGluZGV4ID0gMDsgaW5k
ZXggPCBNRU47IGluZGV4ICs9IDEpIGlmIChyb29tLm1lbltpbmRleF0uZXhpc3RzICYmIHJvb20u
bWVuW2luZGV4XS5yYW5kb20pIHRoaXMucGlja0NoYXJhY3RlcihpbmRleCk7CiAgICAgIGlmIChy
b29tLm11c2ljUmFuZG9tKSByb29tLnBpY2tNdXNpYygpOwogICAgICBzdGFydChhY3Rpb24sIENP
VU5URE9XTiAqIDIpOwogICAgICBpZiAoemVybygpKSBjb3VudGRvd24uY291bnQgPSAxOwogICAg
fSBlbHNlIGlmIChyb29tLmZpZ2h0aW5nTm93ICYmIGFjdGlvbiA9PT0gJ25leHRzdGFnZScpIHsK
ICAgICAgc3RhcnQoYWN0aW9uLCBDT1VOVERPV04gKiAyKTsKICAgICAgaWYgKHplcm8oKSkgY291
bnRkb3duLmNvdW50ID0gMTsKICAgIH0KICB9CgogIC8vIGkuZCgpOiB3aGV0aGVyIHRoZSBjaGFy
YWN0ZXIgbWVudSBtYXkgZ28gb24uCiAgY2FuU3RhcnQoKSB7CiAgICBjb25zdCByb29tID0gdGhp
cy5yb29tOwogICAgY29uc3QgcGVyVGVhbSA9IFswLCAwLCAwLCAwLCAwXTsKICAgIGxldCBtZW4g
PSAwOwogICAgbGV0IGh1bWFucyA9IDA7CiAgICBmb3IgKGNvbnN0IG1hbiBvZiByb29tLm1lbikg
ewogICAgICBpZiAoIW1hbi5leGlzdHMpIGNvbnRpbnVlOwogICAgICBpZiAobWFuLmNvbnRyb2xs
ZXIgIT09IC0xICYmIHJvb20uc2xvdHNbbWFuLmNsaWVudF0gJiYgcm9vbS5zbG90c1ttYW4uY2xp
ZW50XS5vbmxpbmUpIGh1bWFucyArPSAxOwogICAgICBtZW4gKz0gMTsKICAgICAgcGVyVGVhbVtt
YW4udGVhbSArIDFdICs9IDE7CiAgICB9CiAgICBsZXQgdGVhbXMgPSBwZXJUZWFtWzBdOwogICAg
bGV0IGNyb3dkZWQgPSBmYWxzZTsKICAgIGZvciAobGV0IGsgPSAxOyBrIDwgNTsgayArPSAxKSB7
CiAgICAgIGlmIChwZXJUZWFtW2tdID4gMCkgdGVhbXMgKz0gMTsKICAgICAgaWYgKHBlclRlYW1b
a10gPiA1KSBjcm93ZGVkID0gdHJ1ZTsKICAgIH0KICAgIGNvbnN0IHJlZnVzZSA9IChib2R5KSA9
PiB7IHRoaXMuc2VuZChgPGNoYXJtZW51bmV4dGVycm9yPiR7Ym9keX08L2NoYXJtZW51bmV4dGVy
cm9yPmApOyByZXR1cm4gZmFsc2U7IH07CiAgICBpZiAobWVuID09PSAwKSByZXR1cm4gcmVmdXNl
KCc8bT5Ob1BsYXllcjwvbT4nKTsKICAgIGlmIChodW1hbnMgPT09IDApIHJldHVybiByZWZ1c2Uo
JzxtPk5vSHVtYW5QbGF5ZXI8L20+Jyk7CiAgICBpZiAobWVuID09PSAxICYmIHJvb20ubW9kZSA9
PT0gJ1ZTTU9ERScpIHJldHVybiByZWZ1c2UoJzxtPk9uZVBsYXllck9ubHk8L20+Jyk7CiAgICBp
ZiAodGVhbXMgPD0gMSAmJiByb29tLm1vZGUgPT09ICdWU01PREUnKSByZXR1cm4gcmVmdXNlKCc8
bT5PbmVUZWFtT25seTwvbT4nKTsKICAgIGlmIChyb29tLm1vZGUgPT09ICdCQVRUTEVNT0RFJykg
ewogICAgICBpZiAodGVhbXMgPCByb29tLnRlYW1zKSByZXR1cm4gcmVmdXNlKGA8bT5iYXR0bGVO
b0Vub3VnaFRlYW08L20+PGE+JHtyb29tLmJhdHRsZVR5cGV9PC9hPjxiPiR7cm9vbS50ZWFtc308
L2I+PGM+JHt0ZWFtc308L2M+YCk7CiAgICAgIGlmIChjcm93ZGVkKSByZXR1cm4gcmVmdXNlKCc8
bT5iYXR0bGVOb3RBbGxvd01vcmVUaGFuNTwvbT4nKTsKICAgIH0KICAgIHJldHVybiB0cnVlOwog
IH0KCiAgY2xpY2tCYWNrKGRvYykgewogICAgY29uc3Qgcm9vbSA9IHRoaXMucm9vbTsKICAgIGlm
IChyb29tLmNvdW50ZG93bi5vbiB8fCByb29tLnBhZ2UgIT09IHRhZ1ZhbHVlKGRvYywgJ3BhZ2Un
KSkgcmV0dXJuOwogICAgY29uc3QgYmFjayA9IChtb2RlLCBwYWdlKSA9PiB7CiAgICAgIHJvb20u
cHJldmlvdXNQYWdlID0gcm9vbS5wYWdlOwogICAgICBpZiAobW9kZSkgcm9vbS5tb2RlID0gbW9k
ZTsKICAgICAgcm9vbS5wYWdlID0gcGFnZTsKICAgICAgcm9vbS5icm9hZGNhc3RTdGF0dXMoKTsK
ICAgICAgcm9vbS5icm9hZGNhc3RDbGljayh0aGlzLmluZGV4LCAnY2xpY2tiYWNrJyk7CiAgICB9
OwogICAgaWYgKHJvb20ucGFnZSA9PT0gJ0NIQVJNRU5VJyAmJiByb29tLm1vZGUgPT09ICdWU01P
REUnKSBiYWNrKCdXQUlUUk9PTScsICdXQUlUUk9PTScpOwogICAgZWxzZSBpZiAocm9vbS5wYWdl
ID09PSAnQ0hBUk1FTlUnICYmIHJvb20ubW9kZSA9PT0gJ1NUT1JZTU9ERScpIGJhY2soJ1NUT1JZ
TU9ERScsICdTVE9SWU1FTlUnKTsKICAgIGVsc2UgaWYgKHJvb20ucGFnZSA9PT0gJ0NIQVJNRU5V
JyAmJiByb29tLm1vZGUgPT09ICdCQVRUTEVNT0RFJykgYmFjaygnQkFUVExFTU9ERScsICdCQVRU
TEVTRVRUSU5HTUVOVScpOwogICAgZWxzZSBpZiAocm9vbS5wYWdlID09PSAnU1RPUllNRU5VJyB8
fCByb29tLnBhZ2UgPT09ICdCQVRUTEVTRVRUSU5HTUVOVScpIGJhY2soJ1dBSVRST09NJywgJ1dB
SVRST09NJyk7CiAgICBlbHNlIGlmIChyb29tLnBhZ2UgPT09ICdHQU1FU0VUVElOR01FTlUnKSBi
YWNrKG51bGwsICdDSEFSTUVOVScpOwogIH0KCiAgZ2FtZVNldHRpbmcoZG9jKSB7CiAgICBjb25z
dCByb29tID0gdGhpcy5yb29tOwogICAgaWYgKCFbJ0dBTUVTRVRUSU5HTUVOVScsICdDSEFSTUVO
VScsICdTVE9SWU1FTlUnLCAnQkFUVExFU0VUVElOR01FTlUnXS5pbmNsdWRlcyhyb29tLnBhZ2Up
KSByZXR1cm47CiAgICBjb25zdCB2YWx1ZSA9IChuYW1lKSA9PiB7IGNvbnN0IGZvdW5kID0gYnlU
YWcoZG9jLCBuYW1lKTsgcmV0dXJuIGZvdW5kLmxlbmd0aCA/IHZhbHVlT2YoZm91bmRbMF0pIDog
dW5kZWZpbmVkOyB9OwogICAgY29uc3QgYmFja2dyb3VuZCA9IHZhbHVlKCdiZ2lkJyk7CiAgICBp
ZiAoYmFja2dyb3VuZCAhPT0gdW5kZWZpbmVkICYmIChyb29tLmJhY2tncm91bmRSYW5kb20gfHwg
cm9vbS5iYWNrZ3JvdW5kICE9PSBiYWNrZ3JvdW5kKSkgewogICAgICByb29tLmJhY2tncm91bmQg
PSByb29tLmJhY2tncm91bmRDaG9zZW4gPSBiYWNrZ3JvdW5kOwogICAgICBpZiAoYmFja2dyb3Vu
ZCA9PT0gJ3JhbmRvbScpIHsKICAgICAgICByb29tLmJhY2tncm91bmRSYW5kb20gPSB0cnVlOwog
ICAgICAgIHJvb20ucGlja0JhY2tncm91bmQoKTsKICAgICAgfSBlbHNlIHsKICAgICAgICByb29t
LmJhY2tncm91bmRSYW5kb20gPSBmYWxzZTsKICAgICAgfQogICAgfQogICAgY29uc3QgbXVzaWMg
PSB2YWx1ZSgnbXVzaWNpZCcpOwogICAgaWYgKG11c2ljICE9PSB1bmRlZmluZWQgJiYgKHJvb20u
bXVzaWNSYW5kb20gfHwgcm9vbS5tdXNpYyAhPT0gbXVzaWMpKSB7CiAgICAgIHJvb20ubXVzaWMg
PSBtdXNpYzsKICAgICAgaWYgKG11c2ljID09PSAncmFuZG9tJykgewogICAgICAgIHJvb20ubXVz
aWNSYW5kb20gPSB0cnVlOwogICAgICAgIHJvb20ucGlja011c2ljKCk7CiAgICAgIH0gZWxzZSB7
CiAgICAgICAgcm9vbS5tdXNpY1JhbmRvbSA9IGZhbHNlOwogICAgICB9CiAgICB9CiAgICBjb25z
dCBtdWx0aXBsYW5lID0gdmFsdWUoJ21wJyk7CiAgICBpZiAobXVsdGlwbGFuZSAhPT0gdW5kZWZp
bmVkKSByb29tLm11bHRpcGxhbmUgPSBtdWx0aXBsYW5lID09PSAnMSc7CiAgICBjb25zdCBudW1i
ZXJzID0gW1snaG9yc2UnLCAnaG9yc2VzJ10sIFsnZ2lhbnRvYmonLCAnZ2lhbnRPYmplY3RzJ10s
IFsnZGlmZicsICdkaWZmaWN1bHR5J10sIFsnbm9ybGV2JywgJ25vcm1hbGl6ZUxldmVsJ10sCiAg
ICAgIFsnZGlubycsICdkaW5vc2F1cnMnXSwgWyd0ZXN0dHJvb3AnLCAndGVzdFRyb29wcyddLCBb
J3NvbGRpZXJudW1iZXInLCAnc29sZGllck51bWJlciddLAogICAgICBbJ3NvbGRpZXJyZXNlcnZl
ZCcsICdzb2xkaWVyUmVzZXJ2ZWQnXSwgWydzdG9yeWknLCAnc3RvcnknXV07CiAgICBmb3IgKGNv
bnN0IFt0YWcsIGZpZWxkXSBvZiBudW1iZXJzKSB7CiAgICAgIGNvbnN0IHJhdyA9IHZhbHVlKHRh
Zyk7CiAgICAgIGlmIChyYXcgIT09IHVuZGVmaW5lZCkgcm9vbVtmaWVsZF0gPSBpbnQocmF3KTsK
ICAgIH0KICAgIGNvbnN0IHJhdyA9IHZhbHVlKCdidCcpOwogICAgaWYgKHJhdyAhPT0gdW5kZWZp
bmVkICYmIHJvb20ucHJlc2V0ICE9PSAtaW50KHJhdykgLSAxICYmIChyb29tLnByZXNldCAhPT0g
LTEgfHwgcm9vbS5iYXR0bGVUeXBlICE9PSBpbnQocmF3KSkpIHsKICAgICAgbGV0IHR5cGUgPSBp
bnQocmF3KTsKICAgICAgaWYgKHR5cGUgPCAwKSB7CiAgICAgICAgZm9yIChsZXQgaW5kZXggPSAw
OyBpbmRleCA8IE1FTjsgaW5kZXggKz0gMSkgewogICAgICAgICAgcm9vbS5tZW5baW5kZXhdLmV4
aXN0cyA9IGZhbHNlOwogICAgICAgICAgaWYgKGluZGV4ID49IDEyKSByb29tLm1lbltpbmRleF0u
cmFuZG9tID0gZmFsc2U7CiAgICAgICAgICByb29tLm1lbltpbmRleF0uY29tbWFuZGVyID0gLTE7
CiAgICAgICAgfQogICAgICAgIHJvb20ucHJlc2V0ID0gLXR5cGUgLSAxOwogICAgICAgIGNvbnN0
IHByZXNldCA9IChsZXZlbCwgbGlzdCkgPT4gbGlzdC5mb3JFYWNoKChbaW5kZXgsIGNoYXIsIHRl
YW1dKSA9PiBPYmplY3QuYXNzaWduKHJvb20ubWVuW2luZGV4XSwgeyBsZXZlbCwgY2hhciwgZXhp
c3RzOiB0cnVlLCB0ZWFtIH0pKTsKICAgICAgICBpZiAodHlwZSA9PT0gLTEpIHsKICAgICAgICAg
IHR5cGUgPSAxMTsKICAgICAgICAgIHByZXNldCgxMCwgW1sxOSwgJ2xlbycsIDFdLCBbMjAsICdp
Y3p6eScsIDFdLCBbMjEsICdoZWF0ZXInLCAxXSwgWzIyLCAncmF5ZScsIDFdLCBbMjMsICdzaW5h
bicsIDFdXSk7CiAgICAgICAgfSBlbHNlIGlmICh0eXBlID09PSAtMikgewogICAgICAgICAgdHlw
ZSA9IDExMTE7CiAgICAgICAgICBwcmVzZXQoMTEsIFtbMTUsICd0YXlsb3InLCAxXSwgWzE2LCAn
bGVvJywgMV0sIFsxNywgJ2plbm55JywgMV0sIFsxOCwgJ3JheWUnLCAyXSwgWzE5LCAnaWN6enkn
LCAyXSwgWzIwLCAnaGVhdGVyJywgMl0sCiAgICAgICAgICAgIFsyMSwgJ2dvcmRvbicsIDNdLCBb
MjIsICdqYXNvbicsIDNdLCBbMjMsICd0aXR0bycsIDNdXSk7CiAgICAgICAgfSBlbHNlIGlmICh0
eXBlID09PSAtMykgewogICAgICAgICAgdHlwZSA9IDExMTsKICAgICAgICAgIHByZXNldCgxMiwg
W1sxNSwgJ2hlYXRlcicsIDFdLCBbMTYsICdpY3p6eScsIDFdLCBbMTcsICdyYXllJywgMV0sIFsx
OCwgJ3NpbmFuJywgMV0sIFsxOSwgJ3RpdHRvJywgMV0sIFsyMCwgJ2xlbycsIDJdLAogICAgICAg
ICAgICBbMjEsICdnb3Jkb24nLCAyXSwgWzIyLCAnamVubnknLCAyXSwgWzIzLCAnamFzb24nLCAy
XV0pOwogICAgICAgIH0gZWxzZSBpZiAodHlwZSA9PT0gLTQpIHsKICAgICAgICAgIHR5cGUgPSAx
MTI7CiAgICAgICAgICBwcmVzZXQoMTQsIFtbMTUsICdsZW8nLCAwXSwgWzE2LCAnc2luYW4nLCAw
XSwgWzE3LCAnZ29yZG9uJywgMF0sIFsxOCwgJ2ljenp5JywgMV0sIFsxOSwgJ2hlYXRlcicsIDFd
LCBbMjAsICdyYXllJywgMV0sCiAgICAgICAgICAgIFsyMSwgJ2phc29uJywgM10sIFsyMiwgJ3Rp
dHRvJywgM10sIFsyMywgJ2dpZ2dzJywgM11dKTsKICAgICAgICB9CiAgICAgIH0gZWxzZSB7CiAg
ICAgICAgcm9vbS5wcmVzZXQgPSAtMTsKICAgICAgfQogICAgICByb29tLmJhdHRsZVR5cGUgPSB0
eXBlOwogICAgICBpZiAodHlwZSA9PT0gMTEpIHJvb20udGVhbXMgPSAyOwogICAgICBlbHNlIGlm
ICh0eXBlID09PSAxMiB8fCB0eXBlID09PSAxMTEpIHJvb20udGVhbXMgPSAzOwogICAgICBlbHNl
IGlmICh0eXBlID09PSAyMiB8fCB0eXBlID09PSAxMyB8fCB0eXBlID09PSAxMTExIHx8IHR5cGUg
PT09IDExMikgcm9vbS50ZWFtcyA9IDQ7CiAgICAgIGlmIChyb29tLnRlYW1zID09PSAyKSByb29t
LmJhY2tncm91bmQgPSAnYmF0dGxlMic7CiAgICAgIGVsc2UgaWYgKHJvb20udGVhbXMgPT09IDMp
IHJvb20uYmFja2dyb3VuZCA9ICdiYXR0bGUzJzsKICAgICAgZWxzZSBpZiAocm9vbS50ZWFtcyA9
PT0gNCkgcm9vbS5iYWNrZ3JvdW5kID0gJ2JhdHRsZTQnOwogICAgICBjb25zdCBtYXBzID0geyAx
MTogWzAsIDEsIC0xLCAtMV0sIDIyOiBbMCwgMSwgMCwgMV0sIDExMTogWzAsIDEsIDIsIC0xXSwg
MTExMTogWzAsIDEsIDIsIDNdLCAxMjogWzEsIDAsIDEsIC0xXSwKICAgICAgICAxMzogWzAsIDEs
IDEsIDFdLCAxMTI6IFsxLCAxLCAwLCAyXSB9OwogICAgICBpZiAobWFwc1t0eXBlXSkgcm9vbS50
ZWFtTWFwID0gbWFwc1t0eXBlXTsKICAgIH0KICAgIHJvb20uYnJvYWRjYXN0R2FtZVNldHRpbmco
dGhpcy5pbmRleCk7CiAgfQoKICB1cGRhdGVJbmZvKGRvYykgewogICAgY29uc3Qgcm9vbSA9IHRo
aXMucm9vbTsKICAgIGNvbnN0IHNsb3QgPSB0aGlzLnNsb3Q7CiAgICBzbG90Lm5hbWUgPSB0YWdW
YWx1ZShkb2MsICduYW1lJyk7IC8vICh0aGUgb3JpZ2luYWwga2VlcHMgdGhlIG5hbWUgaXQgam9p
bmVkIHdpdGggZm9yIGl0cyBsb2cgYW5kIC9tZSkKICAgIGZvciAobGV0IGsgPSAwOyBrIDwgMzsg
ayArPSAxKSBzbG90LnBsYXllcnNba10gPSB0aGlzLnBsYXllcnNba10gPSB0YWdWYWx1ZShkb2Ms
ICdwJywgayk7CiAgICBmb3IgKGxldCBrID0gMDsgayA8IDMwOyBrICs9IDEpIHsKICAgICAgc2xv
dC5sZXZlbHNba10gPSBpbnQodGFnVmFsdWUoZG9jLCAnbCcsIGspKTsKICAgICAgaWYgKHNsb3Qu
bGV2ZWxzW2tdID4gTUFYX0xFVkVMKSB0aGlzLmNoZWF0ID0gMTsKICAgIH0KICAgIGZvciAobGV0
IGsgPSAwOyBrIDwgMzsgayArPSAxKSB7CiAgICAgIGNvbnN0IG1hbiA9IHJvb20ubWVuW3RoaXMu
aW5kZXggKiAzICsga107CiAgICAgIGlmICghbWFuLmV4aXN0cykgY29udGludWU7CiAgICAgIGNv
bnN0IGNoYXJhY3RlciA9IENIQVJBQ1RFUlMuaW5kZXhPZihtYW4uY2hhcik7CiAgICAgIGlmIChj
aGFyYWN0ZXIgPj0gMCAmJiBzbG90LmxldmVsc1tjaGFyYWN0ZXJdID4gMCkgewogICAgICAgIG1h
bi5sZXZlbCA9IHNsb3QubGV2ZWxzW2NoYXJhY3Rlcl07CiAgICAgICAgZm9yIChjb25zdCBvdGhl
ciBvZiByb29tLm1lbikgaWYgKG90aGVyLmV4aXN0cyAmJiBvdGhlci5jb21tYW5kZXIgPT09IHRo
aXMuaW5kZXggKiAzICsgaykgb3RoZXIubGV2ZWwgPSBtYW4ubGV2ZWw7CiAgICAgIH0KICAgIH0K
ICAgIGlmICghcm9vbS5maWdodGluZ05vdykgewogICAgICByb29tLmJyb2FkY2FzdExpc3QoLTEs
IC0xKTsKICAgICAgcm9vbS5icm9hZGNhc3RNZW4oMSk7CiAgICB9CiAgfQoKICBhZGRQbGF5ZXIo
ZG9jKSB7CiAgICBjb25zdCByb29tID0gdGhpcy5yb29tOwogICAgaWYgKHJvb20ucGFnZSAhPT0g
J0NIQVJNRU5VJykgcmV0dXJuOwogICAgY29uc3QgY29udHJvbGxlciA9IGludCh2YWx1ZU9mKGRv
YykpOwogICAgY29uc3QgaW5kZXggPSB0aGlzLmluZGV4ICogMyArIGNvbnRyb2xsZXI7CiAgICBj
b25zdCBtYW4gPSByb29tLm1lbltpbmRleF07CiAgICBpZiAoIW1hbiB8fCBjb250cm9sbGVyIDwg
MCB8fCBjb250cm9sbGVyID4gMikgdGhyb3cgbmV3IFhtbEVycm9yKCdubyBzdWNoIHBsYXllcicp
OwogICAgaWYgKG1hbi5leGlzdHMpIHJldHVybjsKICAgIG1hbi5leGlzdHMgPSB0cnVlOwogICAg
bWFuLmNsaWVudCA9IHRoaXMuaW5kZXg7CiAgICBtYW4uY29udHJvbGxlciA9IGNvbnRyb2xsZXI7
CiAgICBtYW4udGVhbSA9IC0xOwogICAgcm9vbS5tZW4uZm9yRWFjaCgob3RoZXIsIGspID0+IHsg
aWYgKGsgIT09IGluZGV4ICYmIG90aGVyLmV4aXN0cyAmJiBvdGhlci5jbGllbnQgPT09IHRoaXMu
aW5kZXgpIG1hbi50ZWFtID0gb3RoZXIudGVhbTsgfSk7CiAgICBpZiAobWFuLnRlYW0gPT09IC0x
KSBtYW4udGVhbSA9IHRoaXMubGVhc3RUZWFtKGluZGV4KTsKICAgIGlmIChtYW4ucmFuZG9tIHx8
ICFtYW4uY2hhcikgewogICAgICBtYW4ucmFuZG9tID0gdHJ1ZTsKICAgICAgdGhpcy5waWNrQ2hh
cmFjdGVyKGluZGV4KTsKICAgIH0gZWxzZSB7CiAgICAgIGNvbnN0IGNoYXJhY3RlciA9IENIQVJB
Q1RFUlMuaW5kZXhPZihtYW4uY2hhcik7CiAgICAgIGlmIChjaGFyYWN0ZXIgPj0gMCAmJiAodGhp
cy5zbG90LmxldmVsc1tjaGFyYWN0ZXJdIDw9IDAgfHwgdGhpcy5zbG90LmxldmVsc1tjaGFyYWN0
ZXJdICE9PSBtYW4ubGV2ZWwpKSB7CiAgICAgICAgbWFuLnJhbmRvbSA9IHRydWU7CiAgICAgICAg
dGhpcy5waWNrQ2hhcmFjdGVyKGluZGV4KTsKICAgICAgfQogICAgfQogICAgdGhpcy5saW1pdE1l
bigpOwogICAgcm9vbS5icm9hZGNhc3RNZW4oMSk7CiAgfQoKICAvLyBUaGUgdGVhbSB3aXRoIHRo
ZSBmZXdlc3QgbWVuIChub3QgY291bnRpbmcgc29sZGllcnMpLCBmb3IgYSBuZXcgbWFuLgogIGxl
YXN0VGVhbShleGNlcHQpIHsKICAgIGNvbnN0IHJvb20gPSB0aGlzLnJvb207CiAgICBjb25zdCBj
b3VudHMgPSBbMCwgMCwgMCwgMF07CiAgICByb29tLm1lbi5mb3JFYWNoKChvdGhlciwgaykgPT4g
eyBpZiAoayAhPT0gZXhjZXB0ICYmIG90aGVyLmV4aXN0cyAmJiBvdGhlci5jb21tYW5kZXIgPT09
IC0xKSBjb3VudHNbb3RoZXIudGVhbV0gKz0gMTsgfSk7CiAgICBpZiAocm9vbS5tb2RlICE9PSAn
QkFUVExFTU9ERScpIHJvb20udGVhbXMgPSA0OwogICAgbGV0IGZld2VzdCA9IDk5OTsKICAgIGxl
dCB0ZWFtID0gMDsKICAgIGZvciAobGV0IGsgPSAwOyBrIDwgcm9vbS50ZWFtczsgayArPSAxKSB7
CiAgICAgIGlmIChjb3VudHNba10gPCBmZXdlc3QpIHsKICAgICAgICBmZXdlc3QgPSBjb3VudHNb
a107CiAgICAgICAgdGVhbSA9IGs7CiAgICAgIH0KICAgIH0KICAgIHJldHVybiB0ZWFtOwogIH0K
CiAgLy8gaS5lKCk6IGEgY29tcHV0ZXIgcGxheWVyLCBpbiB0aGUgZmlyc3QgZnJlZSBwbGFjZSBh
ZnRlciB0aGUgMTIgaHVtYW4gb25lcy4KICBhZGRDb21wdXRlcigpIHsKICAgIGNvbnN0IHJvb20g
PSB0aGlzLnJvb207CiAgICBpZiAocm9vbS5tZW4uZmlsdGVyKChtYW4pID0+IG1hbi5leGlzdHMp
Lmxlbmd0aCA+PSAxMikgcmV0dXJuIGZhbHNlOwogICAgZm9yIChsZXQgaW5kZXggPSBNRU4gLSAx
OyBpbmRleCA+PSAxMjsgaW5kZXggLT0gMSkgewogICAgICBpZiAocm9vbS5tZW5baW5kZXhdLmV4
aXN0cyB8fCAoaW5kZXggIT09IDEyICYmICFyb29tLm1lbltpbmRleCAtIDFdLmV4aXN0cykpIGNv
bnRpbnVlOwogICAgICBjb25zdCBtYW4gPSByb29tLm1lbltpbmRleF07CiAgICAgIG1hbi5leGlz
dHMgPSB0cnVlOwogICAgICBtYW4udGVhbSA9IHJvb20ubW9kZSA9PT0gJ0JBVFRMRU1PREUnIHx8
IHJvb20ubW9kZSA9PT0gJ1ZTTU9ERScgPyB0aGlzLmxlYXN0VGVhbShpbmRleCkgOiAzOwogICAg
ICBtYW4uY2xpZW50ID0gLTE7CiAgICAgIG1hbi5jb250cm9sbGVyID0gLTE7CiAgICAgIG1hbi5y
YW5kb20gPSB0cnVlOwogICAgICBtYW4uY29tbWFuZGVyID0gLTE7CiAgICAgIHRoaXMucGlja0No
YXJhY3RlcihpbmRleCk7CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgcmV0dXJuIGZhbHNl
OwogIH0KCiAgYWRkU29sZGllcihkb2MpIHsKICAgIGNvbnN0IHJvb20gPSB0aGlzLnJvb207CiAg
ICBpZiAocm9vbS5wYWdlICE9PSAnQ0hBUk1FTlUnIHx8IHJvb20uY291bnRkb3duLm9uKSByZXR1
cm47CiAgICBjb25zdCBpbmRleCA9IGludCh0YWdWYWx1ZShkb2MsICdpJykpOwogICAgbGV0IHNv
bGRpZXIgPSB0YWdWYWx1ZShkb2MsICdjaGFyJyk7CiAgICBjb25zdCBjb21tYW5kZXIgPSByb29t
Lm1lbltpbmRleF07CiAgICBpZiAoIWNvbW1hbmRlcikgdGhyb3cgbmV3IFhtbEVycm9yKCdubyBz
dWNoIG1hbicpOwogICAgY29uc3Qgcm9sbCA9IHRoaXMucm9vbS5yYW5kb20oKTsKICAgIHN3aXRj
aCAoY29tbWFuZGVyLmNoYXIpIHsKICAgICAgY2FzZSAnbHVjYXMnOiBjYXNlICdkcmV3JzogY2Fz
ZSAnc2hhd24nOgogICAgICAgIGlmIChzb2xkaWVyID09PSAnel9pbmZhbnRyeTAxJyAmJiByb2xs
IDwgMC4zKSBzb2xkaWVyID0gJ3pfdmlsbGFnZXIwMSc7CiAgICAgICAgZWxzZSBpZiAoc29sZGll
ciA9PT0gJ3pfYXJjaGVyMDEnICYmIHJvbGwgPCAwLjMpIHNvbGRpZXIgPSAnel93b21hbjAxJzsK
ICAgICAgICBicmVhazsKICAgICAgY2FzZSAndml2aWFuJzoKICAgICAgICBpZiAoc29sZGllciA9
PT0gJ3pfaW5mYW50cnkwMScpIHNvbGRpZXIgPSAnel92aWxsYWdlcjAxJzsKICAgICAgICBlbHNl
IGlmIChzb2xkaWVyID09PSAnel9hcmNoZXIwMScpIHNvbGRpZXIgPSAnel93b21hbjAxJzsKICAg
ICAgICBicmVhazsKICAgICAgY2FzZSAnamVubnknOiBjYXNlICdzaW5hbic6CiAgICAgICAgaWYg
KHNvbGRpZXIgPT09ICd6X2FyY2hlcjAxJykgc29sZGllciA9ICd6X3dvbWFuMDEnOwogICAgICAg
IGJyZWFrOwogICAgICBjYXNlICdqYXNvbic6CiAgICAgICAgaWYgKHNvbGRpZXIgPT09ICd6X2lu
ZmFudHJ5MDEnKSBzb2xkaWVyID0gJ3pfYmFuZGl0MDEnOwogICAgICAgIGVsc2UgaWYgKHNvbGRp
ZXIgPT09ICd6X2FyY2hlcjAxJykgc29sZGllciA9ICd6X2RhZ2dlcjAxJzsKICAgICAgICBlbHNl
IHNvbGRpZXIgPSAnel9zaWNrbGUwMSc7CiAgICAgICAgYnJlYWs7CiAgICAgIGNhc2UgJ2dpZ2dz
JzogY2FzZSAndGl0dG8nOgogICAgICAgIGlmIChzb2xkaWVyID09PSAnel9pbmZhbnRyeTAxJykg
c29sZGllciA9ICd6X2JhbmRpdDAxJzsKICAgICAgICBlbHNlIGlmIChzb2xkaWVyID09PSAnel9h
cmNoZXIwMScpIHNvbGRpZXIgPSAnel9kYWdnZXIwMSc7CiAgICAgICAgYnJlYWs7CiAgICAgIGNh
c2UgJ2ljenp5JzoKICAgICAgICBpZiAoc29sZGllciA9PT0gJ3pfY2F2YWxyeTAxJykgc29sZGll
ciA9ICd6X2ljZW1hbic7CiAgICAgICAgYnJlYWs7CiAgICAgIGNhc2UgJ2hlYXRlcic6CiAgICAg
ICAgaWYgKHNvbGRpZXIgPT09ICd6X2NhdmFscnkwMScpIHNvbGRpZXIgPSAnel9za3VsbCc7CiAg
ICAgICAgYnJlYWs7CiAgICAgIGRlZmF1bHQ6CiAgICAgICAgYnJlYWs7CiAgICB9CiAgICBpZiAo
Y29tbWFuZGVyLmV4aXN0cyAmJiBjb21tYW5kZXIuY29tbWFuZGVyID09PSAtMSAmJiB0aGlzLnBs
YWNlU29sZGllcihpbmRleCwgc29sZGllcikpIHsKICAgICAgdGhpcy5saW1pdE1lbigpOwogICAg
ICByb29tLmJyb2FkY2FzdE1lbigxKTsKICAgIH0KICB9CgogIC8vIGkuYShpbnQsIFN0cmluZykK
ICBwbGFjZVNvbGRpZXIoY29tbWFuZGVySW5kZXgsIHNvbGRpZXIpIHsKICAgIGNvbnN0IHJvb20g
PSB0aGlzLnJvb207CiAgICBpZiAocm9vbS5tZW4uZmlsdGVyKChtYW4pID0+IG1hbi5leGlzdHMp
Lmxlbmd0aCA+PSAxMikgcmV0dXJuIGZhbHNlOwogICAgZm9yIChsZXQgaW5kZXggPSAxMjsgaW5k
ZXggPCBNRU47IGluZGV4ICs9IDEpIHsKICAgICAgY29uc3QgbWFuID0gcm9vbS5tZW5baW5kZXhd
OwogICAgICBpZiAobWFuLmV4aXN0cykgY29udGludWU7CiAgICAgIGNvbnN0IGNvbW1hbmRlciA9
IHJvb20ubWVuW2NvbW1hbmRlckluZGV4XTsKICAgICAgT2JqZWN0LmFzc2lnbihtYW4sIHsgZXhp
c3RzOiB0cnVlLCBjbGllbnQ6IC0xLCBjb250cm9sbGVyOiAtMSwgdGVhbTogY29tbWFuZGVyLnRl
YW0sIHJhbmRvbTogZmFsc2UsCiAgICAgICAgY29tbWFuZGVyOiBjb21tYW5kZXJJbmRleCwgY2hh
cjogc29sZGllciwgbGV2ZWw6IGNvbW1hbmRlci5sZXZlbCB9KTsKICAgICAgcmV0dXJuIHRydWU7
CiAgICB9CiAgICByZXR1cm4gZmFsc2U7CiAgfQoKICAvLyBpLmYoKTogYXQgbW9zdCAxMiBtZW47
IHRoZSBsYXRlciBvbmVzIGdvLgogIGxpbWl0TWVuKCkgewogICAgbGV0IGNvdW50ID0gMDsKICAg
IGZvciAoY29uc3QgbWFuIG9mIHRoaXMucm9vbS5tZW4pIHsKICAgICAgaWYgKCFtYW4uZXhpc3Rz
KSBjb250aW51ZTsKICAgICAgaWYgKGNvdW50IDwgMTIpIGNvdW50ICs9IDE7CiAgICAgIGVsc2Ug
bWFuLmV4aXN0cyA9IGZhbHNlOwogICAgfQogIH0KCiAgY2hvb3NlQ2hhcmFjdGVyKGRvYykgewog
ICAgY29uc3Qgcm9vbSA9IHRoaXMucm9vbTsKICAgIGlmIChyb29tLnBhZ2UgIT09ICdDSEFSTUVO
VScpIHJldHVybjsKICAgIGNvbnN0IGluZGV4ID0gaW50KHRhZ1ZhbHVlKGRvYywgJ2knKSk7CiAg
ICBjb25zdCBtYW4gPSByb29tLm1lbltpbmRleF07CiAgICBpZiAoIW1hbikgdGhyb3cgbmV3IFht
bEVycm9yKCdubyBzdWNoIG1hbicpOwogICAgaWYgKCFtYW4uZXhpc3RzIHx8IChtYW4uY29udHJv
bGxlciAhPT0gLTEgJiYgbWFuLmNsaWVudCAhPT0gdGhpcy5pbmRleCkpIHJldHVybjsKICAgIG1h
bi5jaGFyID0gdGFnVmFsdWUoZG9jLCAnY2hhcicpOwogICAgaWYgKG1hbi5jaGFyID09PSBudWxs
KSB0aHJvdyBuZXcgWG1sRXJyb3IoJ25vIGNoYXJhY3RlcicpOwogICAgaWYgKG1hbi5jaGFyID09
PSAncmFuZG9tJykgewogICAgICBtYW4ucmFuZG9tID0gdHJ1ZTsKICAgICAgdGhpcy5waWNrQ2hh
cmFjdGVyKGluZGV4KTsKICAgIH0gZWxzZSB7CiAgICAgIG1hbi5yYW5kb20gPSBmYWxzZTsKICAg
IH0KICAgIG1hbi5sZXZlbCA9IDE7CiAgICBjb25zdCBjaGFyYWN0ZXIgPSBDSEFSQUNURVJTLmlu
ZGV4T2YobWFuLmNoYXIpOwogICAgaWYgKGNoYXJhY3RlciA+PSAwKSB7CiAgICAgIGNvbnN0IGxl
dmVsID0gbWFuLmNvbnRyb2xsZXIgPT09IC0xID8gcm9vbS5jb21wdXRlckxldmVsKGNoYXJhY3Rl
cikgOiB0aGlzLnNsb3QubGV2ZWxzW2NoYXJhY3Rlcl07CiAgICAgIGlmIChsZXZlbCA+IDApIHsK
ICAgICAgICBtYW4ubGV2ZWwgPSBsZXZlbDsKICAgICAgICBmb3IgKGNvbnN0IG90aGVyIG9mIHJv
b20ubWVuKSBpZiAob3RoZXIuZXhpc3RzICYmIG90aGVyLmNvbW1hbmRlciA9PT0gaW5kZXgpIG90
aGVyLmxldmVsID0gbGV2ZWw7CiAgICAgIH0KICAgICAgaWYgKGxldmVsIDw9IDAgJiYgbWFuLmNv
bnRyb2xsZXIgPj0gMCAmJiBtYW4uY2xpZW50ID09PSB0aGlzLmluZGV4KSB7CiAgICAgICAgLy8g
QSBjaGFyYWN0ZXIgdGhpcyBhY2NvdW50IGhhcyBub3QgdW5sb2NrZWQ6IHRoZSBvcmlnaW5hbCBz
aHV0cyB0aGUgZ2FtZSBvdXQuCiAgICAgICAgdGhpcy5raWNrZWQgPSB0cnVlOwogICAgICAgIHRo
aXMubGVhdmUoKTsKICAgICAgICByZXR1cm47CiAgICAgIH0KICAgIH0KICAgIHJvb20uYnJvYWRj
YXN0TWVuKDApOwogIH0KCiAgLy8gaS5kKGludCk6IGEgcmFuZG9tIGNoYXJhY3RlciBmb3IgYSBt
YW46IG9uZSB0aGUgY29tcHV0ZXIgaGFzLCBub3QgdGFrZW4gYnkgYW5vdGhlciBtYW4gYmVmb3Jl
IGl0CiAgLy8gb3Igbm90IHJhbmRvbTsgdGhlIGxldmVsIHRvIG1hdGNoLiAoVGhlIG9yaWdpbmFs
IGdhdmUgYSBjb21wdXRlciBwbGF5ZXIgb25lIG9mIHRoZSBjaGFyYWN0ZXJzIHNvbWUKICAvLyBj
b21wdXRlciBpbiB0aGUgcm9vbSBoYXM7IGhlcmUgaXQgbWF5IGJlIGFueSwgdGhlIHByZW1pdW0g
b25lcyB0b28sIHdoaWNoIHBsYXllcnMnIGFjY291bnRzIGRvIG5vdAogIC8vIGhhdmU6IHNlZSBo
Zi5qcy4gTm90IFlhZ2EsIHdob20gdGhlIGdhbWUgZG9lcyBub3QgbGV0IGFueW9uZSBwbGF5LikK
ICBwaWNrQ2hhcmFjdGVyKGluZGV4KSB7CiAgICBjb25zdCByb29tID0gdGhpcy5yb29tOwogICAg
Y29uc3QgbWFuID0gcm9vbS5tZW5baW5kZXhdOwogICAgY29uc3QgaHVtYW4gPSBtYW4uY2xpZW50
ICE9PSAtMTsKICAgIGxldCBvd25lciA9IG1hbi5jbGllbnQ7CiAgICBpZiAob3duZXIgPT09IC0x
IHx8ICFyb29tLnNsb3RzW293bmVyXS5vbmxpbmUpIG93bmVyID0gdGhpcy5pbmRleDsKICAgIGNv
bnN0IHNsb3QgPSByb29tLnNsb3RzW293bmVyXTsKICAgIGNvbnN0IGF2YWlsYWJsZSA9ICgpID0+
IHsKICAgICAgY29uc3QgbGlzdCA9IFtdOwogICAgICBmb3IgKGNvbnN0IG5hbWUgb2YgQ0hBUkFD
VEVSUykgewogICAgICAgIGNvbnN0IGNoYXJhY3RlciA9IENIQVJBQ1RFUlMuaW5kZXhPZihuYW1l
KTsKICAgICAgICBpZiAoaHVtYW4gPyBzbG90LmxldmVsc1tjaGFyYWN0ZXJdID4gMCA6IG5hbWUg
IT09ICd5YWdhJykgbGlzdC5wdXNoKG5hbWUpOwogICAgICB9CiAgICAgIHJldHVybiBsaXN0Owog
ICAgfTsKICAgIGxldCBsaXN0ID0gYXZhaWxhYmxlKCk7CiAgICByb29tLm1lbi5mb3JFYWNoKChv
dGhlciwgaykgPT4gewogICAgICBpZiAoIW90aGVyLmV4aXN0cyB8fCAob3RoZXIucmFuZG9tICYm
IGsgPj0gaW5kZXgpKSByZXR1cm47CiAgICAgIGZvciAobGV0IG4gPSAwOyBuIDwgbGlzdC5sZW5n
dGg7IG4gKz0gMSkgaWYgKGxpc3Rbbl0gPT09IG90aGVyLmNoYXIpIGxpc3Quc3BsaWNlKG4sIDEp
OwogICAgfSk7CiAgICBpZiAoIWxpc3QubGVuZ3RoKSBsaXN0ID0gYXZhaWxhYmxlKCk7CiAgICBp
ZiAoIWxpc3QubGVuZ3RoKSB0aHJvdyBuZXcgWG1sRXJyb3IoJ25vIGNoYXJhY3RlcnMnKTsKICAg
IG1hbi5jaGFyID0gbGlzdFt0aGlzLnJvb20ubmV4dEludChsaXN0Lmxlbmd0aCldOwogICAgY29u
c3QgY2hhcmFjdGVyID0gQ0hBUkFDVEVSUy5pbmRleE9mKG1hbi5jaGFyKTsKICAgIG1hbi5sZXZl
bCA9IDE7CiAgICBpZiAoaHVtYW4pIHsKICAgICAgaWYgKHNsb3QubGV2ZWxzW2NoYXJhY3Rlcl0g
PiAwKSBtYW4ubGV2ZWwgPSBzbG90LmxldmVsc1tjaGFyYWN0ZXJdOwogICAgfSBlbHNlIHsKICAg
ICAgbWFuLmxldmVsID0gcm9vbS5jb21wdXRlckxldmVsKGNoYXJhY3Rlcik7CiAgICB9CiAgICBm
b3IgKGNvbnN0IG90aGVyIG9mIHJvb20ubWVuKSBpZiAob3RoZXIuZXhpc3RzICYmIG90aGVyLmNv
bW1hbmRlciA9PT0gaW5kZXgpIG90aGVyLmxldmVsID0gbWFuLmxldmVsOwogIH0KCiAgLy8gaS5n
KFN0cmluZyk6IGNoYXQgdGhhdCBzdGFydHMgd2l0aCAiLyIgaXMgYSBjb21tYW5kLiBSZXR1cm5z
IHdoZXRoZXIgdGhlIGxpbmUgZ29lcyB0byBldmVyeW9uZS4KICBjb21tYW5kKHRleHQpIHsKICAg
IGlmICh0ZXh0ID09PSBudWxsKSByZXR1cm4gdHJ1ZTsKICAgIGNvbnN0IG1lc3NhZ2UgPSB0ZXh0
LnRyaW0oKTsKICAgIGlmICghbWVzc2FnZSB8fCBtZXNzYWdlWzBdICE9PSAnLycpIHJldHVybiB0
cnVlOwogICAgY29uc3Qgd29yZHMgPSBtZXNzYWdlLnNwbGl0KC9ccysvKTsKICAgIGNvbnN0IG5h
bWUgPSB3b3Jkc1swXS50b0xvd2VyQ2FzZSgpOwogICAgY29uc3Qgcm9vbSA9IHRoaXMucm9vbTsK
ICAgIGlmIChuYW1lID09PSAnL2hlbHAnKSB7CiAgICAgIGlmICh3b3Jkcy5sZW5ndGggPiAxKSBy
ZXR1cm4gdHJ1ZTsKICAgICAgdGhpcy5ub3RpY2UoJzxiPkNvbW1hbmRzIGF2YWlsYWJsZTwvYj46
ICAvcXVpdCwgL2NsZWFyLCAvbWUsIC9sYXQuIDxiciAvPlR5cGUgPyBhZnRlciBhIGNvbW1hbmQg
dG8gbGVhcm4gYWJvdXQgaXQuIEUuZy46IC9xdWl0ID8gJyk7CiAgICAgIHJldHVybiB0cnVlOwog
ICAgfQogICAgaWYgKG5hbWUgPT09ICcvcXVpdCcgfHwgbmFtZSA9PT0gJy9leGl0JykgewogICAg
ICBpZiAod29yZHMubGVuZ3RoID4gMSAmJiB3b3Jkc1sxXSA9PT0gJz8nKSB7CiAgICAgICAgdGhp
cy5ub3RpY2UoJzxiPlF1aXQ8L2I+OiBZb3Ugd2lsbCBleGl0IHRoZSByb29tLjxiciAvPklucHV0
czogL3F1aXQsIC9leGl0LicpOwogICAgICAgIHJldHVybiB0cnVlOwogICAgICB9CiAgICAgIHRo
aXMua2lja2VkID0gdHJ1ZTsKICAgICAgdGhpcy5sZWF2ZSgpOwogICAgICB0aGlzLmNsb3NlKCk7
CiAgICAgIHJldHVybiB0cnVlOwogICAgfQogICAgaWYgKG5hbWUgPT09ICcvY2xlYXInIHx8IG5h
bWUgPT09ICcvY2xlYW4nKSB7CiAgICAgIGlmICh3b3Jkcy5sZW5ndGggPiAxKSB7CiAgICAgICAg
aWYgKHdvcmRzWzFdID09PSAnPycpIHRoaXMubm90aWNlKCc8Yj5DbGVhcjwvYj46IFdpbGwgY2xl
YXIgYWxsIHRoZSBjaGF0IG9uIHlvdXIgc2NyZWVuLjxiciAvPklucHV0czogL2NsZWFyLCAvY2xl
YW4uJyk7CiAgICAgICAgcmV0dXJuIHRydWU7CiAgICAgIH0KICAgICAgZm9yIChsZXQgayA9IDA7
IGsgPCA1MDsgayArPSAxKSB0aGlzLm5vdGljZSgnPGJyIC8+Jyk7CiAgICAgIGZvciAoY29uc3Qg
c2xvdCBvZiByb29tLm9ubGluZSgpKSB7CiAgICAgICAgaWYgKHNsb3QuY29ubmVjdGlvbiAhPT0g
dGhpcykgc2xvdC5jb25uZWN0aW9uLnNlbmQoYDxjaGF0PjxjPiR7dGhpcy5pbmRleH08L2M+PG0+
PCFbQ0RBVEFbJHt3b3Jkc1swXX1dXT48L20+PC9jaGF0PmApOwogICAgICB9CiAgICAgIHJldHVy
biBmYWxzZTsKICAgIH0KICAgIGlmIChuYW1lID09PSAnL21lJykgewogICAgICBpZiAod29yZHMu
bGVuZ3RoID4gMSAmJiB3b3Jkc1sxXSAhPT0gJz8nKSB7CiAgICAgICAgdGhpcy5hbm5vdW5jZShg
PGZvbnQgY29sb3I9IiNDQ0NDRkYiPjxpPio8Yj4gJHt0aGlzLm5hbWV9PC9iPiAke3dvcmRzLnNs
aWNlKDEpLmpvaW4oJyAnKX0gPC9pPjwvZm9udD5gKTsKICAgICAgICByZXR1cm4gZmFsc2U7CiAg
ICAgIH0KICAgICAgdGhpcy5ub3RpY2UoJzxiPk1FPC9iPjogU2VuZHMgdGhlIGFjdGlvbiB0byB0
aGUgY2hhdCAoYWN0aW9ucyBhcmUgd3JpdHRlbiBpbiB0aGUgM3JkIHBlcnNvbiwgbGlrZSAvbWUg
anVtcHMpLicpOwogICAgICByZXR1cm4gdHJ1ZTsKICAgIH0KICAgIGlmIChuYW1lID09PSAnL2xh
dCcgfHwgbmFtZSA9PT0gJy9sYXRlbmN5JykgewogICAgICBjb25zdCBoZWxwID0gJ0l0IHdpbGwg
bmVlZCBhIGxhdGVuY3kgbnVtYmVyIGJldHdlZW4gMSBhbmQgOTkgYWZ0ZXIgdGhlIGNvbW1hbmQu
IEUuZy46IC9sYXQgNyc7CiAgICAgIGlmICh3b3Jkcy5sZW5ndGggPD0gMSkgdGhpcy5ub3RpY2Uo
YDxiPkxhdGVuY3k8L2I+OiAke2hlbHB9YCk7CiAgICAgIGVsc2UgaWYgKHdvcmRzWzFdID09PSAn
PycpIHRoaXMubm90aWNlKGA8Yj5MYXRlbmN5PC9iPjogQ2hhbmdlcyB5b3VyIGxhdGVuY3kuICR7
aGVscH08YnIgLz5JbnB1dHM6IC9sYXQsIC9sYXRlbmN5LmApOwogICAgICBlbHNlIGlmICghL15b
LStdP1xkKyQvLnRlc3Qod29yZHNbMV0pKSB0aGlzLm5vdGljZShgPGI+TGF0ZW5jeTwvYj46ICR7
aGVscH1gKTsKICAgICAgZWxzZSB7CiAgICAgICAgY29uc3QgdmFsdWUgPSBOdW1iZXIod29yZHNb
MV0pOwogICAgICAgIGlmICh2YWx1ZSA8PSAwKSB0aGlzLm5vdGljZSgnPGI+TGF0ZW5jeTwvYj46
IFlvdXIgbGF0ZW5jeSBtdXN0IGJlIGJldHdlZW4gMSBhbmQgOTkuJyk7CiAgICAgICAgZWxzZSBp
ZiAodmFsdWUgPiA5OSkgdGhpcy5ub3RpY2UoJ1JlYWxseT8nKTsKICAgICAgICBlbHNlIHsKICAg
ICAgICAgIGNvbnN0IHNsb3QgPSB0aGlzLnNsb3Q7CiAgICAgICAgICBzbG90LmxhdGVuY3kgPSB2
YWx1ZSArIDE7CiAgICAgICAgICBzbG90LmxhdGVuY3lUYXJnZXQgPSBzbG90LmxhdGVuY3k7CiAg
ICAgICAgICB0aGlzLm5vdGljZShgPGI+TGF0ZW5jeTwvYj46IFlvdXIgbGF0ZW5jeSBoYXMgYmVl
biBjaGFuZ2VkIHRvICR7c2xvdC5sYXRlbmN5IC0gMX0uYCk7CiAgICAgICAgICByb29tLmJyb2Fk
Y2FzdExpc3QoLTEsIC0xKTsKICAgICAgICB9CiAgICAgIH0KICAgICAgcmV0dXJuIHRydWU7CiAg
ICB9CiAgICB0aGlzLm5vdGljZSgnVW5yZWNvZ25pemVkIGNvbW1hbmQuJyk7CiAgICByZXR1cm4g
dHJ1ZTsKICB9Cn0KCm1vZHVsZS5leHBvcnRzID0geyBIZlJvb20sIEhmQ29ubmVjdGlvbiwgcGFy
c2VYbWwsIGJ5VGFnLCB2YWx1ZU9mLCBYbWxFcnJvciwgZml4Q29tbWFuZE51bWJlciwgVkVSU0lP
TiwgQ0xJRU5UUywgQ0hBUkFDVEVSUyB9Owo=
LF2_PAYLOAD
}
write_hoc_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLwovLyBSZWluZm9yY2VtZW50IGxlYXJu
aW5nIG9uIG1hbnkgbWFjaGluZXMgKHBhY2thZ2UgOTApOiB0aGUgcmVsYXkgaGFuZHMgdGhlIGZp
Z2h0ZXJzIG9mIGEgam9iIG91dCB0byB0aGUKLy8gbWFjaGluZXMgdGhhdCBhc2sgZm9yIHdvcmsg
KHRoZSBYT0kga2l0J3MgbWF5LWNvbi5iYXQsIG9uZSBmaWdodGVyIHRvIGVhY2ggc2xvdCBvZiBh
IG1hY2hpbmUpIGFuZCBrZWVwcyB3aGF0Ci8vIGEgbWFjaGluZSBzZW5kcyBiYWNrIHdoZW4gaXRz
IGZpZ2h0ZXIgaXMgZG9uZSAodG9tLXRhdC50eHQsIHhhYy1uaGFuLnR4dCwgdGhlIGNob3NlbiBu
ZXR3b3JrKSwgZm9yIHRoZQovLyBvd25lcidzIG1hY2hpbmUgdG8gZG93bmxvYWQgKGR1YS1iby1u
YW8tdmFvLW1vZC5iYXQpLiBUaGUgbWFjaGluZXMgZG8gdGhlIGxlYXJuaW5nIChob2MtdGFuZy1j
dW9uZy5iYXQpOyB0aGUKLy8gcmVsYXkgb25seSBwYXNzZXMgc21hbGwgdGV4dCBmaWxlcywgYWJv
dXQgMSBNQiBhIGZpZ2h0ZXIsIGFuZCB0aGUgbW9kIG9uY2UgdG8gZWFjaCBtYWNoaW5lIHRoYXQg
YXNrcyBmb3IgaXQuCi8vCi8vIFRoZSBqb2IgaXMgc2V0IG9uIHRoZSBwYWdlIC9ob2Mgd2l0aCBB
RE1JTl9LRVk7IHRoZSBtYWNoaW5lcyB1c2UgdGhlIGpvYidzIG93biBrZXkgKFgtSG9jLUtleSks
IHdoaWNoIHRoZSBwYWdlCi8vIHdyaXRlcyBpbnRvIHRoZSBmaWxlIG1heS1jb24tY2FpLWRhdC5i
YXQgaXQgZ2l2ZXMgb3V0LiBLZXB0IGluIEhPQ19ESVIgKGRlZmF1bHQgPFBBQ0tTX0RJUj4vaG9j
KTogdmllYy5qc29uCi8vICh0aGUgam9iIGFuZCBldmVyeSBmaWdodGVyJ3Mgc3RhdGUpIGFuZCBu
di88ZmlnaHRlcj4vICh0aGUgZmlsZXMgc2VudCBiYWNrKS4KLy8KLy8gICBHRVQgICAgL2hvYyAg
ICAgICAgICAgICAgICAgICAgICAgICAgIHRoZSBwYWdlCi8vICAgR0VUICAgIC9ob2MvYXBpL3Ry
YW5nLXRoYWkgICAgICAgICAgICB0aGUgam9iIGFuZCBpdHMgZmlnaHRlcnMgKEpTT047IFgtQWRt
aW4tS2V5KQovLyAgIFBVVCAgICAvaG9jL2FwaS9jYWktZGF0ICAgICAgICAgICAgICAgdGhlIG1v
ZCBhbmQgdGhlIHNldHRpbmdzOiB7InBhY2siLCJzZXR0aW5ncyJ9IChYLUFkbWluLUtleSkKLy8g
ICBQT1NUICAgL2hvYy9hcGkvdGhlbSAgICAgICAgICAgICAgICAgIGFkZCBmaWdodGVyczogeyJm
aWdodGVycyI6IjE2IDI1IDgifSAoWC1BZG1pbi1LZXkpCi8vICAgUE9TVCAgIC9ob2MvYXBpL3Ry
YS1sYWkvPGZpZ2h0ZXI+ICAgICBoYW5kIGl0IG91dCBhZ2FpbiAoWC1BZG1pbi1LZXkpCi8vICAg
REVMRVRFIC9ob2MvYXBpL252LzxmaWdodGVyPiAgICAgICAgICB0YWtlIGl0IG9mZiB0aGUgam9i
LCB3aXRoIGl0cyBmaWxlcyAoWC1BZG1pbi1LZXkpCi8vICAgUE9TVCAgIC9ob2MvYXBpL3ZpZWMt
bW9pICAgICAgICAgICAgICBhIG5ldyBqb2I6IGV2ZXJ5IGZpZ2h0ZXIgZ29lcywgd2l0aCBpdHMg
ZmlsZXMgLSB0aGUga2V5LCB0aGUgbW9kIGFuZCB0aGUKLy8gICAgICAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgIHNldHRpbmdzIHN0YXkgKFgtQWRtaW4tS2V5OyBwYWNrYWdlIDk0
KS4gVGhlIHJlc3VsdHMgYXJlIGtlcHQgYnkgZmlnaHRlcgovLyAgICAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgKGFuIGlkLCBvciBhIG5hbWUpLCBhbmQgdHdvIG1vZHMgbW9z
dGx5IHNoYXJlIGlkczogdGhlIGpvYiBvZiBhIG1vZCBkb25lLAovLyAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgYSBuZXcgb25lIGtlZXBzIGl0cyByZXN1bHRzIGZyb20g
YmVpbmcgdGFrZW4gZm9yIHRoZSBuZXh0IG1vZCdzLgovLyAgIFBPU1QgICAvaG9jL2FwaS9kb2kt
bWEgICAgICAgICAgICAgICAgYSBuZXcga2V5IGZvciB0aGUgbWFjaGluZXMgKFgtQWRtaW4tS2V5
KQovLyBUaGUgbWFjaGluZXMnIHJlcXVlc3RzIChYLUhvYy1LZXksIG9yIFgtQWRtaW4tS2V5OyBh
bnN3ZXJzIGFzIEtFWT12YWx1ZSBsaW5lcywgd2hpY2ggYSAuYmF0IGZpbGUgcmVhZHMsIGFuZAov
LyBMT0k9PHdoYXQgd2VudCB3cm9uZz4gd2l0aCBhbiBlcnJvciBzdGF0dXMpOgovLyAgIEdFVCAg
ICAvaG9jL2FwaS92aWVjICAgICAgICAgICAgICAgICAgdGhlIHNldHRpbmdzLCBhbmQgdGhlIG1v
ZCdzIFBBQ0tfSUQgYW5kIFBBQ0tfU0hBMjU2IChub25lOiBlYWNoIG1hY2hpbmUncyBvd24pCi8v
ICAgR0VUICAgIC9ob2MvYXBpL2Jhbi1tb2QgICAgICAgICAgICAgICB0aGUgam9iJ3MgbW9kIChv
bmUgb2YgdGhlIHJlbGF5J3MgcGFja3MpCi8vICAgUE9TVCAgIC9ob2MvYXBpL25oYW4/bWF5PTxz
bG90PiAgICAgICB0aGUgZmlnaHRlciB0aGF0IHNsb3QgaG9sZHMsIGVsc2UgdGhlIG5leHQgd2Fp
dGluZyBvbmUgKE5WPS4uLiksIG9yIEhFVD0xCi8vICAgUE9TVCAgIC9ob2MvYXBpL2Jhby88Zmln
aHRlcj4/bWF5PTxzbG90PiZ2b25nPTxuPiAgIGEgY2hlY2sncyBsaW5lcyAodGhlIGJvZHkpLCBh
cyBpdCBsZWFybnMKLy8gICBQVVQgICAgL2hvYy9hcGkvbm9wLzxmaWdodGVyPi88ZmlsZT4/bWF5
PTxzbG90PiAgICAgYSBmaWxlIG9mIGl0cyByZXN1bHRzICh0aGUgYm9keSkKLy8gICBQT1NUICAg
L2hvYy9hcGkveG9uZy88ZmlnaHRlcj4/bWF5PTxzbG90PiAgICAgICAgICAgZG9uZSAodG9tLXRh
dC50eHQgc2VudCBiZWZvcmUpCi8vICAgUE9TVCAgIC9ob2MvYXBpL2xvaS88ZmlnaHRlcj4/bWF5
PTxzbG90PiAgICAgICAgICAgIGZhaWxlZCAodGhlIGJvZHk6IHRoZSBlbmQgb2YgaXRzIGFjY291
bnQpCi8vICAgUE9TVCAgIC9ob2MvYXBpL3RyYS88ZmlnaHRlcj4/bWF5PTxzbG90PiAgICAgICAg
ICAgIGdpdmVuIGJhY2s6IHRoYXQgbWFjaGluZSBjYW5ub3QgbGVhcm4gKG5vIGdhbWUsIG5vIG1v
ZC4uLiksCi8vICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg
ICAgICAgICBhbm90aGVyIG1heSB0YWtlIGl0IChwYWNrYWdlIDkxKQovLyAgIEdFVCAgICAvaG9j
L2FwaS9rZXQtcXVhICAgICAgICAgICAgICAgdGhlIGZpZ2h0ZXJzIGRvbmU6ICI8ZmlnaHRlcj4g
PGZpbGU+IDxmaWxlPi4uLiIgbGluZXMKLy8gICBHRVQgICAgL2hvYy9hcGkvdGVwLzxmaWdodGVy
Pi88ZmlsZT4gIG9uZSBvZiB0aGVpciBmaWxlcwondXNlIHN0cmljdCc7Cgpjb25zdCBjcnlwdG8g
PSByZXF1aXJlKCdub2RlOmNyeXB0bycpOwpjb25zdCBmcyA9IHJlcXVpcmUoJ25vZGU6ZnMnKTsK
Y29uc3QgZnNwID0gcmVxdWlyZSgnbm9kZTpmcy9wcm9taXNlcycpOwpjb25zdCBwYXRoID0gcmVx
dWlyZSgnbm9kZTpwYXRoJyk7CgovLyBBIGZpZ2h0ZXIgYXMgaG9jLXRhbmctY3VvbmcuYmF0IHRh
a2VzIGl0IChhbiBpZCwgb3IgYSBuYW1lIHRoZSBtb2Qga25vd3MpIGFuZCB0aGUgZm9sZGVyIG5h
bWVkIGFmdGVyIGl0Lgpjb25zdCBGSUdIVEVSID0gL15bQS1aYS16MC05XVtBLVphLXowLTlfLi1d
ezAsMzl9JC87Ci8vIEEgbWFjaGluZSdzIHNsb3QsIGFzIG1heS1jb24uYmF0IG5hbWVzIGl0OiA8
bWFjaGluZT4tbzxuPi4KY29uc3QgU0xPVCA9IC9eW0EtWmEtejAtOV1bQS1aYS16MC05Xy4tXXsw
LDYzfSQvOwovLyBUaGUgZmlsZXMgb2YgYSBmaWdodGVyJ3MgcmVzdWx0cyB0aGF0IGEgbWFjaGlu
ZSBtYXkgc2VuZC4KY29uc3QgUkVTVUxUID0gL14odG9tLXRhdHx4YWMtbmhhbnx0b3QtbmhhdHxi
by1uYW8tdG90LW5oYXR8Ym8tbmFvLVswLTldezEsNn18eGFjLW5oYW4tWzAtOV17MSw2fXxraWVt
LXRyYS1bMC05XXsxLDZ9KVwudHh0JC87CmNvbnN0IFBBQ0tfSUQgPSAvXlthLXowLTldW2EtejAt
OS1dezAsMzl9JC87CmNvbnN0IE1JQiA9IDEwMjQgKiAxMDI0Owpjb25zdCBGSUxFX0xJTUlUID0g
MTYgKiBNSUI7CmNvbnN0IEZJR0hURVJfTElNSVQgPSA2NCAqIE1JQjsKY29uc3QgVEVYVF9MSU1J
VCA9IDY0ICogMTAyNDsKY29uc3QgTUFYX0ZJR0hURVJTID0gMjAwMDsKLy8gVGhlIHNldHRpbmdz
IGEgbWFjaGluZSBsZWFybnMgYSBmaWdodGVyIHdpdGggKGhvYy10YW5nLWN1b25nLmJhdCdzIG5h
bWVzKTogZGVmYXVsdCwgbGVhc3QsIG1vc3QuIE1PSV9OViBpcwovLyBob3cgbWFueSBwcm9jZXNz
ZXMgYSBmaWdodGVyIGdldHM6IGEgbWFjaGluZSB0YWtlcyBhcyBtYW55IGZpZ2h0ZXJzIGF0IG9u
Y2UgYXMgaXQgaGFzIHRocmVhZHMgZm9yLiBEVU5HX1NPTQovLyAocGFja2FnZSA5Nyk6IGEgZmln
aHRlciB3aG9zZSBjaGVja3MgaGF2ZSBub3QgZ290IGJldHRlciBmb3IgdGhhdCBtYW55IHJvdW5k
cyBzdG9wcyBlYXJseSAoMDogbmV2ZXIpLCBhbmQgaXRzCi8vIHNsb3QgdGFrZXMgdGhlIG5leHQg
b25lOyBWT05HIGlzIHRoZW4gdGhlIG1vc3QgaXQgbGVhcm5zLiBET0lfVEhVIChwYWNrYWdlIDEx
Mik6IDEgLSB0aGUgb3Bwb25lbnRzIHdpdGggYW4gQUkgc2NyaXB0Ci8vIG9mIHRoZSBtb2QncyBv
d24gKFNhdWNlJ3MgQUkpIHBsYXkgaXQsIHRoZSBraXQncyBET0lfVEhVPWNsYXNzaWM7IDAgLSBY
T0kgd2l0aG91dCBhIG5ldHdvcmssIGFzIGJlZm9yZS4KY29uc3QgU0VUVElOR1MgPSB7CiAgVk9O
RzogWzUwMCwgMSwgMTAwMDAwXSwKICBUUkFOOiBbMjAsIDEsIDEwMDBdLAogIEtJRU1fVFJBX01P
STogWzUwLCAwLCAxMDAwMDBdLAogIFRSQU5fS0lFTV9UUkE6IFsxMiwgMSwgMTAwMF0sCiAgVFJB
Tl9YQUNfTkhBTjogWzcyMCwgMCwgMTAwMDAwMF0sCiAgTU9JX05WOiBbMzMsIDEsIDEwMjRdLAog
IERVTkdfU09NOiBbNDAwLCAwLCAxMDAwMDBdLAogIERPSV9USFU6IFswLCAwLCAxXSwKfTsKY29u
c3QgU1RBVEVTID0gbmV3IFNldChbJ2NobycsICdkYW5nJywgJ3hvbmcnLCAnbG9pJ10pOwoKZnVu
Y3Rpb24gc2FtZUtleShnaXZlbiwgZXhwZWN0ZWQpIHsKICBjb25zdCBhID0gY3J5cHRvLmNyZWF0
ZUhhc2goJ3NoYTI1NicpLnVwZGF0ZShTdHJpbmcoZ2l2ZW4gfHwgJycpKS5kaWdlc3QoKTsKICBj
b25zdCBiID0gY3J5cHRvLmNyZWF0ZUhhc2goJ3NoYTI1NicpLnVwZGF0ZShTdHJpbmcoZXhwZWN0
ZWQpKS5kaWdlc3QoKTsKICByZXR1cm4gY3J5cHRvLnRpbWluZ1NhZmVFcXVhbChhLCBiKTsKfQoK
Y2xhc3MgQW5zd2VyIGV4dGVuZHMgRXJyb3IgewogIGNvbnN0cnVjdG9yKHN0YXR1cywgbWVzc2Fn
ZSkgewogICAgc3VwZXIobWVzc2FnZSk7CiAgICB0aGlzLnN0YXR1cyA9IHN0YXR1czsKICB9Cn0K
CmZ1bmN0aW9uIGNsZWFuU2V0dGluZ3MoZ2l2ZW4pIHsKICBjb25zdCBzZXR0aW5ncyA9IHt9Owog
IGZvciAoY29uc3QgW25hbWUsIFtmYWxsYmFjaywgbGVhc3QsIG1vc3RdXSBvZiBPYmplY3QuZW50
cmllcyhTRVRUSU5HUykpIHsKICAgIGNvbnN0IHZhbHVlID0gTnVtYmVyKGdpdmVuICYmIGdpdmVu
W25hbWVdKTsKICAgIHNldHRpbmdzW25hbWVdID0gTnVtYmVyLmlzSW50ZWdlcih2YWx1ZSkgJiYg
dmFsdWUgPj0gbGVhc3QgJiYgdmFsdWUgPD0gbW9zdCA/IHZhbHVlIDogZmFsbGJhY2s7CiAgfQog
IHJldHVybiBzZXR0aW5nczsKfQoKZnVuY3Rpb24gY2xlYW5GaWdodGVyKGdpdmVuKSB7CiAgY29u
c3QgdGV4dCA9ICh2YWx1ZSwgbGltaXQgPSAyMDApID0+ICh0eXBlb2YgdmFsdWUgPT09ICdzdHJp
bmcnID8gdmFsdWUuc2xpY2UoMCwgbGltaXQpIDogJycpOwogIGNvbnN0IG51bWJlciA9ICh2YWx1
ZSkgPT4gKHR5cGVvZiB2YWx1ZSA9PT0gJ251bWJlcicgJiYgTnVtYmVyLmlzRmluaXRlKHZhbHVl
KSA/IHZhbHVlIDogbnVsbCk7CiAgcmV0dXJuIHsKICAgIHN0YXRlOiBTVEFURVMuaGFzKGdpdmVu
LnN0YXRlKSA/IGdpdmVuLnN0YXRlIDogJ2NobycsCiAgICBtYXk6IFNMT1QudGVzdChnaXZlbi5t
YXkgfHwgJycpID8gZ2l2ZW4ubWF5IDogJycsCiAgICBzaW5jZTogdGV4dChnaXZlbi5zaW5jZSwg
NDApLAogICAgdXBkYXRlZDogdGV4dChnaXZlbi51cGRhdGVkLCA0MCksCiAgICB2b25nOiBOdW1i
ZXIuaXNJbnRlZ2VyKGdpdmVuLnZvbmcpID8gZ2l2ZW4udm9uZyA6IDAsCiAgICBraWVtOiBudW1i
ZXIoZ2l2ZW4ua2llbSksIC8vIHRoZSBsYXN0IGNoZWNrJ3MgIm5ldHdvcmsgLSBYT0kiLCBwb2lu
dHMgcGVyIDEwMCBnYW1lcwogICAgdGVuOiB0ZXh0KGdpdmVuLnRlbiwgNjApLCAvLyB0aGUgZmln
aHRlcidzIG5hbWUgaW4gdGhlIG1vZCwgZnJvbSB0b20tdGF0LnR4dAogICAgY2hvbjogTnVtYmVy
LmlzSW50ZWdlcihnaXZlbi5jaG9uKSA/IGdpdmVuLmNob24gOiAwLCAvLyB0aGUgcm91bmQgb2Yg
dGhlIG5ldHdvcmsgY2hvc2VuICh4YWMtbmhhbi50eHQpCiAgICBkaWVtOiBudW1iZXIoZ2l2ZW4u
ZGllbSksIC8vIGl0cyBzY29yZSBvbiBuZXcgZ2FtZXMsIHBvaW50cyBwZXIgMTAwIGdhbWVzCiAg
ICBjdW9pOiBOdW1iZXIuaXNJbnRlZ2VyKGdpdmVuLmN1b2kpID8gZ2l2ZW4uY3VvaSA6IDAsIC8v
IHRoZSByb3VuZHMgaXQgbGVhcm5lZCAodG9tLXRhdC50eHQncyBsYXN0IEtFVCBUSFVDIGxpbmUp
CiAgICBkdW5nOiBnaXZlbi5kdW5nID09PSB0cnVlLCAvLyBpdCBzdG9wcGVkIGVhcmx5OiBubyBi
ZXR0ZXIgZm9yIERVTkdfU09NIHJvdW5kcwogICAgZmlsZXM6IEFycmF5LmlzQXJyYXkoZ2l2ZW4u
ZmlsZXMpID8gZ2l2ZW4uZmlsZXMuZmlsdGVyKChuYW1lKSA9PiBSRVNVTFQudGVzdChuYW1lKSkg
OiBbXSwKICAgIGxvaTogdGV4dChnaXZlbi5sb2ksIDIwMDApLAogICAgeG9uZzogdGV4dChnaXZl
bi54b25nLCA0MCksCiAgfTsKfQoKLy8gIm5ldHdvcmsgLSBYT0kgKzM4LjAgcG9pbnRzIiBvZiBh
IGNoZWNrJ3MgZ3JlZWR5IGxpbmUuCmZ1bmN0aW9uIGNoZWNrU2NvcmUodGV4dCkgewogIGNvbnN0
IGxpbmUgPSBTdHJpbmcodGV4dCkuc3BsaXQoL1xyP1xuLykuZmluZCgob25lKSA9PiAvZ3JlZWR5
Ly50ZXN0KG9uZSkpIHx8IFN0cmluZyh0ZXh0KTsKICBjb25zdCBmb3VuZCA9IGxpbmUubWF0Y2go
L25ldHdvcmsgLSBYT0kgKFsrLV0/WzAtOS5dKykgcG9pbnRzLyk7CiAgcmV0dXJuIGZvdW5kID8g
TnVtYmVyKGZvdW5kWzFdKSA6IG51bGw7Cn0KCmZ1bmN0aW9uIGNyZWF0ZUhvYyhjb25maWcsIHsg
bG9nID0gKCkgPT4ge30sIGNsaWVudEFkZHJlc3MgPSAocmVxKSA9PiByZXEuc29ja2V0LnJlbW90
ZUFkZHJlc3MgfHwgJ3Vua25vd24nIH0gPSB7fSkgewogIGNvbnN0IGRpcmVjdG9yeSA9IGNvbmZp
Zy5ob2NEaXIgfHwgKGNvbmZpZy5wYWNrc0RpciA/IHBhdGguam9pbihjb25maWcucGFja3NEaXIs
ICdob2MnKSA6ICcnKTsKICBjb25zdCBmYWlsdXJlcyA9IG5ldyBNYXAoKTsgLy8gY2xpZW50IGFk
ZHJlc3MgLT4geyBjb3VudCwgdW50aWwgfTogd3Jvbmcga2V5cwogIGNvbnN0IGpvYiA9IGxvYWQo
KTsKCiAgZnVuY3Rpb24gYmxhbmsoKSB7CiAgICByZXR1cm4geyBrZXk6ICcnLCBwYWNrOiAnJywg
c2V0dGluZ3M6IGNsZWFuU2V0dGluZ3Moe30pLCBvcmRlcjogW10sIGZpZ2h0ZXJzOiB7fSB9Owog
IH0KCiAgZnVuY3Rpb24gbG9hZCgpIHsKICAgIGNvbnN0IGZyZXNoID0gYmxhbmsoKTsKICAgIGlm
ICghZGlyZWN0b3J5KSByZXR1cm4gZnJlc2g7CiAgICBsZXQgZGF0YTsKICAgIHRyeSB7IGRhdGEg
PSBKU09OLnBhcnNlKGZzLnJlYWRGaWxlU3luYyhwYXRoLmpvaW4oZGlyZWN0b3J5LCAndmllYy5q
c29uJyksICd1dGY4JykpOyB9IGNhdGNoIHsgcmV0dXJuIGZyZXNoOyB9CiAgICBpZiAodHlwZW9m
IGRhdGEua2V5ID09PSAnc3RyaW5nJyAmJiAvXlthLWYwLTldezI0LDY0fSQvLnRlc3QoZGF0YS5r
ZXkpKSBmcmVzaC5rZXkgPSBkYXRhLmtleTsKICAgIGlmICh0eXBlb2YgZGF0YS5wYWNrID09PSAn
c3RyaW5nJyAmJiBQQUNLX0lELnRlc3QoZGF0YS5wYWNrKSkgZnJlc2gucGFjayA9IGRhdGEucGFj
azsKICAgIGZyZXNoLnNldHRpbmdzID0gY2xlYW5TZXR0aW5ncyhkYXRhLnNldHRpbmdzKTsKICAg
IGZvciAoY29uc3QgaWQgb2YgQXJyYXkuaXNBcnJheShkYXRhLm9yZGVyKSA/IGRhdGEub3JkZXIg
OiBbXSkgewogICAgICBpZiAodHlwZW9mIGlkICE9PSAnc3RyaW5nJyB8fCAhRklHSFRFUi50ZXN0
KGlkKSB8fCBmcmVzaC5maWdodGVyc1tpZF0pIGNvbnRpbnVlOwogICAgICBmcmVzaC5vcmRlci5w
dXNoKGlkKTsKICAgICAgZnJlc2guZmlnaHRlcnNbaWRdID0gY2xlYW5GaWdodGVyKChkYXRhLmZp
Z2h0ZXJzICYmIGRhdGEuZmlnaHRlcnNbaWRdKSB8fCB7fSk7CiAgICB9CiAgICByZXR1cm4gZnJl
c2g7CiAgfQoKICBmdW5jdGlvbiBzYXZlKCkgewogICAgaWYgKCFkaXJlY3RvcnkpIHJldHVybjsK
ICAgIGZzLm1rZGlyU3luYyhkaXJlY3RvcnksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOwogICAgY29u
c3QgZmlsZSA9IHBhdGguam9pbihkaXJlY3RvcnksICd2aWVjLmpzb24nKTsKICAgIGZzLndyaXRl
RmlsZVN5bmMoYCR7ZmlsZX0udG1wYCwgSlNPTi5zdHJpbmdpZnkoam9iLCBudWxsLCAxKSk7CiAg
ICBmcy5yZW5hbWVTeW5jKGAke2ZpbGV9LnRtcGAsIGZpbGUpOwogIH0KCiAgY29uc3QgZm9sZGVy
ID0gKGlkKSA9PiBwYXRoLmpvaW4oZGlyZWN0b3J5LCAnbnYnLCBpZCk7CiAgY29uc3Qgbm93ID0g
KCkgPT4gbmV3IERhdGUoKS50b0lTT1N0cmluZygpOwoKICBmdW5jdGlvbiBjb3VudGVkKGFkZHJl
c3MpIHsKICAgIGNvbnN0IHRpbWUgPSBEYXRlLm5vdygpOwogICAgbGV0IGVudHJ5ID0gZmFpbHVy
ZXMuZ2V0KGFkZHJlc3MpOwogICAgaWYgKCFlbnRyeSB8fCBlbnRyeS51bnRpbCA8PSB0aW1lKSB7
CiAgICAgIGVudHJ5ID0geyBjb3VudDogMCwgdW50aWw6IHRpbWUgKyAzNjAwMDAwIH07CiAgICAg
IGZhaWx1cmVzLnNldChhZGRyZXNzLCBlbnRyeSk7CiAgICB9CiAgICByZXR1cm4gZW50cnk7CiAg
fQoKICAvLyBBRE1JTl9LRVksIG9yIChtYWNoaW5lID0gdHJ1ZSkgdGhlIGpvYidzIGtleSBhcyB3
ZWxsLgogIGZ1bmN0aW9uIGF1dGhvcml6ZShyZXEsIG1hY2hpbmUpIHsKICAgIGNvbnN0IHRyaWVz
ID0gY291bnRlZChjbGllbnRBZGRyZXNzKHJlcSkpOwogICAgaWYgKHRyaWVzLmNvdW50ID49IDMw
KSB0aHJvdyBuZXcgQW5zd2VyKDQyOSwgJ1NhaSBtYSBxdWEgbmhpZXUgbGFuLCB0aHUgbGFpIHNh
dSBtb3QgZ2lvLicpOwogICAgY29uc3QgYWRtaW4gPSBjb25maWcuYWRtaW5LZXkgJiYgc2FtZUtl
eShyZXEuaGVhZGVyc1sneC1hZG1pbi1rZXknXSwgY29uZmlnLmFkbWluS2V5KTsKICAgIGNvbnN0
IHdvcmtlciA9IG1hY2hpbmUgJiYgam9iLmtleSAmJiBzYW1lS2V5KHJlcS5oZWFkZXJzWyd4LWhv
Yy1rZXknXSwgam9iLmtleSk7CiAgICBpZiAoYWRtaW4gfHwgd29ya2VyKSByZXR1cm47CiAgICB0
cmllcy5jb3VudCArPSAxOwogICAgaWYgKCFjb25maWcuYWRtaW5LZXkpIHRocm93IG5ldyBBbnN3
ZXIoNDAzLCAnQ2h1YSBkYXQgQURNSU5fS0VZIGNobyByZWxheSAoY2hheSBsYWkgaW5zdGFsbC12
cHMuc2gpLicpOwogICAgaWYgKG1hY2hpbmUgJiYgIWpvYi5rZXkpIHRocm93IG5ldyBBbnN3ZXIo
NDAzLCAnQ2h1YSBjbyB2aWVjOiBkYXQgdmllYyBvIHRyYW5nIC9ob2MgdHJ1b2MuJyk7CiAgICB0
aHJvdyBuZXcgQW5zd2VyKDQwMSwgbWFjaGluZSA/ICdTYWkgbWEgbWF5IGNvbiAoSE9DX0tFWSk6
IGxheSBsYWkgZmlsZSBtYXktY29uLWNhaS1kYXQuYmF0IG8gdHJhbmcgL2hvYy4nCiAgICAgIDog
J1NhaSBtYSBxdWFuIHRyaSAoQURNSU5fS0VZKS4nKTsKICB9CgogIGZ1bmN0aW9uIHJlYWRCb2R5
KHJlcSwgbGltaXQpIHsKICAgIHJldHVybiBuZXcgUHJvbWlzZSgocmVzb2x2ZSwgcmVqZWN0KSA9
PiB7CiAgICAgIGNvbnN0IGRlY2xhcmVkID0gTnVtYmVyKHJlcS5oZWFkZXJzWydjb250ZW50LWxl
bmd0aCddIHx8IDApOwogICAgICBpZiAoZGVjbGFyZWQgPiBsaW1pdCkgewogICAgICAgIHJlcS5y
ZXN1bWUoKTsKICAgICAgICByZWplY3QobmV3IEFuc3dlcig0MTMsIGBRdWEgbG9uICh0b2kgZGEg
JHtNYXRoLnJvdW5kKGxpbWl0IC8gMTAyNCl9IEtCKS5gKSk7CiAgICAgICAgcmV0dXJuOwogICAg
ICB9CiAgICAgIGNvbnN0IGNodW5rcyA9IFtdOwogICAgICBsZXQgc2l6ZSA9IDA7CiAgICAgIGxl
dCBvdmVyID0gZmFsc2U7CiAgICAgIHJlcS5vbignZGF0YScsIChjaHVuaykgPT4gewogICAgICAg
IHNpemUgKz0gY2h1bmsubGVuZ3RoOwogICAgICAgIGlmIChzaXplID4gbGltaXQpIG92ZXIgPSB0
cnVlOwogICAgICAgIGlmICghb3ZlcikgY2h1bmtzLnB1c2goY2h1bmspOwogICAgICB9KTsKICAg
ICAgcmVxLm9uKCdlbmQnLCAoKSA9PiAob3ZlciA/IHJlamVjdChuZXcgQW5zd2VyKDQxMywgYFF1
YSBsb24gKHRvaSBkYSAke01hdGgucm91bmQobGltaXQgLyAxMDI0KX0gS0IpLmApKQogICAgICAg
IDogcmVzb2x2ZShCdWZmZXIuY29uY2F0KGNodW5rcykpKSk7CiAgICAgIHJlcS5vbignZXJyb3In
LCByZWplY3QpOwogICAgfSk7CiAgfQoKICAvLyBPbmUgbGluZSBlYWNoLCBMRiBvbmx5OiBjbWQn
cyBmb3IgL2YgcmVhZHMgdGhlbSBhcyB0aGV5IGFyZS4KICBmdW5jdGlvbiBsaW5lcyhyZXMsIHN0
YXR1cywgbGlzdCkgewogICAgcmVzLndyaXRlSGVhZChzdGF0dXMsIHsgJ2NvbnRlbnQtdHlwZSc6
ICd0ZXh0L3BsYWluOyBjaGFyc2V0PXV0Zi04JywgJ2NhY2hlLWNvbnRyb2wnOiAnbm8tc3RvcmUn
IH0pOwogICAgcmVzLmVuZChsaXN0Lm1hcCgobGluZSkgPT4gYCR7bGluZX1cbmApLmpvaW4oJycp
KTsKICB9CgogIGZ1bmN0aW9uIGpzb24ocmVzLCBzdGF0dXMsIGJvZHkpIHsKICAgIHJlcy53cml0
ZUhlYWQoc3RhdHVzLCB7ICdjb250ZW50LXR5cGUnOiAnYXBwbGljYXRpb24vanNvbjsgY2hhcnNl
dD11dGYtOCcsICdjYWNoZS1jb250cm9sJzogJ25vLXN0b3JlJyB9KTsKICAgIHJlcy5lbmQoSlNP
Ti5zdHJpbmdpZnkoYm9keSkpOwogIH0KCiAgZnVuY3Rpb24gc2V0dGluZ3NMaW5lcygpIHsKICAg
IGNvbnN0IGxpc3QgPSBPYmplY3QuZW50cmllcyhqb2Iuc2V0dGluZ3MpLm1hcCgoW25hbWUsIHZh
bHVlXSkgPT4gYCR7bmFtZX09JHt2YWx1ZX1gKTsKICAgIGNvbnN0IHBhY2sgPSBwYWNrSW5mbygp
OwogICAgaWYgKHBhY2spIGxpc3QucHVzaChgUEFDS19JRD0ke3BhY2suaWR9YCwgYFBBQ0tfU0hB
MjU2PSR7cGFjay5zaGEyNTZ9YCk7CiAgICByZXR1cm4gbGlzdDsKICB9CgogIC8vIFRoZSBqb2In
cyBtb2QsIHdoZW4gaXQgaXMgb25lIG9mIHRoZSByZWxheSdzIHBhY2tzOiBpdHMgZmlsZSBhbmQg
U0hBLTI1NiAocGFja3MuanMga2VlcHMgPGlkPi5qc29uIGJlc2lkZSBpdCkuCiAgZnVuY3Rpb24g
cGFja0luZm8oKSB7CiAgICBpZiAoIWpvYi5wYWNrIHx8ICFjb25maWcucGFja3NEaXIpIHJldHVy
biBudWxsOwogICAgdHJ5IHsKICAgICAgY29uc3QgaW5mbyA9IEpTT04ucGFyc2UoZnMucmVhZEZp
bGVTeW5jKHBhdGguam9pbihjb25maWcucGFja3NEaXIsIGAke2pvYi5wYWNrfS5qc29uYCksICd1
dGY4JykpOwogICAgICBjb25zdCBmaWxlID0gcGF0aC5qb2luKGNvbmZpZy5wYWNrc0RpciwgYCR7
am9iLnBhY2t9LnppcGApOwogICAgICBpZiAoIS9eW2EtZjAtOV17NjR9JC8udGVzdChTdHJpbmco
aW5mby5zaGEyNTYgfHwgJycpKSB8fCAhZnMuc3RhdFN5bmMoZmlsZSkuaXNGaWxlKCkpIHJldHVy
biBudWxsOwogICAgICByZXR1cm4geyBpZDogam9iLnBhY2ssIHNoYTI1NjogaW5mby5zaGEyNTYs
IGZpbGUgfTsKICAgIH0gY2F0Y2ggewogICAgICByZXR1cm4gbnVsbDsKICAgIH0KICB9CgogIGZ1
bmN0aW9uIGZpZ2h0ZXJPZihpZCkgewogICAgaWYgKCFGSUdIVEVSLnRlc3QoaWQgfHwgJycpIHx8
ICFqb2IuZmlnaHRlcnNbaWRdKSB0aHJvdyBuZXcgQW5zd2VyKDQwNCwgYEtob25nIGNvIG5oYW4g
dmF0ICR7U3RyaW5nKGlkKS5zbGljZSgwLCA0MCl9IHRyb25nIHZpZWMuYCk7CiAgICByZXR1cm4g
am9iLmZpZ2h0ZXJzW2lkXTsKICB9CgogIC8vIEEgbWFjaGluZSdzIHJlcXVlc3QgYWJvdXQgYSBm
aWdodGVyIGl0IGhvbGRzLgogIGZ1bmN0aW9uIGhlbGQoaWQsIHNsb3QpIHsKICAgIGNvbnN0IGZp
Z2h0ZXIgPSBmaWdodGVyT2YoaWQpOwogICAgaWYgKGZpZ2h0ZXIuc3RhdGUgIT09ICdkYW5nJyB8
fCBmaWdodGVyLm1heSAhPT0gc2xvdCkgewogICAgICB0aHJvdyBuZXcgQW5zd2VyKDQwOSwgYE5o
YW4gdmF0ICR7aWR9IGtob25nIGNvbiBnaWFvIGNobyAke3Nsb3R9IChkYSB0cmEgbGFpIGhhbmcg
ZG9pIG8gdHJhbmcgL2hvYz8pLmApOwogICAgfQogICAgcmV0dXJuIGZpZ2h0ZXI7CiAgfQoKICBm
dW5jdGlvbiBzbG90T2YocGFyYW1zKSB7CiAgICBjb25zdCBzbG90ID0gcGFyYW1zLmdldCgnbWF5
JykgfHwgJyc7CiAgICBpZiAoIVNMT1QudGVzdChzbG90KSkgdGhyb3cgbmV3IEFuc3dlcig0MDAs
ICdUaGlldSB0ZW4gbWF5IChtYXk9Li4uKS4nKTsKICAgIHJldHVybiBzbG90OwogIH0KCiAgYXN5
bmMgZnVuY3Rpb24gc2l6ZU9mKGRpcikgewogICAgbGV0IHRvdGFsID0gMDsKICAgIGxldCBuYW1l
cyA9IFtdOwogICAgdHJ5IHsgbmFtZXMgPSBhd2FpdCBmc3AucmVhZGRpcihkaXIpOyB9IGNhdGNo
IHsgcmV0dXJuIDA7IH0KICAgIGZvciAoY29uc3QgbmFtZSBvZiBuYW1lcykgewogICAgICB0cnkg
eyB0b3RhbCArPSAoYXdhaXQgZnNwLnN0YXQocGF0aC5qb2luKGRpciwgbmFtZSkpKS5zaXplOyB9
IGNhdGNoIHsgLyogZ29uZSAqLyB9CiAgICB9CiAgICByZXR1cm4gdG90YWw7CiAgfQoKICBhc3lu
YyBmdW5jdGlvbiByb3V0ZShyZXEsIHJlcywgcGFydHMsIHBhcmFtcykgewogICAgY29uc3QgW3do
YXQsIGlkLCBmaWxlXSA9IHBhcnRzOwogICAgY29uc3QgbWV0aG9kID0gcmVxLm1ldGhvZDsKICAg
IC8vIC0tLSB0aGUgcGFnZSdzIChBRE1JTl9LRVkpIC0tLQogICAgaWYgKHdoYXQgPT09ICd0cmFu
Zy10aGFpJyAmJiBwYXJ0cy5sZW5ndGggPT09IDEgJiYgbWV0aG9kID09PSAnR0VUJykgewogICAg
ICBhdXRob3JpemUocmVxLCBmYWxzZSk7CiAgICAgIGNvbnN0IGZpZ2h0ZXJzID0gam9iLm9yZGVy
Lm1hcCgob25lKSA9PiAoeyBpZDogb25lLCAuLi5qb2IuZmlnaHRlcnNbb25lXSB9KSk7CiAgICAg
IGxldCBieXRlcyA9IDA7CiAgICAgIGlmIChkaXJlY3RvcnkpIGZvciAoY29uc3Qgb25lIG9mIGpv
Yi5vcmRlcikgYnl0ZXMgKz0gYXdhaXQgc2l6ZU9mKGZvbGRlcihvbmUpKTsKICAgICAganNvbihy
ZXMsIDIwMCwgeyBrZXk6IGpvYi5rZXksIHBhY2s6IGpvYi5wYWNrLCBzZXR0aW5nczogam9iLnNl
dHRpbmdzLCBmaWdodGVycywgc3RvcmVkOiBCb29sZWFuKGRpcmVjdG9yeSksIGJ5dGVzIH0pOwog
ICAgICByZXR1cm47CiAgICB9CiAgICBpZiAod2hhdCA9PT0gJ2NhaS1kYXQnICYmIHBhcnRzLmxl
bmd0aCA9PT0gMSAmJiBtZXRob2QgPT09ICdQVVQnKSB7CiAgICAgIGF1dGhvcml6ZShyZXEsIGZh
bHNlKTsKICAgICAgY29uc3QgYm9keSA9IEpTT04ucGFyc2UoKGF3YWl0IHJlYWRCb2R5KHJlcSwg
VEVYVF9MSU1JVCkpLnRvU3RyaW5nKCd1dGY4JykgfHwgJ3t9Jyk7CiAgICAgIGlmIChib2R5LnBh
Y2sgIT09IHVuZGVmaW5lZCkgewogICAgICAgIGlmIChib2R5LnBhY2sgIT09ICcnICYmICFQQUNL
X0lELnRlc3QoU3RyaW5nKGJvZHkucGFjaykpKSB0aHJvdyBuZXcgQW5zd2VyKDQwMCwgJ01hIGJh
biBtb2Qga2hvbmcgaG9wIGxlLicpOwogICAgICAgIGpvYi5wYWNrID0gU3RyaW5nKGJvZHkucGFj
ayk7CiAgICAgIH0KICAgICAgaWYgKGJvZHkuc2V0dGluZ3MpIGpvYi5zZXR0aW5ncyA9IGNsZWFu
U2V0dGluZ3MoeyAuLi5qb2Iuc2V0dGluZ3MsIC4uLmJvZHkuc2V0dGluZ3MgfSk7CiAgICAgIGlm
ICgham9iLmtleSkgam9iLmtleSA9IGNyeXB0by5yYW5kb21CeXRlcygxNikudG9TdHJpbmcoJ2hl
eCcpOwogICAgICBzYXZlKCk7CiAgICAgIGpzb24ocmVzLCAyMDAsIHsgb2s6IHRydWUsIHBhY2s6
IGpvYi5wYWNrLCBzZXR0aW5nczogam9iLnNldHRpbmdzLCBrZXk6IGpvYi5rZXkgfSk7CiAgICAg
IHJldHVybjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAndGhlbScgJiYgcGFydHMubGVuZ3RoID09
PSAxICYmIG1ldGhvZCA9PT0gJ1BPU1QnKSB7CiAgICAgIGF1dGhvcml6ZShyZXEsIGZhbHNlKTsK
ICAgICAgY29uc3QgYm9keSA9IEpTT04ucGFyc2UoKGF3YWl0IHJlYWRCb2R5KHJlcSwgVEVYVF9M
SU1JVCkpLnRvU3RyaW5nKCd1dGY4JykgfHwgJ3t9Jyk7CiAgICAgIGNvbnN0IG5hbWVzID0gU3Ry
aW5nKGJvZHkuZmlnaHRlcnMgfHwgJycpLnNwbGl0KC9bXHMsO10rLykuZmlsdGVyKEJvb2xlYW4p
OwogICAgICBjb25zdCBiYWQgPSBuYW1lcy5maWx0ZXIoKG5hbWUpID0+ICFGSUdIVEVSLnRlc3Qo
bmFtZSkpOwogICAgICBpZiAoYmFkLmxlbmd0aCkgdGhyb3cgbmV3IEFuc3dlcig0MDAsIGBUZW4g
a2hvbmcgaG9wIGxlOiAke2JhZC5zbGljZSgwLCA1KS5qb2luKCcgJyl9YCk7CiAgICAgIGNvbnN0
IGFkZGVkID0gW107CiAgICAgIGNvbnN0IHNraXBwZWQgPSBbXTsgLy8gaW4gdGhlIGpvYiBiZWZv
cmU6IG5vdCBhZGRlZCBhZ2FpbiAoYSBuYW1lIHR3aWNlIGluIHRoZSBsaXN0IGlzIG9ubHkgYWRk
ZWQgb25jZSkKICAgICAgY29uc3QgYmVmb3JlID0gbmV3IFNldChqb2Iub3JkZXIpOwogICAgICBm
b3IgKGNvbnN0IG5hbWUgb2YgbmFtZXMpIHsKICAgICAgICBpZiAoam9iLmZpZ2h0ZXJzW25hbWVd
KSB7CiAgICAgICAgICBpZiAoYmVmb3JlLmhhcyhuYW1lKSAmJiAhc2tpcHBlZC5pbmNsdWRlcyhu
YW1lKSkgc2tpcHBlZC5wdXNoKG5hbWUpOwogICAgICAgICAgY29udGludWU7CiAgICAgICAgfQog
ICAgICAgIGlmIChqb2Iub3JkZXIubGVuZ3RoID49IE1BWF9GSUdIVEVSUykgdGhyb3cgbmV3IEFu
c3dlcig0MDAsIGBUb2kgZGEgJHtNQVhfRklHSFRFUlN9IG5oYW4gdmF0LmApOwogICAgICAgIGpv
Yi5vcmRlci5wdXNoKG5hbWUpOwogICAgICAgIGpvYi5maWdodGVyc1tuYW1lXSA9IGNsZWFuRmln
aHRlcih7fSk7CiAgICAgICAgYWRkZWQucHVzaChuYW1lKTsKICAgICAgfQogICAgICBpZiAoIWpv
Yi5rZXkpIGpvYi5rZXkgPSBjcnlwdG8ucmFuZG9tQnl0ZXMoMTYpLnRvU3RyaW5nKCdoZXgnKTsK
ICAgICAgc2F2ZSgpOwogICAgICBqc29uKHJlcywgMjAwLCB7IG9rOiB0cnVlLCBhZGRlZCwgc2tp
cHBlZCB9KTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKHdoYXQgPT09ICd0cmEtbGFpJyAm
JiBwYXJ0cy5sZW5ndGggPT09IDIgJiYgbWV0aG9kID09PSAnUE9TVCcpIHsKICAgICAgYXV0aG9y
aXplKHJlcSwgZmFsc2UpOwogICAgICBjb25zdCBmaWdodGVyID0gZmlnaHRlck9mKGlkKTsKICAg
ICAgT2JqZWN0LmFzc2lnbihmaWdodGVyLCBjbGVhbkZpZ2h0ZXIoeyB0ZW46IGZpZ2h0ZXIudGVu
IH0pKTsKICAgICAgc2F2ZSgpOwogICAgICAvLyBGcm9tIHRoZSBzdGFydCBvbiB3aGljaGV2ZXIg
bWFjaGluZSB0YWtlcyBpdDogd2hhdCBhbiBlYXJsaWVyIG9uZSBzZW50IGdvZXMuCiAgICAgIGlm
IChkaXJlY3RvcnkpIGF3YWl0IGZzcC5ybShmb2xkZXIoaWQpLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwg
Zm9yY2U6IHRydWUgfSk7CiAgICAgIGpzb24ocmVzLCAyMDAsIHsgb2s6IHRydWUgfSk7CiAgICAg
IHJldHVybjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAnbnYnICYmIHBhcnRzLmxlbmd0aCA9PT0g
MiAmJiBtZXRob2QgPT09ICdERUxFVEUnKSB7CiAgICAgIGF1dGhvcml6ZShyZXEsIGZhbHNlKTsK
ICAgICAgZmlnaHRlck9mKGlkKTsKICAgICAgZGVsZXRlIGpvYi5maWdodGVyc1tpZF07CiAgICAg
IGpvYi5vcmRlciA9IGpvYi5vcmRlci5maWx0ZXIoKG9uZSkgPT4gb25lICE9PSBpZCk7CiAgICAg
IHNhdmUoKTsKICAgICAgaWYgKGRpcmVjdG9yeSkgYXdhaXQgZnNwLnJtKGZvbGRlcihpZCksIHsg
cmVjdXJzaXZlOiB0cnVlLCBmb3JjZTogdHJ1ZSB9KTsKICAgICAganNvbihyZXMsIDIwMCwgeyBv
azogdHJ1ZSB9KTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKHdoYXQgPT09ICd2aWVjLW1v
aScgJiYgcGFydHMubGVuZ3RoID09PSAxICYmIG1ldGhvZCA9PT0gJ1BPU1QnKSB7CiAgICAgIGF1
dGhvcml6ZShyZXEsIGZhbHNlKTsKICAgICAgY29uc3QgcmVtb3ZlZCA9IGpvYi5vcmRlci5sZW5n
dGg7CiAgICAgIGpvYi5vcmRlciA9IFtdOwogICAgICBqb2IuZmlnaHRlcnMgPSB7fTsKICAgICAg
c2F2ZSgpOwogICAgICAvLyBBIG1hY2hpbmUgc3RpbGwgbGVhcm5pbmcgb25lIG9mIHRoZW0gaXMg
dG9sZCBpdCBpcyBub3QgdGhlIGpvYidzIGFueSBtb3JlIHdoZW4gaXQgc2VuZHMgaXRzIHJlc3Vs
dHMsIGFuZAogICAgICAvLyB0YWtlcyB0aGUgbmV4dCBmaWdodGVyLgogICAgICBpZiAoZGlyZWN0
b3J5KSBhd2FpdCBmc3Aucm0ocGF0aC5qb2luKGRpcmVjdG9yeSwgJ252JyksIHsgcmVjdXJzaXZl
OiB0cnVlLCBmb3JjZTogdHJ1ZSB9KTsKICAgICAgbG9nKGBob2M6IGEgbmV3IGpvYiAoJHtyZW1v
dmVkfSBmaWdodGVycyB0YWtlbiBvZmYpYCk7CiAgICAgIGpzb24ocmVzLCAyMDAsIHsgb2s6IHRy
dWUsIHJlbW92ZWQgfSk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAnZG9p
LW1hJyAmJiBwYXJ0cy5sZW5ndGggPT09IDEgJiYgbWV0aG9kID09PSAnUE9TVCcpIHsKICAgICAg
YXV0aG9yaXplKHJlcSwgZmFsc2UpOwogICAgICBqb2Iua2V5ID0gY3J5cHRvLnJhbmRvbUJ5dGVz
KDE2KS50b1N0cmluZygnaGV4Jyk7CiAgICAgIHNhdmUoKTsKICAgICAganNvbihyZXMsIDIwMCwg
eyBvazogdHJ1ZSwga2V5OiBqb2Iua2V5IH0pOwogICAgICByZXR1cm47CiAgICB9CiAgICAvLyAt
LS0gdGhlIG1hY2hpbmVzJyAoWC1Ib2MtS2V5KSAtLS0KICAgIGlmICh3aGF0ID09PSAndmllYycg
JiYgcGFydHMubGVuZ3RoID09PSAxICYmIG1ldGhvZCA9PT0gJ0dFVCcpIHsKICAgICAgYXV0aG9y
aXplKHJlcSwgdHJ1ZSk7CiAgICAgIGxpbmVzKHJlcywgMjAwLCBzZXR0aW5nc0xpbmVzKCkpOwog
ICAgICByZXR1cm47CiAgICB9CiAgICBpZiAod2hhdCA9PT0gJ2Jhbi1tb2QnICYmIHBhcnRzLmxl
bmd0aCA9PT0gMSAmJiAobWV0aG9kID09PSAnR0VUJyB8fCBtZXRob2QgPT09ICdIRUFEJykpIHsK
ICAgICAgYXV0aG9yaXplKHJlcSwgdHJ1ZSk7CiAgICAgIGNvbnN0IHBhY2sgPSBwYWNrSW5mbygp
OwogICAgICBpZiAoIXBhY2spIHRocm93IG5ldyBBbnN3ZXIoNDA0LCAnVmllYyBuYXkga2hvbmcg
ZHVuZyBiYW4gbW9kIGN1YSByZWxheTogbW9pIG1heSBkYXQgZmlsZSB6aXAgYmFuIG1vZCBjYW5o
IG1heS1jb24uYmF0LicpOwogICAgICBjb25zdCBzdGF0ID0gYXdhaXQgZnNwLnN0YXQocGFjay5m
aWxlKTsKICAgICAgcmVzLndyaXRlSGVhZCgyMDAsIHsgJ2NvbnRlbnQtdHlwZSc6ICdhcHBsaWNh
dGlvbi96aXAnLCAnY29udGVudC1sZW5ndGgnOiBTdHJpbmcoc3RhdC5zaXplKSwgJ2NhY2hlLWNv
bnRyb2wnOiAnbm8tc3RvcmUnIH0pOwogICAgICBpZiAobWV0aG9kID09PSAnSEVBRCcpIHsKICAg
ICAgICByZXMuZW5kKCk7CiAgICAgICAgcmV0dXJuOwogICAgICB9CiAgICAgIGNvbnN0IHN0cmVh
bSA9IGZzLmNyZWF0ZVJlYWRTdHJlYW0ocGFjay5maWxlKTsKICAgICAgc3RyZWFtLm9uKCdlcnJv
cicsICgpID0+IHJlcy5kZXN0cm95KCkpOwogICAgICBzdHJlYW0ucGlwZShyZXMpOwogICAgICBy
ZXR1cm47CiAgICB9CiAgICBpZiAod2hhdCA9PT0gJ25oYW4nICYmIHBhcnRzLmxlbmd0aCA9PT0g
MSAmJiBtZXRob2QgPT09ICdQT1NUJykgewogICAgICBhdXRob3JpemUocmVxLCB0cnVlKTsKICAg
ICAgY29uc3Qgc2xvdCA9IHNsb3RPZihwYXJhbXMpOwogICAgICBsZXQgaWQgPSBqb2Iub3JkZXIu
ZmluZCgob25lKSA9PiBqb2IuZmlnaHRlcnNbb25lXS5zdGF0ZSA9PT0gJ2RhbmcnICYmIGpvYi5m
aWdodGVyc1tvbmVdLm1heSA9PT0gc2xvdCk7CiAgICAgIGlmICghaWQpIHsKICAgICAgICBpZCA9
IGpvYi5vcmRlci5maW5kKChvbmUpID0+IGpvYi5maWdodGVyc1tvbmVdLnN0YXRlID09PSAnY2hv
Jyk7CiAgICAgICAgaWYgKCFpZCkgewogICAgICAgICAgbGluZXMocmVzLCAyMDAsIFsnSEVUPTEn
XSk7CiAgICAgICAgICByZXR1cm47CiAgICAgICAgfQogICAgICAgIGNvbnN0IGZpZ2h0ZXIgPSBq
b2IuZmlnaHRlcnNbaWRdOwogICAgICAgIE9iamVjdC5hc3NpZ24oZmlnaHRlciwgY2xlYW5GaWdo
dGVyKHsgdGVuOiBmaWdodGVyLnRlbiB9KSwgeyBzdGF0ZTogJ2RhbmcnLCBtYXk6IHNsb3QsIHNp
bmNlOiBub3coKSwgdXBkYXRlZDogbm93KCkgfSk7CiAgICAgICAgc2F2ZSgpOwogICAgICAgIGxv
ZyhgaG9jOiAke2lkfSAtPiAke3Nsb3R9YCk7CiAgICAgIH0KICAgICAgbGluZXMocmVzLCAyMDAs
IFtgTlY9JHtpZH1gLCAuLi5zZXR0aW5nc0xpbmVzKCldKTsKICAgICAgcmV0dXJuOwogICAgfQog
ICAgaWYgKHdoYXQgPT09ICdiYW8nICYmIHBhcnRzLmxlbmd0aCA9PT0gMiAmJiBtZXRob2QgPT09
ICdQT1NUJykgewogICAgICBhdXRob3JpemUocmVxLCB0cnVlKTsKICAgICAgY29uc3QgZmlnaHRl
ciA9IGhlbGQoaWQsIHNsb3RPZihwYXJhbXMpKTsKICAgICAgY29uc3QgdGV4dCA9IChhd2FpdCBy
ZWFkQm9keShyZXEsIFRFWFRfTElNSVQpKS50b1N0cmluZygndXRmOCcpOwogICAgICBjb25zdCBy
b3VuZCA9IE51bWJlcihwYXJhbXMuZ2V0KCd2b25nJykpOwogICAgICBpZiAoTnVtYmVyLmlzSW50
ZWdlcihyb3VuZCkgJiYgcm91bmQgPj0gMCkgZmlnaHRlci52b25nID0gcm91bmQ7CiAgICAgIGNv
bnN0IHNjb3JlID0gY2hlY2tTY29yZSh0ZXh0KTsKICAgICAgaWYgKHNjb3JlICE9PSBudWxsKSBm
aWdodGVyLmtpZW0gPSBzY29yZTsKICAgICAgZmlnaHRlci51cGRhdGVkID0gbm93KCk7CiAgICAg
IHNhdmUoKTsKICAgICAgbGluZXMocmVzLCAyMDAsIFsnT0s9MSddKTsKICAgICAgcmV0dXJuOwog
ICAgfQogICAgaWYgKHdoYXQgPT09ICdub3AnICYmIHBhcnRzLmxlbmd0aCA9PT0gMyAmJiBtZXRo
b2QgPT09ICdQVVQnKSB7CiAgICAgIGF1dGhvcml6ZShyZXEsIHRydWUpOwogICAgICBoZWxkKGlk
LCBzbG90T2YocGFyYW1zKSk7CiAgICAgIGlmICghUkVTVUxULnRlc3QoZmlsZSB8fCAnJykpIHRo
cm93IG5ldyBBbnN3ZXIoNDAwLCBgS2hvbmcgbmhhbiBmaWxlICR7U3RyaW5nKGZpbGUpLnNsaWNl
KDAsIDYwKX0uYCk7CiAgICAgIGlmICghZGlyZWN0b3J5KSB0aHJvdyBuZXcgQW5zd2VyKDUwMywg
J1JlbGF5IG5heSBraG9uZyBnaXUgZmlsZSAoY2h1YSBkYXQgUEFDS1NfRElSIGhheSBIT0NfRElS
KS4nKTsKICAgICAgY29uc3QgYm9keSA9IGF3YWl0IHJlYWRCb2R5KHJlcSwgRklMRV9MSU1JVCk7
CiAgICAgIGNvbnN0IGRpciA9IGZvbGRlcihpZCk7CiAgICAgIGF3YWl0IGZzcC5ta2RpcihkaXIs
IHsgcmVjdXJzaXZlOiB0cnVlIH0pOwogICAgICBsZXQgZXhpc3RpbmcgPSAwOwogICAgICB0cnkg
eyBleGlzdGluZyA9IChhd2FpdCBmc3Auc3RhdChwYXRoLmpvaW4oZGlyLCBmaWxlKSkpLnNpemU7
IH0gY2F0Y2ggeyAvKiBuZXcgKi8gfQogICAgICBpZiAoKGF3YWl0IHNpemVPZihkaXIpKSAtIGV4
aXN0aW5nICsgYm9keS5sZW5ndGggPiBGSUdIVEVSX0xJTUlUKSB0aHJvdyBuZXcgQW5zd2VyKDQx
MywgJ1F1YSBuaGlldSBmaWxlIGNobyBtb3QgbmhhbiB2YXQuJyk7CiAgICAgIGNvbnN0IHRlbXBv
cmFyeSA9IHBhdGguam9pbihkaXIsIGAuJHtmaWxlfS50bXBgKTsKICAgICAgYXdhaXQgZnNwLndy
aXRlRmlsZSh0ZW1wb3JhcnksIGJvZHkpOwogICAgICBhd2FpdCBmc3AucmVuYW1lKHRlbXBvcmFy
eSwgcGF0aC5qb2luKGRpciwgZmlsZSkpOwogICAgICBsaW5lcyhyZXMsIDIwMCwgWydPSz0xJ10p
OwogICAgICByZXR1cm47CiAgICB9CiAgICBpZiAod2hhdCA9PT0gJ3hvbmcnICYmIHBhcnRzLmxl
bmd0aCA9PT0gMiAmJiBtZXRob2QgPT09ICdQT1NUJykgewogICAgICBhdXRob3JpemUocmVxLCB0
cnVlKTsKICAgICAgY29uc3Qgc2xvdCA9IHNsb3RPZihwYXJhbXMpOwogICAgICBjb25zdCBmaWdo
dGVyID0gaGVsZChpZCwgc2xvdCk7CiAgICAgIGNvbnN0IGRpciA9IGZvbGRlcihpZCk7CiAgICAg
IGxldCBhY2NvdW50OwogICAgICB0cnkgeyBhY2NvdW50ID0gYXdhaXQgZnNwLnJlYWRGaWxlKHBh
dGguam9pbihkaXIsICd0b20tdGF0LnR4dCcpLCAndXRmOCcpOyB9IGNhdGNoIHsKICAgICAgICB0
aHJvdyBuZXcgQW5zd2VyKDQwMCwgJ0NodWEgZ3VpIHRvbS10YXQudHh0LicpOwogICAgICB9CiAg
ICAgIGNvbnN0IG5hbWUgPSBhY2NvdW50Lm1hdGNoKC9uaGFuIHZhdCAoLis/KSBcKGlkICgtP1xk
KylcKS8pOwogICAgICBmaWdodGVyLnRlbiA9IG5hbWUgPyBuYW1lWzFdLnNsaWNlKDAsIDYwKSA6
IGZpZ2h0ZXIudGVuOwogICAgICBmaWdodGVyLmNob24gPSAwOwogICAgICBmaWdodGVyLmRpZW0g
PSBudWxsOwogICAgICAvLyBUaGUgcm91bmRzIGxlYXJuZWQgYW5kIHdoZXRoZXIgaXQgc3RvcHBl
ZCBlYXJseTogdGhlIGxhc3QgS0VUIFRIVUMgbGluZSAocGFja2FnZSA5Nzsgbm9uZSBiZWZvcmUp
LgogICAgICBjb25zdCBlbmRzID0gWy4uLmFjY291bnQubWF0Y2hBbGwoL15LRVQgVEhVQzogKFxk
Kykgdm9uZyggLSBkdW5nIHNvbSk/L2dtKV07CiAgICAgIGNvbnN0IGVuZCA9IGVuZHMubGVuZ3Ro
ID8gZW5kc1tlbmRzLmxlbmd0aCAtIDFdIDogbnVsbDsKICAgICAgZmlnaHRlci5jdW9pID0gZW5k
ID8gTnVtYmVyKGVuZFsxXSkgOiAwOwogICAgICBmaWdodGVyLmR1bmcgPSBCb29sZWFuKGVuZCAm
JiBlbmRbMl0pOwogICAgICB0cnkgewogICAgICAgIGNvbnN0IFtyb3VuZCwgdGVudGhzXSA9IChh
d2FpdCBmc3AucmVhZEZpbGUocGF0aC5qb2luKGRpciwgJ3hhYy1uaGFuLnR4dCcpLCAndXRmOCcp
KS50cmltKCkuc3BsaXQoL1xzKy8pLm1hcChOdW1iZXIpOwogICAgICAgIGlmIChOdW1iZXIuaXNJ
bnRlZ2VyKHJvdW5kKSAmJiBOdW1iZXIuaXNGaW5pdGUodGVudGhzKSkgewogICAgICAgICAgZmln
aHRlci5jaG9uID0gcm91bmQ7CiAgICAgICAgICBmaWdodGVyLmRpZW0gPSB0ZW50aHMgLyAxMDsK
ICAgICAgICB9CiAgICAgIH0gY2F0Y2ggeyAvKiBub3QgY29uZmlybWVkICovIH0KICAgICAgZmln
aHRlci5maWxlcyA9IChhd2FpdCBmc3AucmVhZGRpcihkaXIpKS5maWx0ZXIoKG9uZSkgPT4gUkVT
VUxULnRlc3Qob25lKSkuc29ydCgpOwogICAgICBPYmplY3QuYXNzaWduKGZpZ2h0ZXIsIHsgc3Rh
dGU6ICd4b25nJywgeG9uZzogbm93KCksIHVwZGF0ZWQ6IG5vdygpLCBsb2k6ICcnIH0pOwogICAg
ICBzYXZlKCk7CiAgICAgIGxvZyhgaG9jOiAke2lkfSBkb25lIG9uICR7c2xvdH1gKTsKICAgICAg
bGluZXMocmVzLCAyMDAsIFsnT0s9MSddKTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKHdo
YXQgPT09ICdsb2knICYmIHBhcnRzLmxlbmd0aCA9PT0gMiAmJiBtZXRob2QgPT09ICdQT1NUJykg
ewogICAgICBhdXRob3JpemUocmVxLCB0cnVlKTsKICAgICAgY29uc3QgZmlnaHRlciA9IGhlbGQo
aWQsIHNsb3RPZihwYXJhbXMpKTsKICAgICAgY29uc3QgdGV4dCA9IChhd2FpdCByZWFkQm9keShy
ZXEsIFRFWFRfTElNSVQpKS50b1N0cmluZygndXRmOCcpOwogICAgICBPYmplY3QuYXNzaWduKGZp
Z2h0ZXIsIHsgc3RhdGU6ICdsb2knLCBsb2k6IHRleHQuc2xpY2UoLTIwMDApLCB1cGRhdGVkOiBu
b3coKSB9KTsKICAgICAgc2F2ZSgpOwogICAgICBsb2coYGhvYzogJHtpZH0gZmFpbGVkIG9uICR7
ZmlnaHRlci5tYXl9YCk7CiAgICAgIGxpbmVzKHJlcywgMjAwLCBbJ09LPTEnXSk7CiAgICAgIHJl
dHVybjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAndHJhJyAmJiBwYXJ0cy5sZW5ndGggPT09IDIg
JiYgbWV0aG9kID09PSAnUE9TVCcpIHsKICAgICAgYXV0aG9yaXplKHJlcSwgdHJ1ZSk7CiAgICAg
IGNvbnN0IHNsb3QgPSBzbG90T2YocGFyYW1zKTsKICAgICAgY29uc3QgZmlnaHRlciA9IGhlbGQo
aWQsIHNsb3QpOwogICAgICBPYmplY3QuYXNzaWduKGZpZ2h0ZXIsIGNsZWFuRmlnaHRlcih7IHRl
bjogZmlnaHRlci50ZW4gfSkpOwogICAgICBzYXZlKCk7CiAgICAgIGlmIChkaXJlY3RvcnkpIGF3
YWl0IGZzcC5ybShmb2xkZXIoaWQpLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwgZm9yY2U6IHRydWUgfSk7
CiAgICAgIGxvZyhgaG9jOiAke2lkfSBnaXZlbiBiYWNrIGJ5ICR7c2xvdH1gKTsKICAgICAgbGlu
ZXMocmVzLCAyMDAsIFsnT0s9MSddKTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKHdoYXQg
PT09ICdrZXQtcXVhJyAmJiBwYXJ0cy5sZW5ndGggPT09IDEgJiYgbWV0aG9kID09PSAnR0VUJykg
ewogICAgICBhdXRob3JpemUocmVxLCB0cnVlKTsKICAgICAgbGluZXMocmVzLCAyMDAsIGpvYi5v
cmRlci5maWx0ZXIoKG9uZSkgPT4gam9iLmZpZ2h0ZXJzW29uZV0uc3RhdGUgPT09ICd4b25nJyAm
JiBqb2IuZmlnaHRlcnNbb25lXS5maWxlcy5sZW5ndGgpCiAgICAgICAgLm1hcCgob25lKSA9PiBb
b25lLCAuLi5qb2IuZmlnaHRlcnNbb25lXS5maWxlc10uam9pbignICcpKSk7CiAgICAgIHJldHVy
bjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAndGVwJyAmJiBwYXJ0cy5sZW5ndGggPT09IDMgJiYg
bWV0aG9kID09PSAnR0VUJykgewogICAgICBhdXRob3JpemUocmVxLCB0cnVlKTsKICAgICAgZmln
aHRlck9mKGlkKTsKICAgICAgaWYgKCFSRVNVTFQudGVzdChmaWxlIHx8ICcnKSB8fCAhZGlyZWN0
b3J5KSB0aHJvdyBuZXcgQW5zd2VyKDQwNCwgJ0tob25nIGNvIGZpbGUgbmF5LicpOwogICAgICBs
ZXQgYm9keTsKICAgICAgdHJ5IHsgYm9keSA9IGF3YWl0IGZzcC5yZWFkRmlsZShwYXRoLmpvaW4o
Zm9sZGVyKGlkKSwgZmlsZSkpOyB9IGNhdGNoIHsgdGhyb3cgbmV3IEFuc3dlcig0MDQsICdLaG9u
ZyBjbyBmaWxlIG5heS4nKTsgfQogICAgICByZXMud3JpdGVIZWFkKDIwMCwgeyAnY29udGVudC10
eXBlJzogJ3RleHQvcGxhaW47IGNoYXJzZXQ9dXRmLTgnLCAnY29udGVudC1sZW5ndGgnOiBTdHJp
bmcoYm9keS5sZW5ndGgpLCAnY2FjaGUtY29udHJvbCc6ICduby1zdG9yZScgfSk7CiAgICAgIHJl
cy5lbmQoYm9keSk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIHRocm93IG5ldyBBbnN3ZXIoNDA0
LCAnS2hvbmcgY28geWV1IGNhdSBuYXkuJyk7CiAgfQoKICAvLyBSZXR1cm5zIHRydWUgd2hlbiB0
aGUgcmVxdWVzdCB3YXMgdGhlIGpvYidzIGFuZCBoYXMgYmVlbiBhbnN3ZXJlZCAob3IgaXMgYmVp
bmcgYW5zd2VyZWQpLgogIGZ1bmN0aW9uIGhhbmRsZShyZXEsIHJlcywgcGF0aG5hbWUpIHsKICAg
IGlmIChwYXRobmFtZSA9PT0gJy9ob2MnIHx8IHBhdGhuYW1lID09PSAnL2hvYy8nKSB7CiAgICAg
IHJlcy53cml0ZUhlYWQoMjAwLCB7ICdjb250ZW50LXR5cGUnOiAndGV4dC9odG1sOyBjaGFyc2V0
PXV0Zi04JywgJ2NhY2hlLWNvbnRyb2wnOiAnbm8tc3RvcmUnLAogICAgICAgICd4LWZyYW1lLW9w
dGlvbnMnOiAnREVOWScsICdyZWZlcnJlci1wb2xpY3knOiAnbm8tcmVmZXJyZXInIH0pOwogICAg
ICByZXMuZW5kKFBBR0UpOwogICAgICByZXR1cm4gdHJ1ZTsKICAgIH0KICAgIGlmICghcGF0aG5h
bWUuc3RhcnRzV2l0aCgnL2hvYy9hcGkvJykpIHJldHVybiBmYWxzZTsKICAgIGNvbnN0IHBhcmFt
cyA9IG5ldyBVUkwocmVxLnVybCwgJ2h0dHA6Ly9yZWxheS5pbnZhbGlkJykuc2VhcmNoUGFyYW1z
OwogICAgY29uc3QgcGFydHMgPSBwYXRobmFtZS5zbGljZSgnL2hvYy9hcGkvJy5sZW5ndGgpLnNw
bGl0KCcvJykubWFwKChwYXJ0KSA9PiB7CiAgICAgIHRyeSB7IHJldHVybiBkZWNvZGVVUklDb21w
b25lbnQocGFydCk7IH0gY2F0Y2ggeyByZXR1cm4gJ1x1MDAwMCc7IH0KICAgIH0pOwogICAgcm91
dGUocmVxLCByZXMsIHBhcnRzLCBwYXJhbXMpLmNhdGNoKChlcnJvcikgPT4gewogICAgICBjb25z
dCBzdGF0dXMgPSBlcnJvciBpbnN0YW5jZW9mIEFuc3dlciA/IGVycm9yLnN0YXR1cyA6IChlcnJv
ciBpbnN0YW5jZW9mIFN5bnRheEVycm9yID8gNDAwIDogNTAwKTsKICAgICAgaWYgKHN0YXR1cyA9
PT0gNTAwKSBsb2coJ2hvYzonLCBlcnJvciAmJiBlcnJvci5zdGFjayA/IGVycm9yLnN0YWNrIDog
ZXJyb3IpOwogICAgICBpZiAocmVzLmhlYWRlcnNTZW50KSB7CiAgICAgICAgcmVzLmRlc3Ryb3ko
KTsKICAgICAgICByZXR1cm47CiAgICAgIH0KICAgICAgY29uc3QgbWVzc2FnZSA9IGVycm9yIGlu
c3RhbmNlb2YgQW5zd2VyID8gZXJyb3IubWVzc2FnZSA6IChzdGF0dXMgPT09IDQwMCA/ICdZZXUg
Y2F1IGhvbmcuJyA6ICdMb2kgdHJlbiByZWxheS4nKTsKICAgICAgaWYgKHBhdGhuYW1lLnN0YXJ0
c1dpdGgoJy9ob2MvYXBpL3RyYW5nLXRoYWknKSB8fCBwYXRobmFtZS5zdGFydHNXaXRoKCcvaG9j
L2FwaS9jYWktZGF0JykgfHwgcGF0aG5hbWUuc3RhcnRzV2l0aCgnL2hvYy9hcGkvdGhlbScpCiAg
ICAgICAgfHwgcGF0aG5hbWUuc3RhcnRzV2l0aCgnL2hvYy9hcGkvdHJhLWxhaScpIHx8IHBhdGhu
YW1lLnN0YXJ0c1dpdGgoJy9ob2MvYXBpL252JykgfHwgcGF0aG5hbWUuc3RhcnRzV2l0aCgnL2hv
Yy9hcGkvZG9pLW1hJykKICAgICAgICB8fCBwYXRobmFtZS5zdGFydHNXaXRoKCcvaG9jL2FwaS92
aWVjLW1vaScpKSB7CiAgICAgICAganNvbihyZXMsIHN0YXR1cywgeyBlcnJvcjogbWVzc2FnZSB9
KTsKICAgICAgfSBlbHNlIHsKICAgICAgICBsaW5lcyhyZXMsIHN0YXR1cywgW2BMT0k9JHttZXNz
YWdlfWBdKTsKICAgICAgfQogICAgfSk7CiAgICByZXR1cm4gdHJ1ZTsKICB9CgogIHJldHVybiB7
CiAgICBoYW5kbGUsCiAgICBjbGVhbnVwOiAoKSA9PiB7CiAgICAgIGNvbnN0IHRpbWUgPSBEYXRl
Lm5vdygpOwogICAgICBmb3IgKGNvbnN0IFthZGRyZXNzLCBlbnRyeV0gb2YgZmFpbHVyZXMpIGlm
IChlbnRyeS51bnRpbCA8PSB0aW1lKSBmYWlsdXJlcy5kZWxldGUoYWRkcmVzcyk7CiAgICB9LAog
ICAgc3RhdGU6ICgpID0+IGpvYiwKICB9Owp9CgovLyBUaGUgcGFnZSBhdCAvaG9jIChWaWV0bmFt
ZXNlOiB0aGUgcmVsYXkncyBvd25lciByZWFkcyBpdCkuIFRoZSBhZG1pbiBrZXkgaXMgdGhlIG9u
ZSAvYWRtaW4gcmVtZW1iZXJzLgpjb25zdCBQQUdFID0gYDwhZG9jdHlwZSBodG1sPgo8aHRtbCBs
YW5nPSJ2aSI+PGhlYWQ+PG1ldGEgY2hhcnNldD0idXRmLTgiPjxtZXRhIG5hbWU9InZpZXdwb3J0
IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lkdGgsIGluaXRpYWwtc2NhbGU9MSI+Cjx0aXRsZT5P
cGVuTEYyIHJlbGF5OiBo4buNYyB0xINuZyBjxrDhu51uZyBuaGnhu4F1IG3DoXk8L3RpdGxlPgo8
c3R5bGU+CiAgYm9keSB7IG1hcmdpbjogMDsgcGFkZGluZzogMS41cmVtOyBiYWNrZ3JvdW5kOiAj
MTExODI3OyBjb2xvcjogI2YzZjRmNjsgZm9udDogMTZweC8xLjUgc3lzdGVtLXVpLCBzYW5zLXNl
cmlmOyB9CiAgbWFpbiB7IG1heC13aWR0aDogOTAwcHg7IG1hcmdpbjogYXV0bzsgfQogIGgxIHsg
Zm9udC1zaXplOiAxLjVyZW07IG1hcmdpbjogMCAwIC4yNXJlbTsgfQogIGgyIHsgZm9udC1zaXpl
OiAxLjE1cmVtOyBtYXJnaW46IDAgMCAuNXJlbTsgfQogIC5jYXJkIHsgYmFja2dyb3VuZDogIzFm
MjkzNzsgYm9yZGVyOiAxcHggc29saWQgIzM3NDE1MTsgYm9yZGVyLXJhZGl1czogMTJweDsgcGFk
ZGluZzogMXJlbSAxLjJyZW07IG1hcmdpbjogMXJlbSAwOyB9CiAgbGFiZWwgeyBkaXNwbGF5OiBi
bG9jazsgbWFyZ2luOiAuNnJlbSAwIC4ycmVtOyBmb250LXdlaWdodDogNjAwOyB9CiAgaW5wdXRb
dHlwZT10ZXh0XSwgaW5wdXRbdHlwZT1wYXNzd29yZF0sIGlucHV0W3R5cGU9bnVtYmVyXSwgc2Vs
ZWN0LCB0ZXh0YXJlYSB7IHdpZHRoOiAxMDAlOyBib3gtc2l6aW5nOiBib3JkZXItYm94OyBwYWRk
aW5nOiAuNXJlbSAuNnJlbTsKICAgIGZvbnQ6IGluaGVyaXQ7IGJvcmRlci1yYWRpdXM6IDhweDsg
Ym9yZGVyOiAxcHggc29saWQgIzRiNTU2MzsgYmFja2dyb3VuZDogIzBiMTIyMDsgY29sb3I6IGlu
aGVyaXQ7IH0KICAuZ3JpZCB7IGRpc3BsYXk6IGdyaWQ7IGdyaWQtdGVtcGxhdGUtY29sdW1uczog
cmVwZWF0KGF1dG8tZml0LCBtaW5tYXgoMTUwcHgsIDFmcikpOyBnYXA6IDAgLjhyZW07IH0KICBi
dXR0b24geyBwYWRkaW5nOiAuNTVyZW0gMS4xcmVtOyBmb250OiBpbmhlcml0OyBib3JkZXItcmFk
aXVzOiA4cHg7IGJvcmRlcjogMDsgY3Vyc29yOiBwb2ludGVyOyBiYWNrZ3JvdW5kOiAjZjU5ZTBi
OyBjb2xvcjogIzFmMTMwMDsgZm9udC13ZWlnaHQ6IDcwMDsgfQogIGJ1dHRvbi5zZWNvbmRhcnkg
eyBiYWNrZ3JvdW5kOiAjMzc0MTUxOyBjb2xvcjogI2YzZjRmNjsgZm9udC13ZWlnaHQ6IDUwMDsg
fQogIGJ1dHRvbi5zbWFsbCB7IHBhZGRpbmc6IC4ycmVtIC42cmVtOyBmb250LXNpemU6IC44NXJl
bTsgfQogIC5ub3RlIHsgY29sb3I6ICM5Y2EzYWY7IGZvbnQtc2l6ZTogLjlyZW07IH0KICAub2sg
eyBjb2xvcjogIzZlZTdiNzsgfSAuYmFkIHsgY29sb3I6ICNmY2E1YTU7IH0gLnJ1biB7IGNvbG9y
OiAjZmNkMzRkOyB9CiAgdGFibGUgeyB3aWR0aDogMTAwJTsgYm9yZGVyLWNvbGxhcHNlOiBjb2xs
YXBzZTsgfSB0ZCwgdGggeyB0ZXh0LWFsaWduOiBsZWZ0OyBwYWRkaW5nOiAuNHJlbSAuM3JlbTsg
Ym9yZGVyLWJvdHRvbTogMXB4IHNvbGlkICMzNzQxNTE7IHZlcnRpY2FsLWFsaWduOiB0b3A7IH0K
ICBjb2RlIHsgYmFja2dyb3VuZDogIzBiMTIyMDsgcGFkZGluZzogLjA1cmVtIC4zcmVtOyBib3Jk
ZXItcmFkaXVzOiA0cHg7IHdvcmQtYnJlYWs6IGJyZWFrLWFsbDsgfQogIC53cmFwIHsgb3ZlcmZs
b3cteDogYXV0bzsgfQo8L3N0eWxlPjwvaGVhZD4KPGJvZHk+PG1haW4+CiAgPGgxPkjhu41jIHTE
g25nIGPGsOG7nW5nIHRyw6puIG5oaeG7gXUgbcOheTwvaDE+CiAgPHAgY2xhc3M9Im5vdGUiPlJl
bGF5IGdp4buvIGRhbmggc8OhY2ggbmjDom4gduG6rXQgY+G6p24gaOG7jWMgdsOgIGNoaWEgY2hv
IGPDoWMgbcOheSBjb24gKGZpbGUgPGNvZGU+bWF5LWNvbi5iYXQ8L2NvZGU+IGPhu6dhIGLhu5kg
WE9JKTogbeG7l2kgbcOheQogICAgaOG7jWMgdsOgaSBuaMOibiB24bqtdCBt4buZdCBsw7pjIGLh
urFuZyA8Y29kZT5ob2MtdGFuZy1jdW9uZy5iYXQ8L2NvZGU+LCB4b25nIHRow6wgZ+G7rWkga+G6
v3QgcXXhuqMgbMOqbiDEkcOieSBy4buTaSBs4bqleSBuaMOibiB24bqtdCB0aeG6v3AgdGhlby4g
UmVsYXkKICAgIGtow7RuZyBo4buNYyBnw6wsIGNo4buJIGNodXnhu4NuIGPDoWMgZmlsZSBuaOG7
jy4gVHLDqm4gbcOheSBjaMOtbmgsIDxjb2RlPmR1YS1iby1uYW8tdmFvLW1vZC5iYXQ8L2NvZGU+
IHThuqNpIGvhur90IHF14bqjIHbhu4EgcuG7k2kgxJHGsGEgYuG7mSBuw6NvIHbDoG8gYuG6o24g
bW9kLjwvcD4KICA8ZGl2IGNsYXNzPSJjYXJkIj4KICAgIDxsYWJlbCBmb3I9ImtleSI+TcOjIHF1
4bqjbiB0cuG7iyAoQURNSU5fS0VZKTwvbGFiZWw+CiAgICA8aW5wdXQgaWQ9ImtleSIgdHlwZT0i
cGFzc3dvcmQiIGF1dG9jb21wbGV0ZT0iY3VycmVudC1wYXNzd29yZCIgcGxhY2Vob2xkZXI9Imlu
IHJhIGtoaSBjaOG6oXkgaW5zdGFsbC12cHMuc2giPgogICAgPHA+PGJ1dHRvbiBpZD0ibG9hZCIg
Y2xhc3M9InNlY29uZGFyeSI+WGVtIHZp4buHYzwvYnV0dG9uPjwvcD4KICAgIDxwIGlkPSJzdGF0
dXMiIHJvbGU9InN0YXR1cyIgY2xhc3M9Im5vdGUiPjwvcD4KICA8L2Rpdj4KICA8ZGl2IGNsYXNz
PSJjYXJkIiBpZD0ic2V0dXAiIGhpZGRlbj4KICAgIDxoMj5WaeG7h2M8L2gyPgogICAgPGxhYmVs
IGZvcj0icGFjayI+QuG6o24gbW9kIGPDoWMgbcOheSBjb24gaOG7jWMgdHLDqm48L2xhYmVsPgog
ICAgPHNlbGVjdCBpZD0icGFjayI+PG9wdGlvbiB2YWx1ZT0iIj5N4buXaSBtw6F5IHThu7EgY8Oz
IGZpbGUgemlwIGLhuqNuIG1vZCAoxJHhurd0IGPhuqFuaCBtYXktY29uLmJhdCk8L29wdGlvbj48
L3NlbGVjdD4KICAgIDxwIGNsYXNzPSJub3RlIj5DaOG7jW4gbeG7mXQgYuG6o24gbW9kIMSRw6Mg
dOG6o2kgbMOqbiDhu58gdHJhbmcgPGEgaHJlZj0iYWRtaW4iIGlkPSJhZG1pbmxpbmsiIHN0eWxl
PSJjb2xvcjojOTNjNWZkIj4vYWRtaW48L2E+IHRow6wgbcOheSBjb24gdOG7sSB04bqjaSB24buB
CiAgICAgICht4buZdCBs4bqnbikuIEjDo3kgY2jhu41uIMSRw7puZyBi4bqjbiBtb2QgZMO5bmcg
xJHhu4MgY2jGoWksIGPDsyBi4buZIG5o4bubIHbDoCBi4buZIHPhu5EgWE9JICg8Y29kZT4mbHQ7
dMOqbiZndDsteG9pLnppcDwvY29kZT4pLjwvcD4KICAgIDxkaXYgY2xhc3M9ImdyaWQiPgogICAg
ICA8ZGl2PjxsYWJlbCBmb3I9IlZPTkciPlPhu5EgdsOybmcgKFZPTkcpPC9sYWJlbD48aW5wdXQg
aWQ9IlZPTkciIHR5cGU9Im51bWJlciIgbWluPSIxIj48L2Rpdj4KICAgICAgPGRpdj48bGFiZWwg
Zm9yPSJUUkFOIj5UcuG6rW4gbeG7l2kgdGnhur9uIHRyw6xuaCAoVFJBTik8L2xhYmVsPjxpbnB1
dCBpZD0iVFJBTiIgdHlwZT0ibnVtYmVyIiBtaW49IjEiPjwvZGl2PgogICAgICA8ZGl2PjxsYWJl
bCBmb3I9Ik1PSV9OViI+VGnhur9uIHRyw6xuaCBt4buXaSBuaMOibiB24bqtdDwvbGFiZWw+PGlu
cHV0IGlkPSJNT0lfTlYiIHR5cGU9Im51bWJlciIgbWluPSIxIj48L2Rpdj4KICAgICAgPGRpdj48
bGFiZWwgZm9yPSJLSUVNX1RSQV9NT0kiPktp4buDbSB0cmEgbeG7l2kgKHbDsm5nKTwvbGFiZWw+
PGlucHV0IGlkPSJLSUVNX1RSQV9NT0kiIHR5cGU9Im51bWJlciIgbWluPSIwIj48L2Rpdj4KICAg
ICAgPGRpdj48bGFiZWwgZm9yPSJUUkFOX0tJRU1fVFJBIj5UcuG6rW4ga2nhu4NtIHRyYTwvbGFi
ZWw+PGlucHV0IGlkPSJUUkFOX0tJRU1fVFJBIiB0eXBlPSJudW1iZXIiIG1pbj0iMSI+PC9kaXY+
CiAgICAgIDxkaXY+PGxhYmVsIGZvcj0iVFJBTl9YQUNfTkhBTiI+VHLhuq1uIHjDoWMgbmjhuq1u
PC9sYWJlbD48aW5wdXQgaWQ9IlRSQU5fWEFDX05IQU4iIHR5cGU9Im51bWJlciIgbWluPSIwIj48
L2Rpdj4KICAgICAgPGRpdj48bGFiZWwgZm9yPSJEVU5HX1NPTSI+ROG7q25nIHPhu5ttIHNhdSAo
dsOybmcpPC9sYWJlbD48aW5wdXQgaWQ9IkRVTkdfU09NIiB0eXBlPSJudW1iZXIiIG1pbj0iMCI+
PC9kaXY+CiAgICAgIDxkaXY+PGxhYmVsIGZvcj0iRE9JX1RIVSI+xJDhu5FpIHRo4bunPC9sYWJl
bD48c2VsZWN0IGlkPSJET0lfVEhVIj48b3B0aW9uIHZhbHVlPSIwIj5YT0kga2jDtG5nIGLhu5kg
bsOjbzwvb3B0aW9uPgogICAgICAgIDxvcHRpb24gdmFsdWU9IjEiPkFJIHJpw6puZyBj4bunYSBi
4bqjbiBtb2QgKG5oxrAgQUkgY+G7p2EgU2F1Y2UpPC9vcHRpb24+PC9zZWxlY3Q+PC9kaXY+CiAg
ICA8L2Rpdj4KICAgIDxwIGNsYXNzPSJub3RlIj5N4buXaSBtw6F5IGNvbiBo4buNYyBjw7luZyBs
w7pjIChz4buRIGx14buTbmcgQ1BVIMO3IHRp4bq/biB0csOsbmggbeG7l2kgbmjDom4gduG6rXQp
IG5ow6JuIHbhuq10OiBtw6F5IDEwMCBsdeG7k25nIHbhu5tpIDMzIGzDoCAzIG5ow6JuIHbhuq10
LjwvcD4KICAgIDxwIGNsYXNzPSJub3RlIj5E4burbmcgc+G7m206IG5ow6JuIHbhuq10IG7DoG8g
cXVhIG5n4bqnbiDhuqV5IHbDsm5nIG3DoCDEkWnhu4NtIGtp4buDbSB0cmEga2jDtG5nIGNhbyB0
aMOqbSAoxJHDoyB04bubaSBnaeG7m2kgaOG6oW4pIHRow6wgdGjDtGkgaOG7jWMsIG3DoXkKICAg
ICAgY29uIGzhuqV5IG5nYXkgbmjDom4gduG6rXQga+G6vzsgbmjDom4gduG6rXQgY8OybiBsw6pu
IHRow6wgaOG7jWMgdOG7m2kgU+G7kSB2w7JuZyDigJQgbsOqbiDEkeG6t3QgU+G7kSB2w7JuZyBj
YW8gKHbDrSBk4bulIDE1MDApLiAwID0ga2jDtG5nIGThu6tuZyBz4bubbS4KICAgICAgQ+G6p24g
a2nhu4NtIHRyYSAoS2nhu4NtIHRyYSBt4buXaSB0csOqbiAwKTsgw610IHRp4bq/biB0csOsbmgg
dGjDrCB0xINuZyBUcuG6rW4ga2nhu4NtIHRyYSAobeG7l2kgbOG6p24ga2nhu4NtIHRyYSBuw6pu
IGPDsyB04burIDMwMCB0cuG6rW46CiAgICAgIHRp4bq/biB0csOsbmggw5cgdHLhuq1uIGtp4buD
bSB0cmEpLjwvcD4KICAgIDxwIGNsYXNzPSJub3RlIj7EkOG7kWkgdGjhu6c6ICJBSSByacOqbmcg
Y+G7p2EgYuG6o24gbW9kIiDigJQgxJHhu5FpIHRo4bunIG7DoG8gY8OzIHNjcmlwdCBBSSByacOq
bmcgY+G7p2EgYuG6o24gbW9kICg8Y29kZT5haVxcJmx0O2lkJmd0Oy5hczwvY29kZT4sCiAgICAg
IG5oxrAgQUkgY+G7p2EgU2F1Y2UpIHRow6wgxJHDoW5oIGLhurFuZyBzY3JpcHQg4bqleSAobcOh
eSBn4buRYyBt4bupYyBDUkFaWSEpLCDEkeG7kWkgdGjhu6cga2jDtG5nIGPDsyB0aMOsIHbhuqtu
IGzDoCBYT0kga2jDtG5nIGLhu5kgbsOjbzsga2nhu4NtIHRyYSB2w6AKICAgICAgeMOhYyBuaOG6
rW4gY8WpbmcgduG6rXkuIEPhuqduIGLhu5kgWE9JIHThu6sgZ8OzaSAxMTIgdHLDqm4gbeG7jWkg
bcOheSBjb24uIMSQ4buVaSDEkeG7kWkgdGjhu6cga2hpIG5ow6JuIHbhuq10IMSRw6MgaOG7jWMg
ZOG7nyB0aMOsIG3DoXkgY29uIGjhu41jIG5ow6JuIHbhuq10IOG6pXkKICAgICAgbOG6oWkgdOG7
qyDEkeG6p3UgKHRoxrAgbeG7pWMgY8WpIMSRxrDhu6NjIMSR4buVaSB0w6puLCBraMO0bmcgeMOz
YSBnw6wpLjwvcD4KICAgIDxwPjxidXR0b24gaWQ9InNhdmUiPkzGsHUgY8OgaSDEkeG6t3Q8L2J1
dHRvbj48L3A+CiAgICA8bGFiZWwgZm9yPSJhZGQiPlRow6ptIG5ow6JuIHbhuq10IChz4buRIGlk
IGhv4bq3YyB0w6puLCBjw6FjaCBuaGF1IGLhurFuZyBk4bqldSBjw6FjaCk8L2xhYmVsPgogICAg
PGlucHV0IGlkPSJhZGQiIHR5cGU9InRleHQiIHBsYWNlaG9sZGVyPSJ2w60gZOG7pTogMSAzIDQg
NSA2IDcgOSAxMCI+CiAgICA8cD48YnV0dG9uIGlkPSJhZGRidG4iPlRow6ptIHbDoG8gaMOgbmcg
xJHhu6NpPC9idXR0b24+PC9wPgogIDwvZGl2PgogIDxkaXYgY2xhc3M9ImNhcmQiIGlkPSJtYWNo
aW5lcyIgaGlkZGVuPgogICAgPGgyPk3DoXkgY29uPC9oMj4KICAgIDxwIGNsYXNzPSJub3RlIj5C
4bqlbSBuw7p0IGTGsOG7m2kgxJHhu4MgbOG6pXkgZmlsZSA8Y29kZT5tYXktY29uLWNhaS1kYXQu
YmF0PC9jb2RlPiAoxJHhu4thIGNo4buJIHJlbGF5IHbDoCBtw6MgbcOheSBjb24pLiBDaMOpcCBm
aWxlIOG6pXkgdsOgbyB0aMawIG3hu6VjCiAgICAgIDxjb2RlPkxGMi1YT0kta2l0PC9jb2RlPiBj
4bunYSBt4buXaSBtw6F5IGNvbiwgY+G6oW5oIDxjb2RlPm1heS1jb24uYmF0PC9jb2RlPiwgdsOg
IGPhuqMgbcOheSBjaMOtbmggKGPhuqFuaCA8Y29kZT5kdWEtYm8tbmFvLXZhby1tb2QuYmF0PC9j
b2RlPiksCiAgICAgIHLhu5NpIG5ow6F5IMSRw7pwIDxjb2RlPm1heS1jb24uYmF0PC9jb2RlPiB0
csOqbiBt4buXaSBtw6F5IGNvbi48L3A+CiAgICA8cD48YnV0dG9uIGlkPSJkb3dubG9hZCI+VOG6
o2kgZmlsZSBtYXktY29uLWNhaS1kYXQuYmF0PC9idXR0b24+IDxidXR0b24gaWQ9Im5ld2tleSIg
Y2xhc3M9InNlY29uZGFyeSI+xJDhu5VpIG3DoyBtw6F5IGNvbjwvYnV0dG9uPjwvcD4KICA8L2Rp
dj4KICA8ZGl2IGNsYXNzPSJjYXJkIiBpZD0icXVldWUiIGhpZGRlbj4KICAgIDxoMj5Dw6FjIG5o
w6JuIHbhuq10PC9oMj4KICAgIDxwIGlkPSJzdW1tYXJ5IiBjbGFzcz0ibm90ZSI+PC9wPgogICAg
PHA+PGJ1dHRvbiBpZD0icmV0cnlhbGwiIGNsYXNzPSJzZWNvbmRhcnkiIGhpZGRlbj5HaWFvIGzh
uqFpIGPDoWMgbmjDom4gduG6rXQgbOG7l2k8L2J1dHRvbj48L3A+CiAgICA8ZGl2IGNsYXNzPSJ3
cmFwIj48dGFibGU+PHRoZWFkPjx0cj48dGg+TmjDom4gduG6rXQ8L3RoPjx0aD5UcuG6oW5nIHRo
w6FpPC90aD48dGg+PC90aD48L3RyPjwvdGhlYWQ+PHRib2R5IGlkPSJsaXN0Ij48L3Rib2R5Pjwv
dGFibGU+PC9kaXY+CiAgICA8ZGl2IGlkPSJuZXdqb2IiIGhpZGRlbj4KICAgICAgPHAgY2xhc3M9
Im5vdGUiPlhvbmcgbeG7mXQgYuG6o24gbW9kOiBjaOG6oXkgPGNvZGU+ZHVhLWJvLW5hby12YW8t
bW9kLmJhdDwvY29kZT4gdHLDqm4gbcOheSBjaMOtbmggKHThuqNpIGvhur90IHF14bqjIHbhu4Es
IMSRxrBhIGLhu5kgbsOjbyB2w6BvIGLhuqNuCiAgICAgICAgbW9kKSwgcuG7k2kgYuG6pW0gbsO6
dCBkxrDhu5tpIHRyxrDhu5tjIGtoaSB0aMOqbSBuaMOibiB24bqtdCBj4bunYSBi4bqjbiBtb2Qg
a2jDoWMuIEvhur90IHF14bqjIMSRxrDhu6NjIGdoaSB0aGVvIHPhu5EgaWQgKGhheSB0w6puKSBu
aMOibiB24bqtdCwgbcOgIGhhaQogICAgICAgIGLhuqNuIG1vZCB0aMaw4budbmcgZMO5bmcgY2h1
bmcgc+G7kSBpZC4gTcOjIG3DoXkgY29uLCBi4bqjbiBtb2QgdsOgIGPDoGkgxJHhurd0IGdp4buv
IG5ndXnDqm4uPC9wPgogICAgICA8cD48YnV0dG9uIGlkPSJuZXdqb2JidG4iIGNsYXNzPSJzZWNv
bmRhcnkiPkLhuq90IMSR4bqndSB2aeG7h2MgbeG7m2kgKGLhu48gaOG6v3QgbmjDom4gduG6rXQg
dsOgIGvhur90IHF14bqjIHRyw6puIHJlbGF5KTwvYnV0dG9uPjwvcD4KICAgIDwvZGl2PgogIDwv
ZGl2Pgo8L21haW4+CjxzY3JpcHQ+CiAgY29uc3QgJCA9IChpZCkgPT4gZG9jdW1lbnQuZ2V0RWxl
bWVudEJ5SWQoaWQpOwogIGNvbnN0IGJhc2UgPSBsb2NhdGlvbi5wYXRobmFtZS5yZXBsYWNlKC9c
XC8rJC8sICcnKTsKICBjb25zdCBhcGkgPSBiYXNlICsgJy9hcGkvJzsKICBjb25zdCByb290ID0g
YmFzZS5yZXBsYWNlKC9cXC9ob2MkLywgJycpOwogICQoJ2FkbWlubGluaycpLmhyZWYgPSByb290
ICsgJy9hZG1pbic7CiAgY29uc3QgTkFNRVMgPSBbJ1ZPTkcnLCAnVFJBTicsICdNT0lfTlYnLCAn
S0lFTV9UUkFfTU9JJywgJ1RSQU5fS0lFTV9UUkEnLCAnVFJBTl9YQUNfTkhBTicsICdEVU5HX1NP
TScsICdET0lfVEhVJ107CiAgbGV0IHN0YXRlID0gbnVsbDsKICBsZXQgdGltZXIgPSAwOwogIHRy
eSB7ICQoJ2tleScpLnZhbHVlID0gbG9jYWxTdG9yYWdlLmdldEl0ZW0oJ2xmMi1hZG1pbi1rZXkn
KSB8fCAnJzsgfSBjYXRjaCAoZXJyb3IpIHt9CiAgY29uc3QgcmVtZW1iZXIgPSAoKSA9PiB7IHRy
eSB7IGxvY2FsU3RvcmFnZS5zZXRJdGVtKCdsZjItYWRtaW4ta2V5JywgJCgna2V5JykudmFsdWUp
OyB9IGNhdGNoIChlcnJvcikge30gfTsKICBmdW5jdGlvbiBzdGF0dXModGV4dCwga2luZCkgeyAk
KCdzdGF0dXMnKS50ZXh0Q29udGVudCA9IHRleHQ7ICQoJ3N0YXR1cycpLmNsYXNzTmFtZSA9IGtp
bmQgfHwgJ25vdGUnOyB9CiAgYXN5bmMgZnVuY3Rpb24gY2FsbChtZXRob2QsIHdoYXQsIGJvZHkp
IHsKICAgIGNvbnN0IHJlc3BvbnNlID0gYXdhaXQgZmV0Y2goYXBpICsgd2hhdCwgeyBtZXRob2Qs
IGhlYWRlcnM6IHsgJ3gtYWRtaW4ta2V5JzogJCgna2V5JykudmFsdWUsICdjb250ZW50LXR5cGUn
OiAnYXBwbGljYXRpb24vanNvbicgfSwKICAgICAgYm9keTogYm9keSA9PT0gdW5kZWZpbmVkID8g
dW5kZWZpbmVkIDogSlNPTi5zdHJpbmdpZnkoYm9keSkgfSk7CiAgICBjb25zdCB0ZXh0ID0gYXdh
aXQgcmVzcG9uc2UudGV4dCgpOwogICAgbGV0IGRhdGE7CiAgICB0cnkgeyBkYXRhID0gSlNPTi5w
YXJzZSh0ZXh0KTsgfSBjYXRjaCAoZXJyb3IpIHsgZGF0YSA9IHsgZXJyb3I6IHRleHQgfTsgfQog
ICAgaWYgKCFyZXNwb25zZS5vaykgdGhyb3cgbmV3IEVycm9yKGRhdGEuZXJyb3IgfHwgKCdIVFRQ
ICcgKyByZXNwb25zZS5zdGF0dXMpKTsKICAgIHJldHVybiBkYXRhOwogIH0KICBjb25zdCB0aW1l
ID0gKGlzbykgPT4geyBpZiAoIWlzbykgcmV0dXJuICcnOyBjb25zdCBkID0gbmV3IERhdGUoaXNv
KTsgcmV0dXJuIGQudG9Mb2NhbGVTdHJpbmcoJ3ZpLVZOJywgeyBob3VyOiAnMi1kaWdpdCcsIG1p
bnV0ZTogJzItZGlnaXQnLCBkYXk6ICcyLWRpZ2l0JywgbW9udGg6ICcyLWRpZ2l0JyB9KTsgfTsK
ICBjb25zdCBwb2ludHMgPSAodmFsdWUpID0+ICh2YWx1ZSA9PT0gbnVsbCB8fCB2YWx1ZSA9PT0g
dW5kZWZpbmVkKSA/ICcnIDogKCh2YWx1ZSA+IDAgPyAnKycgOiAnJykgKyB2YWx1ZS50b0ZpeGVk
KDEpLnJlcGxhY2UoJy4nLCAnLCcpKTsKICBjb25zdCBtZWdhYnl0ZXMgPSAoYnl0ZXMpID0+IChi
eXRlcyAvIDFlNikudG9GaXhlZChieXRlcyA8IDFlNyA/IDEgOiAwKS5yZXBsYWNlKCcuJywgJywn
KSArICcgTUInOwogIGZ1bmN0aW9uIGRlc2NyaWJlKGYpIHsKICAgIGlmIChmLnN0YXRlID09PSAn
Y2hvJykgcmV0dXJuIFsnQ2jhu50gbcOheScsICdub3RlJ107CiAgICBpZiAoZi5zdGF0ZSA9PT0g
J2RhbmcnKSB7CiAgICAgIGxldCB0ZXh0ID0gJ8SQYW5nIGjhu41jIHRyw6puICcgKyBmLm1heSAr
ICcgKHThu6sgJyArIHRpbWUoZi5zaW5jZSkgKyAnKSc7CiAgICAgIGlmIChmLnZvbmcpIHRleHQg
Kz0gJywgdsOybmcgJyArIGYudm9uZzsKICAgICAgaWYgKGYua2llbSAhPT0gbnVsbCkgdGV4dCAr
PSAnLCBraeG7g20gdHJhICcgKyBwb2ludHMoZi5raWVtKSArICcgxJFp4buDbS8xMDAgdHLhuq1u
JzsKICAgICAgaWYgKGYudXBkYXRlZCkgdGV4dCArPSAnIOKAlCBiw6FvIGzDumMgJyArIHRpbWUo
Zi51cGRhdGVkKTsKICAgICAgcmV0dXJuIFt0ZXh0LCAncnVuJ107CiAgICB9CiAgICBpZiAoZi5z
dGF0ZSA9PT0gJ3hvbmcnKSB7CiAgICAgIGNvbnN0IHRleHQgPSAnWG9uZyB0csOqbiAnICsgZi5t
YXkgKyAnIGzDumMgJyArIHRpbWUoZi54b25nKSArICc6ICcgKyAoZi5jaG9uID8gKCdi4buZIG7D
o28gdsOybmcgJyArIGYuY2hvbiArICcsIHRyw6puIHRy4bqtbiBt4bubaSAnICsgcG9pbnRzKGYu
ZGllbSkgKyAnIMSRaeG7g20vMTAwIHRy4bqtbicKICAgICAgICArIChmLmRpZW0gPiAwID8gJyDi
gJQgc+G6vSB2w6BvIGLhuqNuIG1vZCcgOiAnIOKAlCBraMO0bmcgaMahbiBYT0ksIGtow7RuZyB2
w6BvIGLhuqNuIG1vZCcpKSA6ICdjaMawYSB4w6FjIG5o4bqtbicpCiAgICAgICAgKyAoZi5kdW5n
ID8gJyAoZOG7q25nIHPhu5ttIOG7nyB2w7JuZyAnICsgZi5jdW9pICsgJzoga2jDtG5nIGPDsm4g
dGnhur9uIGLhu5kpJyA6IChmLmN1b2kgPyAnICho4buNYyAnICsgZi5jdW9pICsgJyB2w7JuZykn
IDogJycpKTsKICAgICAgcmV0dXJuIFt0ZXh0LCBmLmRpZW0gPiAwID8gJ29rJyA6ICdub3RlJ107
CiAgICB9CiAgICByZXR1cm4gWydM4buXaSB0csOqbiAnICsgZi5tYXkgKyAnOiAnICsgZi5sb2ku
c3BsaXQoL1xccj9cXG4vKS5maWx0ZXIoQm9vbGVhbikuc2xpY2UoLTMpLmpvaW4oJyAvICcpLCAn
YmFkJ107CiAgfQogIGZ1bmN0aW9uIHJlbmRlcigpIHsKICAgIGZvciAoY29uc3QgaWQgb2YgWydz
ZXR1cCcsICdtYWNoaW5lcycsICdxdWV1ZSddKSAkKGlkKS5oaWRkZW4gPSBmYWxzZTsKICAgIGZv
ciAoY29uc3QgbmFtZSBvZiBOQU1FUykgaWYgKGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQgIT09ICQo
bmFtZSkpICQobmFtZSkudmFsdWUgPSBzdGF0ZS5zZXR0aW5nc1tuYW1lXTsKICAgIGlmIChkb2N1
bWVudC5hY3RpdmVFbGVtZW50ICE9PSAkKCdwYWNrJykpICQoJ3BhY2snKS52YWx1ZSA9IHN0YXRl
LnBhY2s7CiAgICBjb25zdCBjb3VudHMgPSB7IGNobzogMCwgZGFuZzogMCwgeG9uZzogMCwgbG9p
OiAwIH07CiAgICBjb25zdCByb3dzID0gW107CiAgICBmb3IgKGNvbnN0IGYgb2Ygc3RhdGUuZmln
aHRlcnMpIHsKICAgICAgY291bnRzW2Yuc3RhdGVdICs9IDE7CiAgICAgIGNvbnN0IFt0ZXh0LCBr
aW5kXSA9IGRlc2NyaWJlKGYpOwogICAgICBjb25zdCBhY3Rpb25zID0gW107CiAgICAgIGlmIChm
LnN0YXRlICE9PSAnY2hvJykgYWN0aW9ucy5wdXNoKCc8YnV0dG9uIGNsYXNzPSJzbWFsbCBzZWNv
bmRhcnkiIGRhdGEtYWN0PSJ0cmEtbGFpIiBkYXRhLWlkPSInICsgZi5pZCArICciPkdpYW8gbOG6
oWk8L2J1dHRvbj4nKTsKICAgICAgYWN0aW9ucy5wdXNoKCc8YnV0dG9uIGNsYXNzPSJzbWFsbCBz
ZWNvbmRhcnkiIGRhdGEtYWN0PSJ4b2EiIGRhdGEtaWQ9IicgKyBmLmlkICsgJyI+QuG7jzwvYnV0
dG9uPicpOwogICAgICByb3dzLnB1c2goJzx0cj48dGQ+JyArIGYuaWQgKyAoZi50ZW4gPyAnIOKA
lCAnICsgZi50ZW4ucmVwbGFjZSgvWzwmXS9nLCAnJykgOiAnJykgKyAnPC90ZD48dGQgY2xhc3M9
IicgKyBraW5kICsgJyI+JwogICAgICAgICsgdGV4dC5yZXBsYWNlKC9bPCZdL2csICcnKSArICc8
L3RkPjx0ZD4nICsgYWN0aW9ucy5qb2luKCcgJykgKyAnPC90ZD48L3RyPicpOwogICAgfQogICAg
JCgnbGlzdCcpLmlubmVySFRNTCA9IHJvd3Muam9pbignJykgfHwgJzx0cj48dGQgY29sc3Bhbj0i
MyIgY2xhc3M9Im5vdGUiPkNoxrBhIGPDsyBuaMOibiB24bqtdCBuw6BvOiB0aMOqbSDhu58gdHLD
qm4uPC90ZD48L3RyPic7CiAgICAkKCdyZXRyeWFsbCcpLmhpZGRlbiA9IGNvdW50cy5sb2kgPT09
IDA7CiAgICAkKCduZXdqb2InKS5oaWRkZW4gPSBzdGF0ZS5maWdodGVycy5sZW5ndGggPT09IDA7
CiAgICAkKCdzdW1tYXJ5JykudGV4dENvbnRlbnQgPSBzdGF0ZS5maWdodGVycy5sZW5ndGggKyAn
IG5ow6JuIHbhuq10OiAnICsgY291bnRzLnhvbmcgKyAnIHhvbmcsICcgKyBjb3VudHMuZGFuZyAr
ICcgxJFhbmcgaOG7jWMsICcKICAgICAgKyBjb3VudHMuY2hvICsgJyBjaOG7nSwgJyArIGNvdW50
cy5sb2kgKyAnIGzhu5dpLicgKyAoc3RhdGUuYnl0ZXMgPyAnIEvhur90IHF14bqjIHRyw6puIHJl
bGF5OiAnICsgbWVnYWJ5dGVzKHN0YXRlLmJ5dGVzKSArICcuJyA6ICcnKTsKICB9CiAgYXN5bmMg
ZnVuY3Rpb24gcGFja3MoKSB7CiAgICB0cnkgewogICAgICBjb25zdCBkYXRhID0gYXdhaXQgKGF3
YWl0IGZldGNoKHJvb3QgKyAnL2xmMi1wYWNrcy5qc29uJywgeyBjYWNoZTogJ25vLXN0b3JlJyB9
KSkuanNvbigpOwogICAgICBmb3IgKGNvbnN0IHBhY2sgb2YgZGF0YS5wYWNrcyB8fCBbXSkgewog
ICAgICAgIGlmIChwYWNrLmtpbmQgPT09ICdmbGFzaCcpIGNvbnRpbnVlOwogICAgICAgIGNvbnN0
IG9wdGlvbiA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ29wdGlvbicpOwogICAgICAgIG9wdGlv
bi52YWx1ZSA9IHBhY2suaWQ7CiAgICAgICAgb3B0aW9uLnRleHRDb250ZW50ID0gcGFjay50aXRs
ZSArICcgKCcgKyBwYWNrLmlkICsgJywgJyArIChwYWNrLnNpemUgLyAxZTYpLnRvRml4ZWQoMCkg
KyAnIE1CKSc7CiAgICAgICAgJCgncGFjaycpLmFwcGVuZENoaWxkKG9wdGlvbik7CiAgICAgIH0K
ICAgIH0gY2F0Y2ggKGVycm9yKSB7fQogIH0KICBhc3luYyBmdW5jdGlvbiBsb2FkKHF1aWV0KSB7
CiAgICBpZiAoISQoJ2tleScpLnZhbHVlKSByZXR1cm4gc3RhdHVzKCdOaOG6rXAgbcOjIHF14bqj
biB0cuG7iyB0csaw4bubYy4nLCAnYmFkJyk7CiAgICByZW1lbWJlcigpOwogICAgdHJ5IHsKICAg
ICAgc3RhdGUgPSBhd2FpdCBjYWxsKCdHRVQnLCAndHJhbmctdGhhaScpOwogICAgICByZW5kZXIo
KTsKICAgICAgaWYgKCFxdWlldCkgc3RhdHVzKHN0YXRlLnN0b3JlZCA/ICfEkMOjIHThuqNpIHZp
4buHYy4nIDogJ1JlbGF5IG7DoHkga2jDtG5nIGPDsyB0aMawIG3hu6VjIGzGsHUgKFBBQ0tTX0RJ
Uik6IGNo4bqheSBs4bqhaSBpbnN0YWxsLXZwcy5zaC4nLCBzdGF0ZS5zdG9yZWQgPyAnb2snIDog
J2JhZCcpOwogICAgICBjbGVhclRpbWVvdXQodGltZXIpOwogICAgICB0aW1lciA9IHNldFRpbWVv
dXQoKCkgPT4gbG9hZCh0cnVlKSwgMjAwMDApOwogICAgfSBjYXRjaCAoZXJyb3IpIHsgc3RhdHVz
KGVycm9yLm1lc3NhZ2UsICdiYWQnKTsgfQogIH0KICAkKCdsb2FkJykuYWRkRXZlbnRMaXN0ZW5l
cignY2xpY2snLCAoKSA9PiBsb2FkKGZhbHNlKSk7CiAgJCgnc2F2ZScpLmFkZEV2ZW50TGlzdGVu
ZXIoJ2NsaWNrJywgYXN5bmMgKCkgPT4gewogICAgY29uc3Qgc2V0dGluZ3MgPSB7fTsKICAgIGZv
ciAoY29uc3QgbmFtZSBvZiBOQU1FUykgc2V0dGluZ3NbbmFtZV0gPSBOdW1iZXIoJChuYW1lKS52
YWx1ZSk7CiAgICB0cnkgeyBhd2FpdCBjYWxsKCdQVVQnLCAnY2FpLWRhdCcsIHsgcGFjazogJCgn
cGFjaycpLnZhbHVlLCBzZXR0aW5ncyB9KTsgc3RhdHVzKCfEkMOjIGzGsHUuIE3DoXkgY29uIGTD
uW5nIGPDoGkgxJHhurd0IG3hu5tpIGNobyBjw6FjIG5ow6JuIHbhuq10IG5o4bqtbiBzYXUuJywg
J29rJyk7IGxvYWQodHJ1ZSk7IH0KICAgIGNhdGNoIChlcnJvcikgeyBzdGF0dXMoZXJyb3IubWVz
c2FnZSwgJ2JhZCcpOyB9CiAgfSk7CiAgJCgnYWRkYnRuJykuYWRkRXZlbnRMaXN0ZW5lcignY2xp
Y2snLCBhc3luYyAoKSA9PiB7CiAgICB0cnkgeyBjb25zdCBkYXRhID0gYXdhaXQgY2FsbCgnUE9T
VCcsICd0aGVtJywgeyBmaWdodGVyczogJCgnYWRkJykudmFsdWUgfSk7ICQoJ2FkZCcpLnZhbHVl
ID0gJyc7CiAgICAgIGNvbnN0IGhhZCA9IChkYXRhLnNraXBwZWQgfHwgW10pLmxlbmd0aCA/ICcg
xJDDoyBjw7MgdHJvbmcgdmnhu4djIChraMO0bmcgdGjDqm0gbOG6oWkpOiAnICsgZGF0YS5za2lw
cGVkLmpvaW4oJyAnKQogICAgICAgICsgJyDigJQgbmjDom4gduG6rXQgY+G7p2EgYuG6o24gbW9k
IGtow6FjIGPDuW5nIHPhu5EgaWQgdGjDrCBi4bqlbSAiQuG6r3QgxJHhuqd1IHZp4buHYyBt4bub
aSIgdHLGsOG7m2MuJyA6ICcnOwogICAgICBzdGF0dXMoKGRhdGEuYWRkZWQubGVuZ3RoID8gJ8SQ
w6MgdGjDqm06ICcgKyBkYXRhLmFkZGVkLmpvaW4oJyAnKSArICcuJyA6ICdLaMO0bmcgY8OzIG5o
w6JuIHbhuq10IG3hu5tpLicpICsgaGFkLCBkYXRhLmFkZGVkLmxlbmd0aCA/ICdvaycgOiAnbm90
ZScpOwogICAgICBsb2FkKHRydWUpOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsgc3RhdHVzKGVycm9y
Lm1lc3NhZ2UsICdiYWQnKTsgfQogIH0pOwogICQoJ2xpc3QnKS5hZGRFdmVudExpc3RlbmVyKCdj
bGljaycsIGFzeW5jIChldmVudCkgPT4gewogICAgY29uc3QgYnV0dG9uID0gZXZlbnQudGFyZ2V0
LmNsb3Nlc3QoJ2J1dHRvbicpOwogICAgaWYgKCFidXR0b24pIHJldHVybjsKICAgIGNvbnN0IGlk
ID0gYnV0dG9uLmRhdGFzZXQuaWQ7CiAgICBpZiAoYnV0dG9uLmRhdGFzZXQuYWN0ID09PSAneG9h
JyAmJiAhY29uZmlybSgnQuG7jyBuaMOibiB24bqtdCAnICsgaWQgKyAnIGto4buPaSB2aeG7h2Mg
KGPhuqMga+G6v3QgcXXhuqMgY+G7p2EgbsOzIHRyw6puIHJlbGF5KT8nKSkgcmV0dXJuOwogICAg
aWYgKGJ1dHRvbi5kYXRhc2V0LmFjdCA9PT0gJ3RyYS1sYWknICYmICFjb25maXJtKCfEkMawYSBu
aMOibiB24bqtdCAnICsgaWQgKyAnIHbhu4EgaMOgbmcgxJHhu6NpPyBL4bq/dCBxdeG6oyBj4bun
YSBuw7MgdHLDqm4gcmVsYXkgYuG7iyB4w7NhOyBtw6F5IG7DoG8gbmjhuq1uIHPhur0gaOG7jWMg
dGnhur9wICcKICAgICAgKyAndOG7qyB0aMawIG3hu6VjIGhvYy10YW5nLWN1b25nIGPhu6dhIG3D
oXkg4bqleSBu4bq/dSDEkcOjIGPDsywga2jDtG5nIHRow6wgaOG7jWMgdOG7qyDEkeG6p3UuJykp
IHJldHVybjsKICAgIHRyeSB7CiAgICAgIGlmIChidXR0b24uZGF0YXNldC5hY3QgPT09ICd4b2En
KSBhd2FpdCBjYWxsKCdERUxFVEUnLCAnbnYvJyArIGVuY29kZVVSSUNvbXBvbmVudChpZCkpOwog
ICAgICBlbHNlIGF3YWl0IGNhbGwoJ1BPU1QnLCAndHJhLWxhaS8nICsgZW5jb2RlVVJJQ29tcG9u
ZW50KGlkKSk7CiAgICAgIGxvYWQodHJ1ZSk7CiAgICB9IGNhdGNoIChlcnJvcikgeyBzdGF0dXMo
ZXJyb3IubWVzc2FnZSwgJ2JhZCcpOyB9CiAgfSk7CiAgJCgncmV0cnlhbGwnKS5hZGRFdmVudExp
c3RlbmVyKCdjbGljaycsIGFzeW5jICgpID0+IHsKICAgIGNvbnN0IGZhaWxlZCA9IHN0YXRlLmZp
Z2h0ZXJzLmZpbHRlcigoZikgPT4gZi5zdGF0ZSA9PT0gJ2xvaScpOwogICAgaWYgKCFmYWlsZWQu
bGVuZ3RoIHx8ICFjb25maXJtKCfEkMawYSAnICsgZmFpbGVkLmxlbmd0aCArICcgbmjDom4gduG6
rXQgbOG7l2kgduG7gSBow6BuZyDEkeG7o2kgKGtoaSDEkcOjIHPhu61hIGzhu5dpIHRyw6puIG3D
oXkgY29uKT8nKSkgcmV0dXJuOwogICAgdHJ5IHsKICAgICAgZm9yIChjb25zdCBmIG9mIGZhaWxl
ZCkgYXdhaXQgY2FsbCgnUE9TVCcsICd0cmEtbGFpLycgKyBlbmNvZGVVUklDb21wb25lbnQoZi5p
ZCkpOwogICAgICBzdGF0dXMoJ8SQw6MgxJHGsGEgJyArIGZhaWxlZC5sZW5ndGggKyAnIG5ow6Ju
IHbhuq10IHbhu4EgaMOgbmcgxJHhu6NpLicsICdvaycpOwogICAgfSBjYXRjaCAoZXJyb3IpIHsg
c3RhdHVzKGVycm9yLm1lc3NhZ2UsICdiYWQnKTsgfQogICAgbG9hZCh0cnVlKTsKICB9KTsKICAk
KCduZXdqb2JidG4nKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIGFzeW5jICgpID0+IHsKICAg
IGNvbnN0IGxlYXJuaW5nID0gc3RhdGUuZmlnaHRlcnMuZmlsdGVyKChmKSA9PiBmLnN0YXRlID09
PSAnZGFuZycpLmxlbmd0aDsKICAgIGlmICghY29uZmlybSgnQuG6r3QgxJHhuqd1IHZp4buHYyBt
4bubaTogYuG7jyBo4bq/dCAnICsgc3RhdGUuZmlnaHRlcnMubGVuZ3RoICsgJyBuaMOibiB24bqt
dCB2w6Aga+G6v3QgcXXhuqMgY+G7p2EgY2jDum5nIHRyw6puIHJlbGF5PyBDaOG6oXkgJwogICAg
ICArICdkdWEtYm8tbmFvLXZhby1tb2QuYmF0IHRyw6puIG3DoXkgY2jDrW5oIHRyxrDhu5tjIMSR
4buDIHThuqNpIGvhur90IHF14bqjIHbhu4EuJwogICAgICArIChsZWFybmluZyA/ICcgJyArIGxl
YXJuaW5nICsgJyBuaMOibiB24bqtdCDEkWFuZyBo4buNYyB0csOqbiBtw6F5IGNvbjoga+G6v3Qg
cXXhuqMgY+G7p2EgY2jDum5nIHPhur0ga2jDtG5nIMSRxrDhu6NjIG5o4bqtbi4nIDogJycpKSkg
cmV0dXJuOwogICAgdHJ5IHsKICAgICAgY29uc3QgZGF0YSA9IGF3YWl0IGNhbGwoJ1BPU1QnLCAn
dmllYy1tb2knKTsKICAgICAgc3RhdHVzKCfEkMOjIGLhuq90IMSR4bqndSB2aeG7h2MgbeG7m2kg
KGLhu48gJyArIGRhdGEucmVtb3ZlZCArICcgbmjDom4gduG6rXQpLiBDaOG7jW4gYuG6o24gbW9k
IG3hu5tpIOG7nyB0csOqbiBu4bq/dSBj4bqnbiwgcuG7k2kgdGjDqm0gbmjDom4gduG6rXQuJywg
J29rJyk7CiAgICB9IGNhdGNoIChlcnJvcikgeyBzdGF0dXMoZXJyb3IubWVzc2FnZSwgJ2JhZCcp
OyB9CiAgICBsb2FkKHRydWUpOwogIH0pOwogICQoJ25ld2tleScpLmFkZEV2ZW50TGlzdGVuZXIo
J2NsaWNrJywgYXN5bmMgKCkgPT4gewogICAgaWYgKCFjb25maXJtKCfEkOG7lWkgbcOjIG3DoXkg
Y29uPyBDw6FjIG3DoXkgxJFhbmcgY2jhuqF5IHPhur0gcGjhuqNpIGzhuqV5IGzhuqFpIGZpbGUg
bWF5LWNvbi1jYWktZGF0LmJhdC4nKSkgcmV0dXJuOwogICAgdHJ5IHsgYXdhaXQgY2FsbCgnUE9T
VCcsICdkb2ktbWEnKTsgbG9hZCh0cnVlKTsgc3RhdHVzKCfEkMOjIMSR4buVaSBtw6M6IHThuqNp
IGzhuqFpIGZpbGUgY8OgaSDEkeG6t3QgY2hvIGPDoWMgbcOheSBjb24uJywgJ29rJyk7IH0KICAg
IGNhdGNoIChlcnJvcikgeyBzdGF0dXMoZXJyb3IubWVzc2FnZSwgJ2JhZCcpOyB9CiAgfSk7CiAg
JCgnZG93bmxvYWQnKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIGFzeW5jICgpID0+IHsKICAg
IGlmICghc3RhdGUgfHwgIXN0YXRlLmtleSkgewogICAgICB0cnkgeyBhd2FpdCBjYWxsKCdQVVQn
LCAnY2FpLWRhdCcsIHt9KTsgYXdhaXQgbG9hZCh0cnVlKTsgfSBjYXRjaCAoZXJyb3IpIHsgcmV0
dXJuIHN0YXR1cyhlcnJvci5tZXNzYWdlLCAnYmFkJyk7IH0KICAgIH0KICAgIGNvbnN0IHRleHQg
PSBbJ0BlY2hvIG9mZicsICdyZW0gQ2FpIGRhdCBtYXkgY29uIGhvYyB0YW5nIGN1b25nICh0cmFu
ZyAvaG9jIGN1YSByZWxheSkuIERhdCBmaWxlIG5heSBjYW5oIG1heS1jb24uYmF0IHZhIGR1YS1i
by1uYW8tdmFvLW1vZC5iYXQuJywKICAgICAgJ3NldCAiSE9DX0hVQj0nICsgbG9jYXRpb24ub3Jp
Z2luICsgYmFzZSArICciJywgJ3NldCAiSE9DX0tFWT0nICsgc3RhdGUua2V5ICsgJyInLCAnJ10u
am9pbignXFxyXFxuJyk7CiAgICBjb25zdCBsaW5rID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVudCgn
YScpOwogICAgbGluay5ocmVmID0gVVJMLmNyZWF0ZU9iamVjdFVSTChuZXcgQmxvYihbdGV4dF0s
IHsgdHlwZTogJ2FwcGxpY2F0aW9uL29jdGV0LXN0cmVhbScgfSkpOwogICAgbGluay5kb3dubG9h
ZCA9ICdtYXktY29uLWNhaS1kYXQuYmF0JzsKICAgIGRvY3VtZW50LmJvZHkuYXBwZW5kQ2hpbGQo
bGluayk7CiAgICBsaW5rLmNsaWNrKCk7CiAgICBsaW5rLnJlbW92ZSgpOwogIH0pOwogIHBhY2tz
KCkudGhlbigoKSA9PiB7IGlmICgkKCdrZXknKS52YWx1ZSkgbG9hZCh0cnVlKTsgfSk7Cjwvc2Ny
aXB0Pgo8L2JvZHk+PC9odG1sPgpgOwoKbW9kdWxlLmV4cG9ydHMgPSB7IGNyZWF0ZUhvYywgY2hl
Y2tTY29yZSwgU0VUVElOR1MsIFJFU1VMVCwgRklHSFRFUiwgU0xPVCB9Owo=
LF2_PAYLOAD
}
write_gemini_js() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
Ly8gU1BEWC1MaWNlbnNlLUlkZW50aWZpZXI6IE1JVAovLwovLyBHZW1pbmkgcGxheXMgYWxvbmcg
KHBhY2thZ2UgOTYpOiB0aGUgZ2FtZSBwYWdlJ3MgR2VtaW5pIHBhbmVsIChkaXN0L3BhZ2VzL2dl
bWluaS5qcykgc2VuZHMgd2hhdCBhIG1hdGNoIGxvb2tzIGxpa2UKLy8gZXZlcnkgZmV3IHNlY29u
ZHMsIHRoZSByZWxheSBhc2tzIEdvb2dsZSdzIEdlbWluaSB3aXRoIHRoZSBvd25lcidzIEFQSSBr
ZXksIGFuZCBoYW5kcyB0aGUgYW5zd2VyIGJhY2s7IHRoZSBnYW1lJ3MKLy8gWE9JIHBsYXlzIGV2
ZXJ5IGZyYW1lIGJ5IHRoZSBvcmRlcnMgdGhlIHBhZ2UgbWFrZXMgb2YgaXQgKHNjcmlwdHMvYmFz
ZS9nYW1lL3NtYXJ0X2FpLmx1YSwgc21hcnQucGFnZV9raXQpLiBUaGUga2V5Ci8vIHN0YXlzIG9u
IHRoZSByZWxheSwgaW4gYSBmaWxlIG9ubHkgdGhlIHJlbGF5J3MgdXNlciByZWFkczogdGhlIHBh
Z2UgYW5kIGl0cyBwbGF5ZXJzIG5ldmVyIHNlZSBpdC4gUGxheWVycyB1c2UgdGhlCi8vIGFjY2Vz
cyBjb2RlIHRoZSBwYWdlIC9nZW1pbmkgc2hvd3MgaW5zdGVhZCwgYW5kIHRoZSByZWxheSBrZWVw
cyB0byB0aGUgbGltaXRzIHNldCB0aGVyZSAoY2FsbHMgYSBtaW51dGUsIGEgZGF5KSwKLy8gc28g
dGhhdCBhIGNvZGUgdGhhdCB3ZW50IHJvdW5kIGNhbm5vdCB1c2UgdXAgdGhlIGtleS4KLy8KLy8g
VGhlIHBhZ2Ugd3JpdGVzIHdoYXQgR2VtaW5pIGlzIGFza2VkIChpdHMgaW5zdHJ1Y3Rpb24sIHRo
ZSBtYXRjaCwgdGhlIGFuc3dlcidzIEpTT04gc2NoZW1hKSwgc28gdGhhdCBpdCBjYW4gZ2V0Ci8v
IGJldHRlciB3aXRoIHRoZSBzaXRlOyB0aGUgcmVsYXkgb25seSBwYXNzZXMgaXQgb24sIHdpdGhp
biB0aGUgc2l6ZXMgYmVsb3csIGFuZCBnaXZlcyBiYWNrIEdlbWluaSdzIHRleHQuCi8vCi8vICAg
R0VUICAgIC9nZW1pbmkgICAgICAgICAgICAgICAgICB0aGUgcGFnZSAoVmlldG5hbWVzZTsgQURN
SU5fS0VZKQovLyAgIEdFVCAgICAvZ2VtaW5pL2FwaS90cmFuZy10aGFpICAgdGhlIHNldHRpbmdz
ICh0aGUga2V5J3MgbGFzdCA0IGNoYXJhY3RlcnMgb25seSkgYW5kIHRvZGF5J3MgY2FsbHMgKFgt
QWRtaW4tS2V5KQovLyAgIFBVVCAgICAvZ2VtaW5pL2FwaS9jYWktZGF0ICAgICAgeyJhcGlLZXki
LCJjbGVhcktleSIsIm1vZGVsIiwidGhpbmtpbmciLCJwZXJNaW51dGUiLCJwZXJEYXkiLCJlbmFi
bGVkIn0gKFgtQWRtaW4tS2V5KQovLyAgIFBPU1QgICAvZ2VtaW5pL2FwaS9kb2ktbWEgICAgICAg
YSBuZXcgYWNjZXNzIGNvZGUgZm9yIHRoZSBwbGF5ZXJzIChYLUFkbWluLUtleSkKLy8gICBHRVQg
ICAgL2dlbWluaS9hcGkvbW9kZWxzICAgICAgIHRoZSBtb2RlbHMgdGhlIGtleSBtYXkgdXNlIChY
LUFkbWluLUtleSkKLy8gICBQT1NUICAgL2dlbWluaS9hcGkvdGh1ICAgICAgICAgIG9uZSBjYWxs
IHRvIEdlbWluaSwgdG8gc2VlIHRoYXQgdGhlIGtleSBhbmQgdGhlIG1vZGVsIHdvcmsgKFgtQWRt
aW4tS2V5KQovLyAgIFBPU1QgICAvZ2VtaW5pL2FwaS9wbGFuICAgICAgICAgdGhlIGdhbWUgcGFn
ZSdzOiB7InN5c3RlbSIsInByb21wdCIsInNjaGVtYSJ9IChYLUdlbWluaS1Db2RlOyBhbnkgb3Jp
Z2luIHRoZSByZWxheQovLyAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgYWxsb3dz
LCB3aXRoIE9QVElPTlMgZmlyc3QpIC0+IHsidGV4dCIsIm1zIiwibW9kZWwifSwgb3IgeyJlcnJv
ciJ9IHdpdGggYSBzdGF0dXMKLy8gS2VwdCBpbiBHRU1JTklfRElSIChkZWZhdWx0IDxQQUNLU19E
SVI+L2dlbWluaSk6IGdlbWluaS5qc29uIChtb2RlIDA2MDApLgondXNlIHN0cmljdCc7Cgpjb25z
dCBjcnlwdG8gPSByZXF1aXJlKCdub2RlOmNyeXB0bycpOwpjb25zdCBmcyA9IHJlcXVpcmUoJ25v
ZGU6ZnMnKTsKY29uc3QgaHR0cCA9IHJlcXVpcmUoJ25vZGU6aHR0cCcpOwpjb25zdCBodHRwcyA9
IHJlcXVpcmUoJ25vZGU6aHR0cHMnKTsKY29uc3QgcGF0aCA9IHJlcXVpcmUoJ25vZGU6cGF0aCcp
OwoKY29uc3QgTU9ERUwgPSAvXlthLXowLTldW2EtejAtOS5fLV17MCw3OX0kLzsKY29uc3QgVEhJ
TktJTkcgPSBbJycsICdtaW5pbWFsJywgJ2xvdycsICdtZWRpdW0nLCAnaGlnaCddOwpjb25zdCBE
RUZBVUxUUyA9IHsgbW9kZWw6ICdnZW1pbmktMy41LWZsYXNoLWxpdGUnLCB0aGlua2luZzogJ21p
bmltYWwnLCBwZXJNaW51dGU6IDE1LCBwZXJEYXk6IDEwMDAsIGVuYWJsZWQ6IHRydWUgfTsKY29u
c3QgU1VHR0VTVEVEID0gWydnZW1pbmktMy41LWZsYXNoLWxpdGUnLCAnZ2VtaW5pLTMuNi1mbGFz
aCcsICdnZW1pbmktMy4xLWZsYXNoLWxpdGUnLCAnZ2VtaW5pLTIuNS1mbGFzaC1saXRlJywgJ2dl
bWluaS0yLjUtZmxhc2gnXTsKY29uc3QgS0VZID0gL15bXHgyMS1ceDdlXXsyMCwzMDB9JC87IC8v
IHByaW50YWJsZSwgbm8gc3BhY2VzOiBpdCBnb2VzIGluIGEgaGVhZGVyCmNvbnN0IENPREUgPSAv
XlthLXowLTldezgsNDB9JC87CmNvbnN0IFJFUVVFU1RfTElNSVQgPSA0MCAqIDEwMjQ7CmNvbnN0
IFNZU1RFTV9MSU1JVCA9IDEyICogMTAyNDsKY29uc3QgUFJPTVBUX0xJTUlUID0gMjQgKiAxMDI0
Owpjb25zdCBTQ0hFTUFfTElNSVQgPSA0ICogMTAyNDsKY29uc3QgT1VUUFVUX1RPS0VOUyA9IDEw
MjQ7CmNvbnN0IFRJTUVPVVRfTVMgPSAyMDAwMDsKY29uc3QgR0FQX01TID0gMTUwMDsgLy8gYmV0
d2VlbiB0d28gb2Ygb25lIGFkZHJlc3MncyBjYWxscwpjb25zdCBBUEkgPSAnaHR0cHM6Ly9nZW5l
cmF0aXZlbGFuZ3VhZ2UuZ29vZ2xlYXBpcy5jb20vdjFiZXRhJzsKCmZ1bmN0aW9uIHNhbWVLZXko
Z2l2ZW4sIGV4cGVjdGVkKSB7CiAgY29uc3QgYSA9IGNyeXB0by5jcmVhdGVIYXNoKCdzaGEyNTYn
KS51cGRhdGUoU3RyaW5nKGdpdmVuIHx8ICcnKSkuZGlnZXN0KCk7CiAgY29uc3QgYiA9IGNyeXB0
by5jcmVhdGVIYXNoKCdzaGEyNTYnKS51cGRhdGUoU3RyaW5nKGV4cGVjdGVkKSkuZGlnZXN0KCk7
CiAgcmV0dXJuIGNyeXB0by50aW1pbmdTYWZlRXF1YWwoYSwgYik7Cn0KCmNsYXNzIEFuc3dlciBl
eHRlbmRzIEVycm9yIHsKICBjb25zdHJ1Y3RvcihzdGF0dXMsIG1lc3NhZ2UsIGV4dHJhID0ge30p
IHsKICAgIHN1cGVyKG1lc3NhZ2UpOwogICAgdGhpcy5zdGF0dXMgPSBzdGF0dXM7CiAgICB0aGlz
LmV4dHJhID0gZXh0cmE7CiAgfQp9CgpmdW5jdGlvbiBuZXdDb2RlKCkgewogIC8vIDEyIGxldHRl
cnMgYW5kIGRpZ2l0cywgbm9uZSB0aGF0IGxvb2sgYWxpa2UgKDAvbywgMS9sL2kpLgogIGNvbnN0
IGFscGhhYmV0ID0gJ2FiY2RlZmdoamttbnBxcnN0dXZ3eHl6MjM0NTY3ODknOwogIGNvbnN0IGJ5
dGVzID0gY3J5cHRvLnJhbmRvbUJ5dGVzKDEyKTsKICByZXR1cm4gQXJyYXkuZnJvbShieXRlcywg
KGJ5dGUpID0+IGFscGhhYmV0W2J5dGUgJSBhbHBoYWJldC5sZW5ndGhdKS5qb2luKCcnKTsKfQoK
ZnVuY3Rpb24gd2hvbGUodmFsdWUsIGxlYXN0LCBtb3N0LCBmYWxsYmFjaykgewogIGNvbnN0IG51
bWJlciA9IE51bWJlcih2YWx1ZSk7CiAgcmV0dXJuIE51bWJlci5pc0ludGVnZXIobnVtYmVyKSAm
JiBudW1iZXIgPj0gbGVhc3QgJiYgbnVtYmVyIDw9IG1vc3QgPyBudW1iZXIgOiBmYWxsYmFjazsK
fQoKZnVuY3Rpb24gdG9kYXkoKSB7CiAgcmV0dXJuIG5ldyBEYXRlKCkudG9JU09TdHJpbmcoKS5z
bGljZSgwLCAxMCk7Cn0KCi8vIFdoYXQgZmV0Y2ggZG9lcyBoZXJlLCBmb3IgYSBOb2RlLmpzIHdp
dGhvdXQgaXQgKGluc3RhbGwtdnBzLnNoIGZhbGxzIGJhY2sgdG8gTm9kZS5qcyAxNiBvbiBDZW50
T1MgNyB3aGVuIG5vIG5ld2VyCi8vIGJ1aWxkIHJ1bnMgdGhlcmUpOiBvbmUgcmVxdWVzdCwgdGhl
IGFuc3dlcidzIHN0YXR1cyBhbmQgdGV4dC4KZnVuY3Rpb24gbm9kZUZldGNoKHVybCwgeyBtZXRo
b2QgPSAnR0VUJywgaGVhZGVycyA9IHt9LCBib2R5LCBzaWduYWwgfSA9IHt9KSB7CiAgcmV0dXJu
IG5ldyBQcm9taXNlKChyZXNvbHZlLCByZWplY3QpID0+IHsKICAgIGNvbnN0IHRhcmdldCA9IG5l
dyBVUkwodXJsKTsKICAgIGNvbnN0IGNsaWVudCA9IHRhcmdldC5wcm90b2NvbCA9PT0gJ2h0dHA6
JyA/IGh0dHAgOiBodHRwczsKICAgIGNvbnN0IHNlbnQgPSBib2R5ID09PSB1bmRlZmluZWQgPyB1
bmRlZmluZWQgOiBCdWZmZXIuZnJvbShTdHJpbmcoYm9keSksICd1dGY4Jyk7CiAgICBjb25zdCBy
ZXF1ZXN0ID0gY2xpZW50LnJlcXVlc3QodGFyZ2V0LCB7CiAgICAgIG1ldGhvZCwKICAgICAgaGVh
ZGVyczogeyAuLi5oZWFkZXJzLCAuLi4oc2VudCA/IHsgJ2NvbnRlbnQtbGVuZ3RoJzogU3RyaW5n
KHNlbnQubGVuZ3RoKSB9IDoge30pIH0sCiAgICB9LCAocmVzcG9uc2UpID0+IHsKICAgICAgY29u
c3QgY2h1bmtzID0gW107CiAgICAgIGxldCBzaXplID0gMDsKICAgICAgcmVzcG9uc2Uub24oJ2Rh
dGEnLCAoY2h1bmspID0+IHsKICAgICAgICBzaXplICs9IGNodW5rLmxlbmd0aDsKICAgICAgICBp
ZiAoc2l6ZSA+IDggKiAxMDI0ICogMTAyNCkgcmVxdWVzdC5kZXN0cm95KG5ldyBFcnJvcignYW5z
d2VyIHRvbyBsYXJnZScpKTsKICAgICAgICBlbHNlIGNodW5rcy5wdXNoKGNodW5rKTsKICAgICAg
fSk7CiAgICAgIHJlc3BvbnNlLm9uKCdlbmQnLCAoKSA9PiB7CiAgICAgICAgY29uc3QgdGV4dCA9
IEJ1ZmZlci5jb25jYXQoY2h1bmtzKS50b1N0cmluZygndXRmOCcpOwogICAgICAgIGNvbnN0IHN0
YXR1cyA9IHJlc3BvbnNlLnN0YXR1c0NvZGUgfHwgMDsKICAgICAgICByZXNvbHZlKHsgb2s6IHN0
YXR1cyA+PSAyMDAgJiYgc3RhdHVzIDwgMzAwLCBzdGF0dXMsIHRleHQ6IGFzeW5jICgpID0+IHRl
eHQgfSk7CiAgICAgIH0pOwogICAgICByZXNwb25zZS5vbignZXJyb3InLCByZWplY3QpOwogICAg
fSk7CiAgICByZXF1ZXN0Lm9uKCdlcnJvcicsIHJlamVjdCk7CiAgICBpZiAoc2lnbmFsKSB7CiAg
ICAgIGNvbnN0IGFib3J0ID0gKCkgPT4gcmVxdWVzdC5kZXN0cm95KE9iamVjdC5hc3NpZ24obmV3
IEVycm9yKCdhYm9ydGVkJyksIHsgbmFtZTogJ0Fib3J0RXJyb3InIH0pKTsKICAgICAgaWYgKHNp
Z25hbC5hYm9ydGVkKSBhYm9ydCgpOwogICAgICBlbHNlIHNpZ25hbC5hZGRFdmVudExpc3RlbmVy
KCdhYm9ydCcsIGFib3J0LCB7IG9uY2U6IHRydWUgfSk7CiAgICB9CiAgICBpZiAoc2VudCkgcmVx
dWVzdC53cml0ZShzZW50KTsKICAgIHJlcXVlc3QuZW5kKCk7CiAgfSk7Cn0KCmZ1bmN0aW9uIGNy
ZWF0ZUdlbWluaShjb25maWcsIHsKICBsb2cgPSAoKSA9PiB7fSwKICBjbGllbnRBZGRyZXNzID0g
KHJlcSkgPT4gcmVxLnNvY2tldC5yZW1vdGVBZGRyZXNzIHx8ICd1bmtub3duJywKICBhbGxvd09y
aWdpbiA9ICgpID0+ICh7ICdhY2Nlc3MtY29udHJvbC1hbGxvdy1vcmlnaW4nOiAnKicgfSksCiAg
ZmV0Y2hJbXBsID0gdHlwZW9mIGdsb2JhbFRoaXMuZmV0Y2ggPT09ICdmdW5jdGlvbicgPyAoLi4u
YXJncykgPT4gZ2xvYmFsVGhpcy5mZXRjaCguLi5hcmdzKSA6IG5vZGVGZXRjaCwKfSA9IHt9KSB7
CiAgY29uc3QgZGlyZWN0b3J5ID0gY29uZmlnLmdlbWluaURpciB8fCAoY29uZmlnLnBhY2tzRGly
ID8gcGF0aC5qb2luKGNvbmZpZy5wYWNrc0RpciwgJ2dlbWluaScpIDogJycpOwogIGNvbnN0IGZp
bGUgPSBkaXJlY3RvcnkgPyBwYXRoLmpvaW4oZGlyZWN0b3J5LCAnZ2VtaW5pLmpzb24nKSA6ICcn
OwogIGNvbnN0IGJhc2UgPSBTdHJpbmcoY29uZmlnLmdlbWluaUFwaUJhc2UgfHwgQVBJKS5yZXBs
YWNlKC9cLyskLywgJycpOwogIGNvbnN0IGdhcCA9IE51bWJlci5pc0Zpbml0ZShjb25maWcuZ2Vt
aW5pR2FwTXMpID8gY29uZmlnLmdlbWluaUdhcE1zIDogR0FQX01TOyAvLyAodGVzdHM6IDApCiAg
Y29uc3QgZmFpbHVyZXMgPSBuZXcgTWFwKCk7IC8vIGNsaWVudCBhZGRyZXNzIC0+IHsgY291bnQs
IHVudGlsIH06IHdyb25nIGNvZGVzIGFuZCBrZXlzCiAgY29uc3QgbGFzdENhbGwgPSBuZXcgTWFw
KCk7IC8vIGNsaWVudCBhZGRyZXNzIC0+IHRpbWUgb2YgaXRzIGxhc3QgY2FsbCAoYW5kIHdoZXRo
ZXIgb25lIGlzIG9uIGl0cyB3YXkpCiAgY29uc3QgYnVzeSA9IG5ldyBTZXQoKTsKICBsZXQgbWlu
dXRlID0gW107IC8vIHRpbWVzIG9mIHRoZSBjYWxscyBpbiB0aGUgbGFzdCBtaW51dGUKICBjb25z
dCB3b3JraW5nID0gbmV3IE1hcCgpOyAvLyBtb2RlbCAtPiB0aGUgZmlyc3Qgb2YgdGhlIHJlcXVl
c3QncyBmb3JtcyBpdCB0b29rIChzZWUgYXNrKQogIGNvbnN0IHNldHRpbmdzID0gbG9hZCgpOwoK
ICBmdW5jdGlvbiBsb2FkKCkgewogICAgY29uc3QgZnJlc2ggPSB7IGFwaUtleTogJycsIGNvZGU6
ICcnLCAuLi5ERUZBVUxUUywgZGF5OiB0b2RheSgpLCBjYWxsczogMCwgZXJyb3JzOiAwLCBsYXN0
OiBudWxsIH07CiAgICBpZiAoIWZpbGUpIHJldHVybiBmcmVzaDsKICAgIGxldCBkYXRhOwogICAg
dHJ5IHsgZGF0YSA9IEpTT04ucGFyc2UoZnMucmVhZEZpbGVTeW5jKGZpbGUsICd1dGY4JykpOyB9
IGNhdGNoIHsgcmV0dXJuIGZyZXNoOyB9CiAgICBpZiAodHlwZW9mIGRhdGEuYXBpS2V5ID09PSAn
c3RyaW5nJyAmJiBLRVkudGVzdChkYXRhLmFwaUtleSkpIGZyZXNoLmFwaUtleSA9IGRhdGEuYXBp
S2V5OwogICAgaWYgKHR5cGVvZiBkYXRhLmNvZGUgPT09ICdzdHJpbmcnICYmIENPREUudGVzdChk
YXRhLmNvZGUpKSBmcmVzaC5jb2RlID0gZGF0YS5jb2RlOwogICAgaWYgKHR5cGVvZiBkYXRhLm1v
ZGVsID09PSAnc3RyaW5nJyAmJiBNT0RFTC50ZXN0KGRhdGEubW9kZWwpKSBmcmVzaC5tb2RlbCA9
IGRhdGEubW9kZWw7CiAgICBpZiAoVEhJTktJTkcuaW5jbHVkZXMoZGF0YS50aGlua2luZykpIGZy
ZXNoLnRoaW5raW5nID0gZGF0YS50aGlua2luZzsKICAgIGZyZXNoLnBlck1pbnV0ZSA9IHdob2xl
KGRhdGEucGVyTWludXRlLCAwLCAxMDAwLCBERUZBVUxUUy5wZXJNaW51dGUpOwogICAgZnJlc2gu
cGVyRGF5ID0gd2hvbGUoZGF0YS5wZXJEYXksIDAsIDEwMDAwMDAsIERFRkFVTFRTLnBlckRheSk7
CiAgICBmcmVzaC5lbmFibGVkID0gZGF0YS5lbmFibGVkICE9PSBmYWxzZTsKICAgIGlmIChkYXRh
LmRheSA9PT0gZnJlc2guZGF5KSB7CiAgICAgIGZyZXNoLmNhbGxzID0gd2hvbGUoZGF0YS5jYWxs
cywgMCwgMWU5LCAwKTsKICAgICAgZnJlc2guZXJyb3JzID0gd2hvbGUoZGF0YS5lcnJvcnMsIDAs
IDFlOSwgMCk7CiAgICB9CiAgICBpZiAoZGF0YS5sYXN0ICYmIHR5cGVvZiBkYXRhLmxhc3QgPT09
ICdvYmplY3QnKSB7CiAgICAgIGZyZXNoLmxhc3QgPSB7IGF0OiBTdHJpbmcoZGF0YS5sYXN0LmF0
IHx8ICcnKS5zbGljZSgwLCA0MCksIG1zOiB3aG9sZShkYXRhLmxhc3QubXMsIDAsIDFlNywgMCks
CiAgICAgICAgZXJyb3I6IFN0cmluZyhkYXRhLmxhc3QuZXJyb3IgfHwgJycpLnNsaWNlKDAsIDMw
MCkgfTsKICAgIH0KICAgIHJldHVybiBmcmVzaDsKICB9CgogIGZ1bmN0aW9uIHNhdmUoKSB7CiAg
ICBpZiAoIWZpbGUpIHJldHVybjsKICAgIGZzLm1rZGlyU3luYyhkaXJlY3RvcnksIHsgcmVjdXJz
aXZlOiB0cnVlLCBtb2RlOiAwbzcwMCB9KTsKICAgIHRyeSB7IGZzLmNobW9kU3luYyhkaXJlY3Rv
cnksIDBvNzAwKTsgfSBjYXRjaCB7IC8qIG5vdCBvdXJzIHRvIGNoYW5nZSAqLyB9CiAgICBjb25z
dCB0ZW1wb3JhcnkgPSBgJHtmaWxlfS50bXBgOwogICAgZnMud3JpdGVGaWxlU3luYyh0ZW1wb3Jh
cnksIEpTT04uc3RyaW5naWZ5KHNldHRpbmdzLCBudWxsLCAxKSwgeyBtb2RlOiAwbzYwMCB9KTsK
ICAgIGZzLmNobW9kU3luYyh0ZW1wb3JhcnksIDBvNjAwKTsKICAgIGZzLnJlbmFtZVN5bmModGVt
cG9yYXJ5LCBmaWxlKTsKICB9CgogIC8vIENhbGxzIGFyZSBjb3VudGVkIGJ5IHRoZSBkYXkgKHRo
ZSBzZXJ2ZXIncyBVVEMgZGF5OyBHb29nbGUncyBvd24gZGF5IG1heSBlbmQgYXQgYW5vdGhlciBo
b3VyKS4KICBmdW5jdGlvbiByb2xsRGF5KCkgewogICAgY29uc3QgZGF5ID0gdG9kYXkoKTsKICAg
IGlmIChzZXR0aW5ncy5kYXkgIT09IGRheSkgewogICAgICBzZXR0aW5ncy5kYXkgPSBkYXk7CiAg
ICAgIHNldHRpbmdzLmNhbGxzID0gMDsKICAgICAgc2V0dGluZ3MuZXJyb3JzID0gMDsKICAgIH0K
ICB9CgogIGZ1bmN0aW9uIGNvdW50ZWQoYWRkcmVzcykgewogICAgY29uc3QgdGltZSA9IERhdGUu
bm93KCk7CiAgICBsZXQgZW50cnkgPSBmYWlsdXJlcy5nZXQoYWRkcmVzcyk7CiAgICBpZiAoIWVu
dHJ5IHx8IGVudHJ5LnVudGlsIDw9IHRpbWUpIHsKICAgICAgZW50cnkgPSB7IGNvdW50OiAwLCB1
bnRpbDogdGltZSArIDM2MDAwMDAgfTsKICAgICAgZmFpbHVyZXMuc2V0KGFkZHJlc3MsIGVudHJ5
KTsKICAgIH0KICAgIHJldHVybiBlbnRyeTsKICB9CgogIGZ1bmN0aW9uIGF1dGhvcml6ZUFkbWlu
KHJlcSkgewogICAgY29uc3QgdHJpZXMgPSBjb3VudGVkKGNsaWVudEFkZHJlc3MocmVxKSk7CiAg
ICBpZiAodHJpZXMuY291bnQgPj0gMzApIHRocm93IG5ldyBBbnN3ZXIoNDI5LCAnU2FpIG3DoyBx
dcOhIG5oaeG7gXUgbOG6p24sIHRo4butIGzhuqFpIHNhdSBt4buZdCBnaeG7nS4nKTsKICAgIGlm
IChjb25maWcuYWRtaW5LZXkgJiYgc2FtZUtleShyZXEuaGVhZGVyc1sneC1hZG1pbi1rZXknXSwg
Y29uZmlnLmFkbWluS2V5KSkgcmV0dXJuOwogICAgdHJpZXMuY291bnQgKz0gMTsKICAgIGlmICgh
Y29uZmlnLmFkbWluS2V5KSB0aHJvdyBuZXcgQW5zd2VyKDQwMywgJ1JlbGF5IGNoxrBhIGPDsyBB
RE1JTl9LRVkgKGNo4bqheSBs4bqhaSBpbnN0YWxsLXZwcy5zaCkuJyk7CiAgICB0aHJvdyBuZXcg
QW5zd2VyKDQwMSwgJ1NhaSBtw6MgcXXhuqNuIHRy4buLIChBRE1JTl9LRVkpLicpOwogIH0KCiAg
ZnVuY3Rpb24gYXV0aG9yaXplUGxheWVyKHJlcSkgewogICAgY29uc3QgdHJpZXMgPSBjb3VudGVk
KGNsaWVudEFkZHJlc3MocmVxKSk7CiAgICBpZiAodHJpZXMuY291bnQgPj0gMzApIHRocm93IG5l
dyBBbnN3ZXIoNDI5LCAnU2FpIG3DoyBHZW1pbmkgcXXDoSBuaGnhu4F1IGzhuqduLCB0aOG7rSBs
4bqhaSBzYXUgbeG7mXQgZ2nhu50uJyk7CiAgICBpZiAoc2V0dGluZ3MuY29kZSAmJiBzYW1lS2V5
KHJlcS5oZWFkZXJzWyd4LWdlbWluaS1jb2RlJ10sIHNldHRpbmdzLmNvZGUpKSByZXR1cm47CiAg
ICBpZiAoY29uZmlnLmFkbWluS2V5ICYmIHNhbWVLZXkocmVxLmhlYWRlcnNbJ3gtYWRtaW4ta2V5
J10sIGNvbmZpZy5hZG1pbktleSkpIHJldHVybjsKICAgIHRyaWVzLmNvdW50ICs9IDE7CiAgICBp
ZiAoIXNldHRpbmdzLmNvZGUpIHRocm93IG5ldyBBbnN3ZXIoNDAzLCAnUmVsYXkgY2jGsGEgYuG6
rXQgR2VtaW5pOiBjaOG7pyByZWxheSDEkeG6t3Qga2jDs2Eg4bufIHRyYW5nIC9nZW1pbmkuJyk7
CiAgICB0aHJvdyBuZXcgQW5zd2VyKDQwMSwgJ1NhaSBtw6MgR2VtaW5pOiBs4bqleSBtw6Mg4buf
IHRyYW5nIC9nZW1pbmkgY+G7p2EgcmVsYXkuJyk7CiAgfQoKICBmdW5jdGlvbiByZWFkQm9keShy
ZXEsIGxpbWl0KSB7CiAgICByZXR1cm4gbmV3IFByb21pc2UoKHJlc29sdmUsIHJlamVjdCkgPT4g
ewogICAgICBjb25zdCBkZWNsYXJlZCA9IE51bWJlcihyZXEuaGVhZGVyc1snY29udGVudC1sZW5n
dGgnXSB8fCAwKTsKICAgICAgaWYgKGRlY2xhcmVkID4gbGltaXQpIHsKICAgICAgICByZXEucmVz
dW1lKCk7CiAgICAgICAgcmVqZWN0KG5ldyBBbnN3ZXIoNDEzLCBgUXXDoSBs4bubbiAodOG7kWkg
xJFhICR7TWF0aC5yb3VuZChsaW1pdCAvIDEwMjQpfSBLQikuYCkpOwogICAgICAgIHJldHVybjsK
ICAgICAgfQogICAgICBjb25zdCBjaHVua3MgPSBbXTsKICAgICAgbGV0IHNpemUgPSAwOwogICAg
ICBsZXQgb3ZlciA9IGZhbHNlOwogICAgICByZXEub24oJ2RhdGEnLCAoY2h1bmspID0+IHsKICAg
ICAgICBzaXplICs9IGNodW5rLmxlbmd0aDsKICAgICAgICBpZiAoc2l6ZSA+IGxpbWl0KSBvdmVy
ID0gdHJ1ZTsKICAgICAgICBpZiAoIW92ZXIpIGNodW5rcy5wdXNoKGNodW5rKTsKICAgICAgfSk7
CiAgICAgIHJlcS5vbignZW5kJywgKCkgPT4gKG92ZXIgPyByZWplY3QobmV3IEFuc3dlcig0MTMs
IGBRdcOhIGzhu5tuICh04buRaSDEkWEgJHtNYXRoLnJvdW5kKGxpbWl0IC8gMTAyNCl9IEtCKS5g
KSkKICAgICAgICA6IHJlc29sdmUoQnVmZmVyLmNvbmNhdChjaHVua3MpKSkpOwogICAgICByZXEu
b24oJ2Vycm9yJywgcmVqZWN0KTsKICAgIH0pOwogIH0KCiAgYXN5bmMgZnVuY3Rpb24gcmVhZEpz
b24ocmVxLCBsaW1pdCkgewogICAgY29uc3QgdGV4dCA9IChhd2FpdCByZWFkQm9keShyZXEsIGxp
bWl0KSkudG9TdHJpbmcoJ3V0ZjgnKTsKICAgIGlmICghdGV4dCkgcmV0dXJuIHt9OwogICAgY29u
c3QgYm9keSA9IEpTT04ucGFyc2UodGV4dCk7CiAgICBpZiAoIWJvZHkgfHwgdHlwZW9mIGJvZHkg
IT09ICdvYmplY3QnIHx8IEFycmF5LmlzQXJyYXkoYm9keSkpIHRocm93IG5ldyBBbnN3ZXIoNDAw
LCAnWcOqdSBj4bqndSBo4buPbmcuJyk7CiAgICByZXR1cm4gYm9keTsKICB9CgogIGZ1bmN0aW9u
IGpzb24ocmVzLCBzdGF0dXMsIGJvZHksIGhlYWRlcnMgPSB7fSkgewogICAgcmVzLndyaXRlSGVh
ZChzdGF0dXMsIHsgJ2NvbnRlbnQtdHlwZSc6ICdhcHBsaWNhdGlvbi9qc29uOyBjaGFyc2V0PXV0
Zi04JywgJ2NhY2hlLWNvbnRyb2wnOiAnbm8tc3RvcmUnLCAuLi5oZWFkZXJzIH0pOwogICAgcmVz
LmVuZChKU09OLnN0cmluZ2lmeShib2R5KSk7CiAgfQoKICAvLyBOZXZlciB0aGUga2V5IGluIHdo
YXQgaXMgc2hvd24gb3IgbG9nZ2VkLgogIGZ1bmN0aW9uIHNjcnViKHRleHQpIHsKICAgIGxldCBj
bGVhbiA9IFN0cmluZyh0ZXh0IHx8ICcnKTsKICAgIGlmIChzZXR0aW5ncy5hcGlLZXkpIGNsZWFu
ID0gY2xlYW4uc3BsaXQoc2V0dGluZ3MuYXBpS2V5KS5qb2luKCfigKYnKTsKICAgIHJldHVybiBj
bGVhbi5yZXBsYWNlKC9rZXk9W0EtWmEtejAtOV8tXXsxMCx9L2csICdrZXk94oCmJykuc2xpY2Uo
MCwgMzAwKTsKICB9CgogIGZ1bmN0aW9uIGRlc2NyaWJlKCkgewogICAgcm9sbERheSgpOwogICAg
cmV0dXJuIHsKICAgICAgY29uZmlndXJlZDogQm9vbGVhbihzZXR0aW5ncy5hcGlLZXkpLAogICAg
ICBrZXlFbmQ6IHNldHRpbmdzLmFwaUtleSA/IHNldHRpbmdzLmFwaUtleS5zbGljZSgtNCkgOiAn
JywKICAgICAgbW9kZWw6IHNldHRpbmdzLm1vZGVsLAogICAgICB0aGlua2luZzogc2V0dGluZ3Mu
dGhpbmtpbmcsCiAgICAgIHBlck1pbnV0ZTogc2V0dGluZ3MucGVyTWludXRlLAogICAgICBwZXJE
YXk6IHNldHRpbmdzLnBlckRheSwKICAgICAgZW5hYmxlZDogc2V0dGluZ3MuZW5hYmxlZCwKICAg
ICAgY29kZTogc2V0dGluZ3MuY29kZSwKICAgICAgY2FsbHM6IHNldHRpbmdzLmNhbGxzLAogICAg
ICBlcnJvcnM6IHNldHRpbmdzLmVycm9ycywKICAgICAgbGFzdDogc2V0dGluZ3MubGFzdCwKICAg
ICAgc3RvcmVkOiBCb29sZWFuKGZpbGUpLAogICAgICBzdWdnZXN0ZWQ6IFNVR0dFU1RFRCwKICAg
IH07CiAgfQoKICBhc3luYyBmdW5jdGlvbiB3aXRoVGltZW91dCh1cmwsIG9wdGlvbnMpIHsKICAg
IGNvbnN0IGNvbnRyb2xsZXIgPSBuZXcgQWJvcnRDb250cm9sbGVyKCk7CiAgICBjb25zdCB0aW1l
ciA9IHNldFRpbWVvdXQoKCkgPT4gY29udHJvbGxlci5hYm9ydCgpLCBUSU1FT1VUX01TKTsKICAg
IHRyeSB7CiAgICAgIHJldHVybiBhd2FpdCBmZXRjaEltcGwodXJsLCB7IC4uLm9wdGlvbnMsIHNp
Z25hbDogY29udHJvbGxlci5zaWduYWwgfSk7CiAgICB9IGNhdGNoIChlcnJvcikgewogICAgICBp
ZiAoY29udHJvbGxlci5zaWduYWwuYWJvcnRlZCkgdGhyb3cgbmV3IEFuc3dlcig1MDQsIGBHZW1p
bmkga2jDtG5nIHRy4bqjIGzhu51pIHNhdSAke1RJTUVPVVRfTVMgLyAxMDAwfSBnacOieS5gKTsK
ICAgICAgdGhyb3cgbmV3IEFuc3dlcig1MDIsIGBLaMO0bmcgZ+G7jWkgxJHGsOG7o2MgR2VtaW5p
OiAke3NjcnViKGVycm9yICYmIGVycm9yLm1lc3NhZ2UpfWApOwogICAgfSBmaW5hbGx5IHsKICAg
ICAgY2xlYXJUaW1lb3V0KHRpbWVyKTsKICAgIH0KICB9CgogIGZ1bmN0aW9uIHVwc3RyZWFtRXJy
b3Ioc3RhdHVzLCBkYXRhLCBtb2RlbCkgewogICAgY29uc3QgbWVzc2FnZSA9IHNjcnViKChkYXRh
ICYmIGRhdGEuZXJyb3IgJiYgZGF0YS5lcnJvci5tZXNzYWdlKSB8fCAnJyk7CiAgICBpZiAoc3Rh
dHVzID09PSA0MDAgJiYgL2FwaSBrZXkvaS50ZXN0KG1lc3NhZ2UpKSByZXR1cm4gbmV3IEFuc3dl
cig1MDIsICdLaMOzYSBHZW1pbmkgQVBJIGtow7RuZyDEkcO6bmcgKMSR4bq3dCBs4bqhaSDhu58g
dHJhbmcgL2dlbWluaSkuJyk7CiAgICBpZiAoc3RhdHVzID09PSA0MDEgfHwgc3RhdHVzID09PSA0
MDMpIHsKICAgICAgcmV0dXJuIG5ldyBBbnN3ZXIoNTAyLCBgS2jDs2EgR2VtaW5pIEFQSSBraMO0
bmcgZMO5bmcgxJHGsOG7o2MgKEhUVFAgJHtzdGF0dXN9JHttZXNzYWdlID8gYDogJHttZXNzYWdl
fWAgOiAnJ30pLiBLaeG7g20gdHJhIGtow7NhIOG7nyB0cmFuZyAvZ2VtaW5pLmApOwogICAgfQog
ICAgaWYgKHN0YXR1cyA9PT0gNDA0KSByZXR1cm4gbmV3IEFuc3dlcig1MDIsIGBHZW1pbmkga2jD
tG5nIGPDsyBtb2RlbCAke21vZGVsfSAoxJHhu5VpIG1vZGVsIOG7nyB0cmFuZyAvZ2VtaW5pKS5g
KTsKICAgIGlmIChzdGF0dXMgPT09IDQyOSkgewogICAgICByZXR1cm4gbmV3IEFuc3dlcig0Mjks
IGBHZW1pbmkgYsOhbyBo4bq/dCBsxrDhu6N0IGPhu6dhIGtow7NhIChIVFRQIDQyOSR7bWVzc2Fn
ZSA/IGA6ICR7bWVzc2FnZX1gIDogJyd9KS4gxJDhu6NpIG3hu5l0IGzDoXQgaGF5IMSR4buVaSBt
b2RlbC5gLCB7IHJldHJ5TXM6IDMwMDAwIH0pOwogICAgfQogICAgaWYgKHN0YXR1cyA9PT0gNDAw
KSByZXR1cm4gbmV3IEFuc3dlcig1MDIsIGBHZW1pbmkga2jDtG5nIG5o4bqtbiB5w6p1IGPhuqd1
IChIVFRQIDQwMCR7bWVzc2FnZSA/IGA6ICR7bWVzc2FnZX1gIDogJyd9KS5gKTsKICAgIHJldHVy
biBuZXcgQW5zd2VyKDUwMiwgYEdlbWluaSDEkWFuZyBs4buXaSAoSFRUUCAke3N0YXR1c30ke21l
c3NhZ2UgPyBgOiAke21lc3NhZ2V9YCA6ICcnfSksIHRo4butIGzhuqFpIHNhdS5gKTsKICB9Cgog
IC8vIFRoZSByZXF1ZXN0J3MgZm9ybXMsIHRyaWVkIGluIHR1cm4gd2hpbGUgR2VtaW5pIGFuc3dl
cnMgNDAwIChhIG1vZGVsIHdpdGhvdXQgdGhhdCBzZXR0aW5nKTogdGhlIEpTT04gc2NoZW1hIGFu
ZAogIC8vIHRoZSB0aGlua2luZyBsZXZlbCwgdGhlbiBKU09OIGFsb25lLCB0aGVuIHBsYWluIHRl
eHQgKHRoZSBwYWdlIHJlYWRzIEpTT04gb3V0IG9mIGl0KS4gVGhlIGZvcm0gYSBtb2RlbCB0b29r
IGlzCiAgLy8gcmVtZW1iZXJlZC4KICBmdW5jdGlvbiBmb3JtcyhzY2hlbWEpIHsKICAgIGNvbnN0
IGxpc3QgPSBbXTsKICAgIGNvbnN0IHRoaW5raW5nID0gc2V0dGluZ3MudGhpbmtpbmcgPyB7IHRo
aW5raW5nQ29uZmlnOiB7IHRoaW5raW5nTGV2ZWw6IHNldHRpbmdzLnRoaW5raW5nIH0gfSA6IHt9
OwogICAgaWYgKHNjaGVtYSkgbGlzdC5wdXNoKHsgcmVzcG9uc2VNaW1lVHlwZTogJ2FwcGxpY2F0
aW9uL2pzb24nLCByZXNwb25zZUpzb25TY2hlbWE6IHNjaGVtYSwgbWF4T3V0cHV0VG9rZW5zOiBP
VVRQVVRfVE9LRU5TLCAuLi50aGlua2luZyB9KTsKICAgIGxpc3QucHVzaCh7IHJlc3BvbnNlTWlt
ZVR5cGU6ICdhcHBsaWNhdGlvbi9qc29uJywgbWF4T3V0cHV0VG9rZW5zOiBPVVRQVVRfVE9LRU5T
LCAuLi50aGlua2luZyB9KTsKICAgIGlmIChzZXR0aW5ncy50aGlua2luZykgbGlzdC5wdXNoKHsg
cmVzcG9uc2VNaW1lVHlwZTogJ2FwcGxpY2F0aW9uL2pzb24nLCBtYXhPdXRwdXRUb2tlbnM6IE9V
VFBVVF9UT0tFTlMgfSk7CiAgICBsaXN0LnB1c2goeyBtYXhPdXRwdXRUb2tlbnM6IE9VVFBVVF9U
T0tFTlMgfSk7CiAgICByZXR1cm4gbGlzdDsKICB9CgogIGFzeW5jIGZ1bmN0aW9uIGFzayh7IHN5
c3RlbSwgcHJvbXB0LCBzY2hlbWEgfSkgewogICAgaWYgKCFzZXR0aW5ncy5hcGlLZXkpIHRocm93
IG5ldyBBbnN3ZXIoNTAzLCAnUmVsYXkgY2jGsGEgY8OzIGtow7NhIEdlbWluaSBBUEk6IGNo4bun
IHJlbGF5IMSR4bq3dCDhu58gdHJhbmcgL2dlbWluaS4nKTsKICAgIGNvbnN0IG1vZGVsID0gc2V0
dGluZ3MubW9kZWw7CiAgICBjb25zdCB1cmwgPSBgJHtiYXNlfS9tb2RlbHMvJHtlbmNvZGVVUklD
b21wb25lbnQobW9kZWwpfTpnZW5lcmF0ZUNvbnRlbnRgOwogICAgY29uc3QgbGlzdCA9IGZvcm1z
KHNjaGVtYSk7CiAgICBjb25zdCBrZXkgPSBgJHttb2RlbH0gJHtzZXR0aW5ncy50aGlua2luZ30g
JHtzY2hlbWEgPyAxIDogMH1gOwogICAgY29uc3Qgc3RhcnRlZCA9IERhdGUubm93KCk7CiAgICBs
ZXQgZGF0YSA9IG51bGw7CiAgICBmb3IgKGxldCBhdCA9IHdvcmtpbmcuZ2V0KGtleSkgfHwgMDsg
YXQgPCBsaXN0Lmxlbmd0aDsgYXQgKz0gMSkgewogICAgICBjb25zdCBib2R5ID0geyBjb250ZW50
czogW3sgcm9sZTogJ3VzZXInLCBwYXJ0czogW3sgdGV4dDogcHJvbXB0IH1dIH1dLCBnZW5lcmF0
aW9uQ29uZmlnOiBsaXN0W2F0XSB9OwogICAgICBpZiAoc3lzdGVtKSBib2R5LnN5c3RlbUluc3Ry
dWN0aW9uID0geyBwYXJ0czogW3sgdGV4dDogc3lzdGVtIH1dIH07CiAgICAgIGNvbnN0IHJlc3Bv
bnNlID0gYXdhaXQgd2l0aFRpbWVvdXQodXJsLCB7CiAgICAgICAgbWV0aG9kOiAnUE9TVCcsCiAg
ICAgICAgaGVhZGVyczogeyAnY29udGVudC10eXBlJzogJ2FwcGxpY2F0aW9uL2pzb24nLCAneC1n
b29nLWFwaS1rZXknOiBzZXR0aW5ncy5hcGlLZXkgfSwKICAgICAgICBib2R5OiBKU09OLnN0cmlu
Z2lmeShib2R5KSwKICAgICAgfSk7CiAgICAgIGNvbnN0IHRleHQgPSBhd2FpdCByZXNwb25zZS50
ZXh0KCk7CiAgICAgIHRyeSB7IGRhdGEgPSBKU09OLnBhcnNlKHRleHQpOyB9IGNhdGNoIHsgZGF0
YSA9IG51bGw7IH0KICAgICAgaWYgKHJlc3BvbnNlLm9rKSB7CiAgICAgICAgd29ya2luZy5zZXQo
a2V5LCBhdCk7CiAgICAgICAgYnJlYWs7CiAgICAgIH0KICAgICAgY29uc3QgbWVzc2FnZSA9IChk
YXRhICYmIGRhdGEuZXJyb3IgJiYgZGF0YS5lcnJvci5tZXNzYWdlKSB8fCAnJzsKICAgICAgaWYg
KHJlc3BvbnNlLnN0YXR1cyA9PT0gNDAwICYmIGF0ICsgMSA8IGxpc3QubGVuZ3RoICYmICEvYXBp
IGtleS9pLnRlc3QobWVzc2FnZSkpIGNvbnRpbnVlOwogICAgICB0aHJvdyB1cHN0cmVhbUVycm9y
KHJlc3BvbnNlLnN0YXR1cywgZGF0YSwgbW9kZWwpOwogICAgfQogICAgY29uc3QgY2FuZGlkYXRl
ID0gZGF0YSAmJiBBcnJheS5pc0FycmF5KGRhdGEuY2FuZGlkYXRlcykgPyBkYXRhLmNhbmRpZGF0
ZXNbMF0gOiBudWxsOwogICAgY29uc3QgcGFydHMgPSBjYW5kaWRhdGUgJiYgY2FuZGlkYXRlLmNv
bnRlbnQgJiYgQXJyYXkuaXNBcnJheShjYW5kaWRhdGUuY29udGVudC5wYXJ0cykgPyBjYW5kaWRh
dGUuY29udGVudC5wYXJ0cyA6IFtdOwogICAgY29uc3QgYW5zd2VyID0gcGFydHMuZmlsdGVyKChw
YXJ0KSA9PiBwYXJ0ICYmIHR5cGVvZiBwYXJ0LnRleHQgPT09ICdzdHJpbmcnICYmICFwYXJ0LnRo
b3VnaHQpLm1hcCgocGFydCkgPT4gcGFydC50ZXh0KS5qb2luKCcnKTsKICAgIGlmICghYW5zd2Vy
KSB7CiAgICAgIGNvbnN0IGJsb2NrZWQgPSBkYXRhICYmIGRhdGEucHJvbXB0RmVlZGJhY2sgJiYg
ZGF0YS5wcm9tcHRGZWVkYmFjay5ibG9ja1JlYXNvbjsKICAgICAgY29uc3QgcmVhc29uID0gYmxv
Y2tlZCB8fCAoY2FuZGlkYXRlICYmIGNhbmRpZGF0ZS5maW5pc2hSZWFzb24pIHx8ICdraMO0bmcg
Y8OzIGNo4buvJzsKICAgICAgdGhyb3cgbmV3IEFuc3dlcig1MDIsIGBHZW1pbmkga2jDtG5nIHRy
4bqjIGzhu51pICgke3NjcnViKHJlYXNvbil9KS5gKTsKICAgIH0KICAgIHJldHVybiB7IHRleHQ6
IGFuc3dlci5zbGljZSgwLCAxNjAwMCksIG1zOiBEYXRlLm5vdygpIC0gc3RhcnRlZCwgbW9kZWwg
fTsKICB9CgogIGZ1bmN0aW9uIG5vdGUocmVzdWx0LCBlcnJvcikgewogICAgcm9sbERheSgpOwog
ICAgc2V0dGluZ3MuY2FsbHMgKz0gMTsKICAgIGlmIChlcnJvcikgc2V0dGluZ3MuZXJyb3JzICs9
IDE7CiAgICBzZXR0aW5ncy5sYXN0ID0geyBhdDogbmV3IERhdGUoKS50b0lTT1N0cmluZygpLCBt
czogcmVzdWx0ID8gcmVzdWx0Lm1zIDogMCwgZXJyb3I6IGVycm9yID8gc2NydWIoZXJyb3IubWVz
c2FnZSkgOiAnJyB9OwogICAgdHJ5IHsgc2F2ZSgpOyB9IGNhdGNoIChwcm9ibGVtKSB7IGxvZygn
Z2VtaW5pOiBjYW5ub3Qgc2F2ZScsIHByb2JsZW0gJiYgcHJvYmxlbS5tZXNzYWdlKTsgfQogIH0K
CiAgLy8gVGhlIGxpbWl0czogb25lIGNhbGwgYXQgYSB0aW1lIGFuZCBhIHBhdXNlIGJldHdlZW4g
dHdvIGZyb20gb25lIGFkZHJlc3MsIHRoZSBjYWxscyBhIG1pbnV0ZSBhbmQgYSBkYXkuCiAgZnVu
Y3Rpb24gYWRtaXQoYWRkcmVzcykgewogICAgcm9sbERheSgpOwogICAgY29uc3QgdGltZSA9IERh
dGUubm93KCk7CiAgICBpZiAoYnVzeS5oYXMoYWRkcmVzcykpIHRocm93IG5ldyBBbnN3ZXIoNDI5
LCAnxJBhbmcgY2jhu50gR2VtaW5pIHRy4bqjIGzhu51pIGPDonUgdHLGsOG7m2MuJywgeyByZXRy
eU1zOiAxMDAwIH0pOwogICAgY29uc3QgcHJldmlvdXMgPSBsYXN0Q2FsbC5nZXQoYWRkcmVzcykg
fHwgMDsKICAgIGlmICh0aW1lIC0gcHJldmlvdXMgPCBnYXApIHRocm93IG5ldyBBbnN3ZXIoNDI5
LCAnSOG7j2kgR2VtaW5pIGNo4bqtbSBs4bqhaSBt4buZdCBjaMO6dC4nLCB7IHJldHJ5TXM6IGdh
cCAtICh0aW1lIC0gcHJldmlvdXMpIH0pOwogICAgbWludXRlID0gbWludXRlLmZpbHRlcigoYXQp
ID0+IHRpbWUgLSBhdCA8IDYwMDAwKTsKICAgIGlmIChzZXR0aW5ncy5wZXJNaW51dGUgJiYgbWlu
dXRlLmxlbmd0aCA+PSBzZXR0aW5ncy5wZXJNaW51dGUpIHsKICAgICAgdGhyb3cgbmV3IEFuc3dl
cig0MjksIGDEkMOjIHThu5tpIGdp4bubaSBo4bqhbiAke3NldHRpbmdzLnBlck1pbnV0ZX0gbOG6
p24gbeG7mXQgcGjDunQgKHRyYW5nIC9nZW1pbmkpLmAsIHsgcmV0cnlNczogNjAwMDAgLSAodGlt
ZSAtIG1pbnV0ZVswXSkgfSk7CiAgICB9CiAgICBpZiAoc2V0dGluZ3MucGVyRGF5ICYmIHNldHRp
bmdzLmNhbGxzID49IHNldHRpbmdzLnBlckRheSkgewogICAgICB0aHJvdyBuZXcgQW5zd2VyKDQy
OSwgYEjDtG0gbmF5IMSRw6MgaOG7j2kgR2VtaW5pICR7c2V0dGluZ3MuY2FsbHN9IGzhuqduLCB0
4bubaSBnaeG7m2kgaOG6oW4gbeG7mXQgbmfDoHkgKHRyYW5nIC9nZW1pbmkpLmAsIHsgcmV0cnlN
czogMzYwMDAwMCB9KTsKICAgIH0KICAgIG1pbnV0ZS5wdXNoKHRpbWUpOwogICAgbGFzdENhbGwu
c2V0KGFkZHJlc3MsIHRpbWUpOwogICAgYnVzeS5hZGQoYWRkcmVzcyk7CiAgfQoKICBhc3luYyBm
dW5jdGlvbiByb3V0ZShyZXEsIHJlcywgd2hhdCkgewogICAgY29uc3QgbWV0aG9kID0gcmVxLm1l
dGhvZDsKICAgIGlmICh3aGF0ID09PSAncGxhbicpIHsKICAgICAgY29uc3QgY29ycyA9IGFsbG93
T3JpZ2luKHJlcSk7CiAgICAgIGlmIChtZXRob2QgPT09ICdPUFRJT05TJykgewogICAgICAgIHJl
cy53cml0ZUhlYWQoMjA0LCB7IC4uLmNvcnMsICdhY2Nlc3MtY29udHJvbC1hbGxvdy1tZXRob2Rz
JzogJ1BPU1QsIE9QVElPTlMnLAogICAgICAgICAgJ2FjY2Vzcy1jb250cm9sLWFsbG93LWhlYWRl
cnMnOiAnY29udGVudC10eXBlLCB4LWdlbWluaS1jb2RlJywgJ2FjY2Vzcy1jb250cm9sLW1heC1h
Z2UnOiAnNjAwJyB9KTsKICAgICAgICByZXMuZW5kKCk7CiAgICAgICAgcmV0dXJuOwogICAgICB9
CiAgICAgIGlmIChtZXRob2QgIT09ICdQT1NUJykgdGhyb3cgbmV3IEFuc3dlcig0MDUsICdDaOG7
iSBuaOG6rW4gUE9TVC4nKTsKICAgICAgYXV0aG9yaXplUGxheWVyKHJlcSk7CiAgICAgIGlmICgh
c2V0dGluZ3MuZW5hYmxlZCkgdGhyb3cgbmV3IEFuc3dlcig0MDMsICdDaOG7pyByZWxheSDEkWFu
ZyB04bqvdCBHZW1pbmkgKHRyYW5nIC9nZW1pbmkpLicpOwogICAgICBpZiAoIXNldHRpbmdzLmFw
aUtleSkgdGhyb3cgbmV3IEFuc3dlcig1MDMsICdSZWxheSBjaMawYSBjw7Mga2jDs2EgR2VtaW5p
IEFQSTogY2jhu6cgcmVsYXkgxJHhurd0IOG7nyB0cmFuZyAvZ2VtaW5pLicpOwogICAgICBjb25z
dCBib2R5ID0gYXdhaXQgcmVhZEpzb24ocmVxLCBSRVFVRVNUX0xJTUlUKTsKICAgICAgY29uc3Qg
c3lzdGVtID0gdHlwZW9mIGJvZHkuc3lzdGVtID09PSAnc3RyaW5nJyA/IGJvZHkuc3lzdGVtIDog
Jyc7CiAgICAgIGNvbnN0IHByb21wdCA9IHR5cGVvZiBib2R5LnByb21wdCA9PT0gJ3N0cmluZycg
PyBib2R5LnByb21wdCA6ICcnOwogICAgICBpZiAoIXByb21wdCkgdGhyb3cgbmV3IEFuc3dlcig0
MDAsICdUaGnhur91IHTDrG5oIGjDrG5oIHRy4bqtbiDEkeG6pXUgKHByb21wdCkuJyk7CiAgICAg
IGlmIChzeXN0ZW0ubGVuZ3RoID4gU1lTVEVNX0xJTUlUIHx8IHByb21wdC5sZW5ndGggPiBQUk9N
UFRfTElNSVQpIHRocm93IG5ldyBBbnN3ZXIoNDEzLCAnVMOsbmggaMOsbmggdHLhuq1uIMSR4bql
dSBxdcOhIGTDoGkuJyk7CiAgICAgIGxldCBzY2hlbWEgPSBudWxsOwogICAgICBpZiAoYm9keS5z
Y2hlbWEgJiYgdHlwZW9mIGJvZHkuc2NoZW1hID09PSAnb2JqZWN0JyAmJiAhQXJyYXkuaXNBcnJh
eShib2R5LnNjaGVtYSkpIHsKICAgICAgICBpZiAoSlNPTi5zdHJpbmdpZnkoYm9keS5zY2hlbWEp
Lmxlbmd0aCA+IFNDSEVNQV9MSU1JVCkgdGhyb3cgbmV3IEFuc3dlcig0MTMsICdTY2hlbWEgcXXD
oSBkw6BpLicpOwogICAgICAgIHNjaGVtYSA9IGJvZHkuc2NoZW1hOwogICAgICB9CiAgICAgIGNv
bnN0IGFkZHJlc3MgPSBjbGllbnRBZGRyZXNzKHJlcSk7CiAgICAgIGFkbWl0KGFkZHJlc3MpOwog
ICAgICBsZXQgcmVzdWx0OwogICAgICB0cnkgewogICAgICAgIHJlc3VsdCA9IGF3YWl0IGFzayh7
IHN5c3RlbSwgcHJvbXB0LCBzY2hlbWEgfSk7CiAgICAgICAgbm90ZShyZXN1bHQsIG51bGwpOwog
ICAgICB9IGNhdGNoIChlcnJvcikgewogICAgICAgIG5vdGUobnVsbCwgZXJyb3IpOwogICAgICAg
IHRocm93IGVycm9yOwogICAgICB9IGZpbmFsbHkgewogICAgICAgIGJ1c3kuZGVsZXRlKGFkZHJl
c3MpOwogICAgICB9CiAgICAgIGpzb24ocmVzLCAyMDAsIHJlc3VsdCwgY29ycyk7CiAgICAgIHJl
dHVybjsKICAgIH0KICAgIGF1dGhvcml6ZUFkbWluKHJlcSk7CiAgICBpZiAod2hhdCA9PT0gJ3Ry
YW5nLXRoYWknICYmIG1ldGhvZCA9PT0gJ0dFVCcpIHsKICAgICAganNvbihyZXMsIDIwMCwgZGVz
Y3JpYmUoKSk7CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmICh3aGF0ID09PSAnY2FpLWRhdCcg
JiYgbWV0aG9kID09PSAnUFVUJykgewogICAgICBjb25zdCBib2R5ID0gYXdhaXQgcmVhZEpzb24o
cmVxLCA4ICogMTAyNCk7CiAgICAgIGlmICh0eXBlb2YgYm9keS5hcGlLZXkgPT09ICdzdHJpbmcn
ICYmIGJvZHkuYXBpS2V5LnRyaW0oKSkgewogICAgICAgIGNvbnN0IGtleSA9IGJvZHkuYXBpS2V5
LnRyaW0oKTsKICAgICAgICBpZiAoIUtFWS50ZXN0KGtleSkpIHRocm93IG5ldyBBbnN3ZXIoNDAw
LCAnS2jDs2EgR2VtaW5pIEFQSSBraMO0bmcgZ2nhu5FuZyBraMOzYSB0aOG6rXQgKGTDoW4gbOG6
oWksIGtow7RuZyBjw7MgZOG6pXUgY8OhY2gpLicpOwogICAgICAgIHNldHRpbmdzLmFwaUtleSA9
IGtleTsKICAgICAgICB3b3JraW5nLmNsZWFyKCk7CiAgICAgIH0KICAgICAgaWYgKGJvZHkuY2xl
YXJLZXkgPT09IHRydWUpIHNldHRpbmdzLmFwaUtleSA9ICcnOwogICAgICBpZiAoYm9keS5tb2Rl
bCAhPT0gdW5kZWZpbmVkKSB7CiAgICAgICAgY29uc3QgbW9kZWwgPSBTdHJpbmcoYm9keS5tb2Rl
bCkudHJpbSgpLnJlcGxhY2UoL15tb2RlbHNcLy8sICcnKTsKICAgICAgICBpZiAoIU1PREVMLnRl
c3QobW9kZWwpKSB0aHJvdyBuZXcgQW5zd2VyKDQwMCwgJ1TDqm4gbW9kZWwga2jDtG5nIGjhu6Nw
IGzhu4cgKHbDrSBk4bulIGdlbWluaS0zLjUtZmxhc2gtbGl0ZSkuJyk7CiAgICAgICAgc2V0dGlu
Z3MubW9kZWwgPSBtb2RlbDsKICAgICAgfQogICAgICBpZiAoYm9keS50aGlua2luZyAhPT0gdW5k
ZWZpbmVkKSB7CiAgICAgICAgaWYgKCFUSElOS0lORy5pbmNsdWRlcyhib2R5LnRoaW5raW5nKSkg
dGhyb3cgbmV3IEFuc3dlcig0MDAsICdN4bupYyBzdXkgbmdoxKkga2jDtG5nIGjhu6NwIGzhu4cu
Jyk7CiAgICAgICAgc2V0dGluZ3MudGhpbmtpbmcgPSBib2R5LnRoaW5raW5nOwogICAgICB9CiAg
ICAgIGlmIChib2R5LnBlck1pbnV0ZSAhPT0gdW5kZWZpbmVkKSBzZXR0aW5ncy5wZXJNaW51dGUg
PSB3aG9sZShib2R5LnBlck1pbnV0ZSwgMCwgMTAwMCwgc2V0dGluZ3MucGVyTWludXRlKTsKICAg
ICAgaWYgKGJvZHkucGVyRGF5ICE9PSB1bmRlZmluZWQpIHNldHRpbmdzLnBlckRheSA9IHdob2xl
KGJvZHkucGVyRGF5LCAwLCAxMDAwMDAwLCBzZXR0aW5ncy5wZXJEYXkpOwogICAgICBpZiAoYm9k
eS5lbmFibGVkICE9PSB1bmRlZmluZWQpIHNldHRpbmdzLmVuYWJsZWQgPSBCb29sZWFuKGJvZHku
ZW5hYmxlZCk7CiAgICAgIGlmICghc2V0dGluZ3MuY29kZSkgc2V0dGluZ3MuY29kZSA9IG5ld0Nv
ZGUoKTsKICAgICAgc2F2ZSgpOwogICAgICBsb2coYGdlbWluaTogc2V0dGluZ3MgKG1vZGVsICR7
c2V0dGluZ3MubW9kZWx9LCBrZXkgJHtzZXR0aW5ncy5hcGlLZXkgPyAnc2V0JyA6ICdub25lJ30p
YCk7CiAgICAgIGpzb24ocmVzLCAyMDAsIGRlc2NyaWJlKCkpOwogICAgICByZXR1cm47CiAgICB9
CiAgICBpZiAod2hhdCA9PT0gJ2RvaS1tYScgJiYgbWV0aG9kID09PSAnUE9TVCcpIHsKICAgICAg
c2V0dGluZ3MuY29kZSA9IG5ld0NvZGUoKTsKICAgICAgc2F2ZSgpOwogICAgICBqc29uKHJlcywg
MjAwLCBkZXNjcmliZSgpKTsKICAgICAgcmV0dXJuOwogICAgfQogICAgaWYgKHdoYXQgPT09ICdt
b2RlbHMnICYmIG1ldGhvZCA9PT0gJ0dFVCcpIHsKICAgICAgaWYgKCFzZXR0aW5ncy5hcGlLZXkp
IHRocm93IG5ldyBBbnN3ZXIoNDAwLCAnQ2jGsGEgY8OzIGtow7NhIEdlbWluaSBBUEkuJyk7CiAg
ICAgIGNvbnN0IG5hbWVzID0gW107CiAgICAgIGxldCB0b2tlbiA9ICcnOwogICAgICBmb3IgKGxl
dCBwYWdlID0gMDsgcGFnZSA8IDU7IHBhZ2UgKz0gMSkgewogICAgICAgIGNvbnN0IHVybCA9IGAk
e2Jhc2V9L21vZGVscz9wYWdlU2l6ZT0yMDAke3Rva2VuID8gYCZwYWdlVG9rZW49JHtlbmNvZGVV
UklDb21wb25lbnQodG9rZW4pfWAgOiAnJ31gOwogICAgICAgIGNvbnN0IHJlc3BvbnNlID0gYXdh
aXQgd2l0aFRpbWVvdXQodXJsLCB7IGhlYWRlcnM6IHsgJ3gtZ29vZy1hcGkta2V5Jzogc2V0dGlu
Z3MuYXBpS2V5IH0gfSk7CiAgICAgICAgbGV0IGRhdGEgPSBudWxsOwogICAgICAgIHRyeSB7IGRh
dGEgPSBKU09OLnBhcnNlKGF3YWl0IHJlc3BvbnNlLnRleHQoKSk7IH0gY2F0Y2ggeyBkYXRhID0g
bnVsbDsgfQogICAgICAgIGlmICghcmVzcG9uc2Uub2spIHRocm93IHVwc3RyZWFtRXJyb3IocmVz
cG9uc2Uuc3RhdHVzLCBkYXRhLCBzZXR0aW5ncy5tb2RlbCk7CiAgICAgICAgZm9yIChjb25zdCBt
b2RlbCBvZiAoZGF0YSAmJiBkYXRhLm1vZGVscykgfHwgW10pIHsKICAgICAgICAgIGNvbnN0IG1l
dGhvZHMgPSBtb2RlbC5zdXBwb3J0ZWRHZW5lcmF0aW9uTWV0aG9kcyB8fCBbXTsKICAgICAgICAg
IGNvbnN0IG5hbWUgPSBTdHJpbmcobW9kZWwubmFtZSB8fCAnJykucmVwbGFjZSgvXm1vZGVsc1wv
LywgJycpOwogICAgICAgICAgaWYgKG1ldGhvZHMuaW5jbHVkZXMoJ2dlbmVyYXRlQ29udGVudCcp
ICYmIE1PREVMLnRlc3QobmFtZSkpIG5hbWVzLnB1c2gobmFtZSk7CiAgICAgICAgfQogICAgICAg
IHRva2VuID0gZGF0YSAmJiBkYXRhLm5leHRQYWdlVG9rZW47CiAgICAgICAgaWYgKCF0b2tlbikg
YnJlYWs7CiAgICAgIH0KICAgICAganNvbihyZXMsIDIwMCwgeyBtb2RlbHM6IG5hbWVzIH0pOwog
ICAgICByZXR1cm47CiAgICB9CiAgICBpZiAod2hhdCA9PT0gJ3RodScgJiYgbWV0aG9kID09PSAn
UE9TVCcpIHsKICAgICAgY29uc3Qgc2NoZW1hID0geyB0eXBlOiAnb2JqZWN0JywgcHJvcGVydGll
czogeyBvazogeyB0eXBlOiAnYm9vbGVhbicgfSwgc2F5OiB7IHR5cGU6ICdzdHJpbmcnIH0gfSwg
cmVxdWlyZWQ6IFsnb2snLCAnc2F5J10gfTsKICAgICAgbGV0IHJlc3VsdDsKICAgICAgdHJ5IHsK
ICAgICAgICByZXN1bHQgPSBhd2FpdCBhc2soewogICAgICAgICAgc3lzdGVtOiAnWW91IGNoZWNr
IHRoYXQgYSBjb25uZWN0aW9uIHdvcmtzLiBBbnN3ZXIgb25seSBKU09OLicsCiAgICAgICAgICBw
cm9tcHQ6ICdSZXBseSB7Im9rIjogdHJ1ZSwgInNheSI6ICI8b25lIHNob3J0IGZyaWVuZGx5IHNl
bnRlbmNlIGluIFZpZXRuYW1lc2Ugc2F5aW5nIHlvdSBhcmUgcmVhZHkgdG8gY29tbWFuZCB0aGUg
ZmlnaHRlcnM+In0nLAogICAgICAgICAgc2NoZW1hLAogICAgICAgIH0pOwogICAgICAgIG5vdGUo
cmVzdWx0LCBudWxsKTsKICAgICAgfSBjYXRjaCAoZXJyb3IpIHsKICAgICAgICBub3RlKG51bGws
IGVycm9yKTsKICAgICAgICB0aHJvdyBlcnJvcjsKICAgICAgfQogICAgICBqc29uKHJlcywgMjAw
LCByZXN1bHQpOwogICAgICByZXR1cm47CiAgICB9CiAgICB0aHJvdyBuZXcgQW5zd2VyKDQwNCwg
J0tow7RuZyBjw7MgecOqdSBj4bqndSBuw6B5LicpOwogIH0KCiAgLy8gUmV0dXJucyB0cnVlIHdo
ZW4gdGhlIHJlcXVlc3Qgd2FzIEdlbWluaSdzIGFuZCBoYXMgYmVlbiBhbnN3ZXJlZCAob3IgaXMg
YmVpbmcgYW5zd2VyZWQpLgogIGZ1bmN0aW9uIGhhbmRsZShyZXEsIHJlcywgcGF0aG5hbWUpIHsK
ICAgIGlmIChwYXRobmFtZSA9PT0gJy9nZW1pbmknIHx8IHBhdGhuYW1lID09PSAnL2dlbWluaS8n
KSB7CiAgICAgIHJlcy53cml0ZUhlYWQoMjAwLCB7ICdjb250ZW50LXR5cGUnOiAndGV4dC9odG1s
OyBjaGFyc2V0PXV0Zi04JywgJ2NhY2hlLWNvbnRyb2wnOiAnbm8tc3RvcmUnLAogICAgICAgICd4
LWZyYW1lLW9wdGlvbnMnOiAnREVOWScsICdyZWZlcnJlci1wb2xpY3knOiAnbm8tcmVmZXJyZXIn
IH0pOwogICAgICByZXMuZW5kKFBBR0UpOwogICAgICByZXR1cm4gdHJ1ZTsKICAgIH0KICAgIGlm
ICghcGF0aG5hbWUuc3RhcnRzV2l0aCgnL2dlbWluaS9hcGkvJykpIHJldHVybiBmYWxzZTsKICAg
IGNvbnN0IHdoYXQgPSBwYXRobmFtZS5zbGljZSgnL2dlbWluaS9hcGkvJy5sZW5ndGgpOwogICAg
cm91dGUocmVxLCByZXMsIHdoYXQpLmNhdGNoKChlcnJvcikgPT4gewogICAgICBjb25zdCBzdGF0
dXMgPSBlcnJvciBpbnN0YW5jZW9mIEFuc3dlciA/IGVycm9yLnN0YXR1cyA6IChlcnJvciBpbnN0
YW5jZW9mIFN5bnRheEVycm9yID8gNDAwIDogNTAwKTsKICAgICAgaWYgKHN0YXR1cyA9PT0gNTAw
KSBsb2coJ2dlbWluaTonLCBlcnJvciAmJiBlcnJvci5zdGFjayA/IGVycm9yLnN0YWNrIDogZXJy
b3IpOwogICAgICBpZiAocmVzLmhlYWRlcnNTZW50KSB7CiAgICAgICAgcmVzLmRlc3Ryb3koKTsK
ICAgICAgICByZXR1cm47CiAgICAgIH0KICAgICAgY29uc3QgbWVzc2FnZSA9IGVycm9yIGluc3Rh
bmNlb2YgQW5zd2VyID8gZXJyb3IubWVzc2FnZSA6IChzdGF0dXMgPT09IDQwMCA/ICdZw6p1IGPh
uqd1IGjhu49uZy4nIDogJ0zhu5dpIHRyw6puIHJlbGF5LicpOwogICAgICBjb25zdCBleHRyYSA9
IGVycm9yIGluc3RhbmNlb2YgQW5zd2VyID8gZXJyb3IuZXh0cmEgOiB7fTsKICAgICAganNvbihy
ZXMsIHN0YXR1cywgeyBlcnJvcjogbWVzc2FnZSwgLi4uZXh0cmEgfSwgd2hhdCA9PT0gJ3BsYW4n
ID8gYWxsb3dPcmlnaW4ocmVxKSA6IHt9KTsKICAgIH0pOwogICAgcmV0dXJuIHRydWU7CiAgfQoK
ICByZXR1cm4gewogICAgaGFuZGxlLAogICAgY2xlYW51cDogKCkgPT4gewogICAgICBjb25zdCB0
aW1lID0gRGF0ZS5ub3coKTsKICAgICAgZm9yIChjb25zdCBbYWRkcmVzcywgZW50cnldIG9mIGZh
aWx1cmVzKSBpZiAoZW50cnkudW50aWwgPD0gdGltZSkgZmFpbHVyZXMuZGVsZXRlKGFkZHJlc3Mp
OwogICAgICBmb3IgKGNvbnN0IFthZGRyZXNzLCBhdF0gb2YgbGFzdENhbGwpIGlmICh0aW1lIC0g
YXQgPiA2MDAwMCAmJiAhYnVzeS5oYXMoYWRkcmVzcykpIGxhc3RDYWxsLmRlbGV0ZShhZGRyZXNz
KTsKICAgIH0sCiAgICBzZXR0aW5nczogKCkgPT4gc2V0dGluZ3MsCiAgfTsKfQoKLy8gVGhlIHBh
Z2UgYXQgL2dlbWluaSAoVmlldG5hbWVzZTogdGhlIHJlbGF5J3Mgb3duZXIgcmVhZHMgaXQpLiBU
aGUgYWRtaW4ga2V5IGlzIHRoZSBvbmUgL2FkbWluIGFuZCAvaG9jIHJlbWVtYmVyLgpjb25zdCBQ
QUdFID0gYDwhZG9jdHlwZSBodG1sPgo8aHRtbCBsYW5nPSJ2aSI+PGhlYWQ+PG1ldGEgY2hhcnNl
dD0idXRmLTgiPjxtZXRhIG5hbWU9InZpZXdwb3J0IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lk
dGgsIGluaXRpYWwtc2NhbGU9MSI+Cjx0aXRsZT5PcGVuTEYyIHJlbGF5OiBHZW1pbmkgY2jGoWkg
Y8O5bmc8L3RpdGxlPgo8c3R5bGU+CiAgYm9keSB7IG1hcmdpbjogMDsgcGFkZGluZzogMS41cmVt
OyBiYWNrZ3JvdW5kOiAjMTExODI3OyBjb2xvcjogI2YzZjRmNjsgZm9udDogMTZweC8xLjUgc3lz
dGVtLXVpLCBzYW5zLXNlcmlmOyB9CiAgbWFpbiB7IG1heC13aWR0aDogODIwcHg7IG1hcmdpbjog
YXV0bzsgfQogIGgxIHsgZm9udC1zaXplOiAxLjVyZW07IG1hcmdpbjogMCAwIC4yNXJlbTsgfQog
IGgyIHsgZm9udC1zaXplOiAxLjE1cmVtOyBtYXJnaW46IDAgMCAuNXJlbTsgfQogIC5jYXJkIHsg
YmFja2dyb3VuZDogIzFmMjkzNzsgYm9yZGVyOiAxcHggc29saWQgIzM3NDE1MTsgYm9yZGVyLXJh
ZGl1czogMTJweDsgcGFkZGluZzogMXJlbSAxLjJyZW07IG1hcmdpbjogMXJlbSAwOyB9CiAgbGFi
ZWwgeyBkaXNwbGF5OiBibG9jazsgbWFyZ2luOiAuNnJlbSAwIC4ycmVtOyBmb250LXdlaWdodDog
NjAwOyB9CiAgbGFiZWwuaW5saW5lIHsgZGlzcGxheTogZmxleDsgZ2FwOiAuNXJlbTsgYWxpZ24t
aXRlbXM6IGNlbnRlcjsgZm9udC13ZWlnaHQ6IDUwMDsgfQogIGlucHV0W3R5cGU9dGV4dF0sIGlu
cHV0W3R5cGU9cGFzc3dvcmRdLCBpbnB1dFt0eXBlPW51bWJlcl0sIHNlbGVjdCB7IHdpZHRoOiAx
MDAlOyBib3gtc2l6aW5nOiBib3JkZXItYm94OyBwYWRkaW5nOiAuNXJlbSAuNnJlbTsKICAgIGZv
bnQ6IGluaGVyaXQ7IGJvcmRlci1yYWRpdXM6IDhweDsgYm9yZGVyOiAxcHggc29saWQgIzRiNTU2
MzsgYmFja2dyb3VuZDogIzBiMTIyMDsgY29sb3I6IGluaGVyaXQ7IH0KICAuZ3JpZCB7IGRpc3Bs
YXk6IGdyaWQ7IGdyaWQtdGVtcGxhdGUtY29sdW1uczogcmVwZWF0KGF1dG8tZml0LCBtaW5tYXgo
MTcwcHgsIDFmcikpOyBnYXA6IDAgLjhyZW07IH0KICBidXR0b24geyBwYWRkaW5nOiAuNTVyZW0g
MS4xcmVtOyBmb250OiBpbmhlcml0OyBib3JkZXItcmFkaXVzOiA4cHg7IGJvcmRlcjogMDsgY3Vy
c29yOiBwb2ludGVyOyBiYWNrZ3JvdW5kOiAjZjU5ZTBiOyBjb2xvcjogIzFmMTMwMDsgZm9udC13
ZWlnaHQ6IDcwMDsgfQogIGJ1dHRvbi5zZWNvbmRhcnkgeyBiYWNrZ3JvdW5kOiAjMzc0MTUxOyBj
b2xvcjogI2YzZjRmNjsgZm9udC13ZWlnaHQ6IDUwMDsgfQogIC5ub3RlIHsgY29sb3I6ICM5Y2Ez
YWY7IGZvbnQtc2l6ZTogLjlyZW07IH0KICAub2sgeyBjb2xvcjogIzZlZTdiNzsgfSAuYmFkIHsg
Y29sb3I6ICNmY2E1YTU7IH0KICBjb2RlIHsgYmFja2dyb3VuZDogIzBiMTIyMDsgcGFkZGluZzog
LjA1cmVtIC4zcmVtOyBib3JkZXItcmFkaXVzOiA0cHg7IHdvcmQtYnJlYWs6IGJyZWFrLWFsbDsg
fQogIC5jb2RlIHsgZm9udDogNjAwIDEuNHJlbS8xLjIgdWktbW9ub3NwYWNlLCBtb25vc3BhY2U7
IGxldHRlci1zcGFjaW5nOiAuMDhlbTsgY29sb3I6ICNmY2QzNGQ7IH0KICBhIHsgY29sb3I6ICM5
M2M1ZmQ7IH0KPC9zdHlsZT48L2hlYWQ+Cjxib2R5PjxtYWluPgogIDxoMT5HZW1pbmkgY2jGoWkg
Y8O5bmc8L2gxPgogIDxwIGNsYXNzPSJub3RlIj5HZW1pbmkgY2jhu4kgaHV5IGPDoWMgbcOheSBY
T0kgdHJvbmcgdHJhbmcgZ2FtZTogbeG7l2kgdsOgaSBnacOieSB0cmFuZyBnYW1lIGfhu61pIHTD
rG5oIGjDrG5oIHRy4bqtbiDEkeG6pXUgdOG7m2kgcmVsYXksIHJlbGF5IGjhu49pCiAgICBHZW1p
bmkgYuG6sW5nIGtow7NhIEFQSSBj4bunYSBi4bqhbiAoa2jDs2EgY2jhu4kgbuG6sW0gdHLDqm4g
VlBTIG7DoHksIHRyYW5nIGdhbWUga2jDtG5nIHRo4bqleSksIHLhu5NpIGfhu61pIGzhuqFpIGzh
u4duaCBjaG8gdOG7q25nIG3DoXk6IMSRw6FuaCBhaSwgxJHDoW5oIG3huqFuaAogICAgaGF5IHRo
4bunLCDEkeG7qW5nIGfhuqduIGhheSB4YSwgZ2nhu68gYmFvIG5oacOqdSBNUC4gWE9JIHbhuqtu
IMSRaeG7gXUga2hp4buDbiB04burbmcga2h1bmcgaMOsbmggdGhlbyBs4buHbmgg4bqleS48L3A+
CiAgPGRpdiBjbGFzcz0iY2FyZCI+CiAgICA8bGFiZWwgZm9yPSJrZXkiPk3DoyBxdeG6o24gdHLh
u4sgKEFETUlOX0tFWSk8L2xhYmVsPgogICAgPGlucHV0IGlkPSJrZXkiIHR5cGU9InBhc3N3b3Jk
IiBhdXRvY29tcGxldGU9ImN1cnJlbnQtcGFzc3dvcmQiIHBsYWNlaG9sZGVyPSJpbiByYSBraGkg
Y2jhuqF5IGluc3RhbGwtdnBzLnNoIj4KICAgIDxwPjxidXR0b24gaWQ9ImxvYWQiIGNsYXNzPSJz
ZWNvbmRhcnkiPlhlbTwvYnV0dG9uPjwvcD4KICAgIDxwIGlkPSJzdGF0dXMiIHJvbGU9InN0YXR1
cyIgY2xhc3M9Im5vdGUiPjwvcD4KICA8L2Rpdj4KICA8ZGl2IGlkPSJwYW5lcyIgaGlkZGVuPgog
IDxkaXYgY2xhc3M9ImNhcmQiPgogICAgPGgyPktow7NhIEdlbWluaSBBUEk8L2gyPgogICAgPHAg
aWQ9ImtleXN0YXRlIiBjbGFzcz0ibm90ZSI+PC9wPgogICAgPHAgY2xhc3M9Im5vdGUiPkzhuqV5
IGtow7NhIG1p4buFbiBwaMOtIOG7nyA8YSBocmVmPSJodHRwczovL2Fpc3R1ZGlvLmdvb2dsZS5j
b20vYXBpa2V5IiB0YXJnZXQ9Il9ibGFuayIgcmVsPSJub29wZW5lciI+R29vZ2xlIEFJIFN0dWRp
bzwvYT46CiAgICAgIMSRxINuZyBuaOG6rXAgdMOgaSBraG/huqNuIEdvb2dsZSwgYuG6pW0gPGI+
Q3JlYXRlIEFQSSBrZXk8L2I+LCBjaMOpcCBraMOzYSBy4buTaSBkw6FuIHbDoG8gxJHDonkuIE7D
qm4gZMO5bmcga2jDs2EgY+G7p2EgZOG7sSDDoW4gY2jGsGEgYuG6rXQgdGhhbmggdG/DoW4KICAg
ICAgKGfDs2kgbWnhu4VuIHBow60pOiBo4bq/dCBsxrDhu6N0IHRow6wgR2VtaW5pIGNo4buJIGLD
oW8gbOG7l2ksIGtow7RuZyBt4bqldCB0aeG7gW4uIOG7niBnw7NpIG1p4buFbiBwaMOtIEdvb2ds
ZSBjw7MgdGjhu4MgZMO5bmcgbuG7mWkgZHVuZyBn4butaSDEkWkgKOG7nyDEkcOieSBjaOG7iSBs
w6AKICAgICAgdMOsbmggaMOsbmggdHLhuq1uIMSR4bqldSkgxJHhu4MgY+G6o2kgdGhp4buHbiBz
4bqjbiBwaOG6qW0gY+G7p2EgaOG7jS48L3A+CiAgICA8bGFiZWwgZm9yPSJhcGlrZXkiPktow7Nh
IG3hu5tpPC9sYWJlbD4KICAgIDxpbnB1dCBpZD0iYXBpa2V5IiB0eXBlPSJwYXNzd29yZCIgYXV0
b2NvbXBsZXRlPSJvZmYiIHBsYWNlaG9sZGVyPSJkw6FuIGtow7NhIEdlbWluaSBBUEkgKGtow7Ru
ZyBoaeG7h24gbOG6oWkgc2F1IGtoaSBsxrB1KSI+CiAgICA8cD48YnV0dG9uIGlkPSJzYXZla2V5
Ij5MxrB1IGtow7NhPC9idXR0b24+IDxidXR0b24gaWQ9ImNsZWFya2V5IiBjbGFzcz0ic2Vjb25k
YXJ5Ij5Yw7NhIGtow7NhPC9idXR0b24+PC9wPgogIDwvZGl2PgogIDxkaXYgY2xhc3M9ImNhcmQi
PgogICAgPGgyPk1vZGVsIHbDoCBnaeG7m2kgaOG6oW48L2gyPgogICAgPGRpdiBjbGFzcz0iZ3Jp
ZCI+CiAgICAgIDxkaXY+PGxhYmVsIGZvcj0ibW9kZWwiPk1vZGVsPC9sYWJlbD48aW5wdXQgaWQ9
Im1vZGVsIiB0eXBlPSJ0ZXh0IiBsaXN0PSJtb2RlbHMiIGF1dG9jb21wbGV0ZT0ib2ZmIiBzcGVs
bGNoZWNrPSJmYWxzZSI+PGRhdGFsaXN0IGlkPSJtb2RlbHMiPjwvZGF0YWxpc3Q+PC9kaXY+CiAg
ICAgIDxkaXY+PGxhYmVsIGZvcj0idGhpbmtpbmciPk3hu6ljIHN1eSBuZ2jEqTwvbGFiZWw+PHNl
bGVjdCBpZD0idGhpbmtpbmciPgogICAgICAgIDxvcHRpb24gdmFsdWU9IiI+TeG6t2MgxJHhu4tu
aCBj4bunYSBtb2RlbDwvb3B0aW9uPjxvcHRpb24gdmFsdWU9Im1pbmltYWwiPm1pbmltYWwgKG5o
YW5oIG5o4bqldCk8L29wdGlvbj48b3B0aW9uIHZhbHVlPSJsb3ciPmxvdzwvb3B0aW9uPgogICAg
ICAgIDxvcHRpb24gdmFsdWU9Im1lZGl1bSI+bWVkaXVtPC9vcHRpb24+PG9wdGlvbiB2YWx1ZT0i
aGlnaCI+aGlnaCAoY2jhuq1tKTwvb3B0aW9uPjwvc2VsZWN0PjwvZGl2PgogICAgICA8ZGl2Pjxs
YWJlbCBmb3I9InBlck1pbnV0ZSI+VOG7kWkgxJFhIG3hu5dpIHBow7p0PC9sYWJlbD48aW5wdXQg
aWQ9InBlck1pbnV0ZSIgdHlwZT0ibnVtYmVyIiBtaW49IjAiPjwvZGl2PgogICAgICA8ZGl2Pjxs
YWJlbCBmb3I9InBlckRheSI+VOG7kWkgxJFhIG3hu5dpIG5nw6B5PC9sYWJlbD48aW5wdXQgaWQ9
InBlckRheSIgdHlwZT0ibnVtYmVyIiBtaW49IjAiPjwvZGl2PgogICAgPC9kaXY+CiAgICA8bGFi
ZWwgY2xhc3M9ImlubGluZSI+PGlucHV0IGlkPSJlbmFibGVkIiB0eXBlPSJjaGVja2JveCI+IENo
byB0cmFuZyBnYW1lIGTDuW5nIEdlbWluaTwvbGFiZWw+CiAgICA8cCBjbGFzcz0ibm90ZSI+TW9k
ZWwgbmhhbmgsIHLhursgaOG7o3AgaMahbiBjaG8gdHLhuq1uIMSR4bqldSAodHLhuqMgbOG7nWkg
ZMaw4bubaSAx4oCTMiBnacOieSk6IDxjb2RlPmdlbWluaS0zLjUtZmxhc2gtbGl0ZTwvY29kZT47
IDxjb2RlPmdlbWluaS0zLjYtZmxhc2g8L2NvZGU+CiAgICAgIGtow7RuIGjGoW4gbmjGsG5nIGNo
4bqtbSBoxqFuLiBHaeG7m2kgaOG6oW4gY+G7p2Ega2jDs2EgbWnhu4VuIHBow60gdMO5eSBtb2Rl
bCB2w6AgdMO5eSB0w6BpIGtob+G6o246IHhlbSDhu58KICAgICAgPGEgaHJlZj0iaHR0cHM6Ly9h
aXN0dWRpby5nb29nbGUuY29tL3JhdGUtbGltaXQiIHRhcmdldD0iX2JsYW5rIiByZWw9Im5vb3Bl
bmVyIj50cmFuZyBnaeG7m2kgaOG6oW4gY+G7p2EgQUkgU3R1ZGlvPC9hPi4gTeG7mXQgbmfGsOG7
nWkgY2jGoWkgaOG7j2kgbeG7l2kKICAgICAgNCBnacOieSBsw6AgMTUgbOG6p24gbeG7mXQgcGjD
unQ7IDAgbMOgIGtow7RuZyBnaeG7m2kgaOG6oW4uPC9wPgogICAgPHA+PGJ1dHRvbiBpZD0ic2F2
ZSI+TMawdTwvYnV0dG9uPiA8YnV0dG9uIGlkPSJsaXN0IiBjbGFzcz0ic2Vjb25kYXJ5Ij5YZW0g
Y8OhYyBtb2RlbCBj4bunYSBraMOzYSBuw6B5PC9idXR0b24+PC9wPgogIDwvZGl2PgogIDxkaXYg
Y2xhc3M9ImNhcmQiPgogICAgPGgyPk3DoyBjaG8gbmfGsOG7nWkgY2jGoWk8L2gyPgogICAgPHAg
Y2xhc3M9ImNvZGUiIGlkPSJjb2RlIj7igJQ8L3A+CiAgICA8cCBjbGFzcz0ibm90ZSI+VHJvbmcg
dHJhbmcgZ2FtZSwgbeG7nyBwaOG6p24gPGI+R2VtaW5pIGNoxqFpIGPDuW5nPC9iPiAobmdheSB0
csOqbiBraHVuZyBnYW1lKSBy4buTaSBkw6FuIG3DoyBuw6B5IHbDoG8gw7QgPGI+TcOjIEdlbWlu
aTwvYj4uIEFpIGPDswogICAgICBtw6MgbeG7m2kgZMO5bmcgxJHGsOG7o2MgR2VtaW5pIHF1YSBy
ZWxheSBuw6B5OyDEkeG7lWkgbcOjIHRow6wgbcOjIGPFqSBo4bq/dCBkw7luZy48L3A+CiAgICA8
cD48YnV0dG9uIGlkPSJjb3B5IiBjbGFzcz0ic2Vjb25kYXJ5Ij5DaMOpcCBtw6M8L2J1dHRvbj4g
PGJ1dHRvbiBpZD0ibmV3Y29kZSIgY2xhc3M9InNlY29uZGFyeSI+xJDhu5VpIG3DozwvYnV0dG9u
PjwvcD4KICA8L2Rpdj4KICA8ZGl2IGNsYXNzPSJjYXJkIj4KICAgIDxoMj5UaOG7rSB2w6AgaMO0
bSBuYXk8L2gyPgogICAgPHA+PGJ1dHRvbiBpZD0idGVzdCI+VGjhu60gZ+G7jWkgR2VtaW5pPC9i
dXR0b24+PC9wPgogICAgPHAgaWQ9InRlc3RyZXN1bHQiIGNsYXNzPSJub3RlIj48L3A+CiAgICA8
cCBpZD0idXNhZ2UiIGNsYXNzPSJub3RlIj48L3A+CiAgPC9kaXY+CiAgPC9kaXY+CjwvbWFpbj4K
PHNjcmlwdD4KICBjb25zdCAkID0gKGlkKSA9PiBkb2N1bWVudC5nZXRFbGVtZW50QnlJZChpZCk7
CiAgY29uc3QgYmFzZSA9IGxvY2F0aW9uLnBhdGhuYW1lLnJlcGxhY2UoL1xcLyskLywgJycpOwog
IGNvbnN0IGFwaSA9IGJhc2UgKyAnL2FwaS8nOwogIGxldCBzdGF0ZSA9IG51bGw7CiAgdHJ5IHsg
JCgna2V5JykudmFsdWUgPSBsb2NhbFN0b3JhZ2UuZ2V0SXRlbSgnbGYyLWFkbWluLWtleScpIHx8
ICcnOyB9IGNhdGNoIChlcnJvcikge30KICBjb25zdCByZW1lbWJlciA9ICgpID0+IHsgdHJ5IHsg
bG9jYWxTdG9yYWdlLnNldEl0ZW0oJ2xmMi1hZG1pbi1rZXknLCAkKCdrZXknKS52YWx1ZSk7IH0g
Y2F0Y2ggKGVycm9yKSB7fSB9OwogIGZ1bmN0aW9uIHN0YXR1cyh0ZXh0LCBraW5kKSB7ICQoJ3N0
YXR1cycpLnRleHRDb250ZW50ID0gdGV4dDsgJCgnc3RhdHVzJykuY2xhc3NOYW1lID0ga2luZCB8
fCAnbm90ZSc7IH0KICBhc3luYyBmdW5jdGlvbiBjYWxsKG1ldGhvZCwgd2hhdCwgYm9keSkgewog
ICAgY29uc3QgcmVzcG9uc2UgPSBhd2FpdCBmZXRjaChhcGkgKyB3aGF0LCB7IG1ldGhvZCwgaGVh
ZGVyczogeyAneC1hZG1pbi1rZXknOiAkKCdrZXknKS52YWx1ZSwgJ2NvbnRlbnQtdHlwZSc6ICdh
cHBsaWNhdGlvbi9qc29uJyB9LAogICAgICBib2R5OiBib2R5ID09PSB1bmRlZmluZWQgPyB1bmRl
ZmluZWQgOiBKU09OLnN0cmluZ2lmeShib2R5KSB9KTsKICAgIGNvbnN0IHRleHQgPSBhd2FpdCBy
ZXNwb25zZS50ZXh0KCk7CiAgICBsZXQgZGF0YTsKICAgIHRyeSB7IGRhdGEgPSBKU09OLnBhcnNl
KHRleHQpOyB9IGNhdGNoIChlcnJvcikgeyBkYXRhID0geyBlcnJvcjogdGV4dCB9OyB9CiAgICBp
ZiAoIXJlc3BvbnNlLm9rKSB0aHJvdyBuZXcgRXJyb3IoZGF0YS5lcnJvciB8fCAoJ0hUVFAgJyAr
IHJlc3BvbnNlLnN0YXR1cykpOwogICAgcmV0dXJuIGRhdGE7CiAgfQogIGNvbnN0IHRpbWUgPSAo
aXNvKSA9PiB7IGlmICghaXNvKSByZXR1cm4gJyc7IGNvbnN0IGQgPSBuZXcgRGF0ZShpc28pOyBy
ZXR1cm4gZC50b0xvY2FsZVN0cmluZygndmktVk4nLCB7IGhvdXI6ICcyLWRpZ2l0JywgbWludXRl
OiAnMi1kaWdpdCcsIHNlY29uZDogJzItZGlnaXQnLCBkYXk6ICcyLWRpZ2l0JywgbW9udGg6ICcy
LWRpZ2l0JyB9KTsgfTsKICBmdW5jdGlvbiByZW5kZXIoKSB7CiAgICAkKCdwYW5lcycpLmhpZGRl
biA9IGZhbHNlOwogICAgJCgna2V5c3RhdGUnKS50ZXh0Q29udGVudCA9IHN0YXRlLmNvbmZpZ3Vy
ZWQgPyAnxJDDoyBjw7Mga2jDs2EgKOKApicgKyBzdGF0ZS5rZXlFbmQgKyAnKS4nIDogJ0NoxrBh
IGPDsyBraMOzYTogZMOhbiBraMOzYSDhu58gZMaw4bubaS4nOwogICAgJCgna2V5c3RhdGUnKS5j
bGFzc05hbWUgPSBzdGF0ZS5jb25maWd1cmVkID8gJ29rJyA6ICdiYWQnOwogICAgZm9yIChjb25z
dCBuYW1lIG9mIFsnbW9kZWwnLCAndGhpbmtpbmcnLCAncGVyTWludXRlJywgJ3BlckRheSddKSBp
ZiAoZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAhPT0gJChuYW1lKSkgJChuYW1lKS52YWx1ZSA9IHN0
YXRlW25hbWVdOwogICAgJCgnZW5hYmxlZCcpLmNoZWNrZWQgPSBzdGF0ZS5lbmFibGVkOwogICAg
aWYgKCEkKCdtb2RlbHMnKS5jaGlsZHJlbi5sZW5ndGgpIGZvciAoY29uc3QgbmFtZSBvZiBzdGF0
ZS5zdWdnZXN0ZWQgfHwgW10pIHsgY29uc3QgbyA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ29w
dGlvbicpOyBvLnZhbHVlID0gbmFtZTsgJCgnbW9kZWxzJykuYXBwZW5kQ2hpbGQobyk7IH0KICAg
ICQoJ2NvZGUnKS50ZXh0Q29udGVudCA9IHN0YXRlLmNvZGUgfHwgJ+KAlCAobMawdSBraMOzYSDE
keG7gyBjw7MgbcOjKSc7CiAgICBsZXQgdXNhZ2UgPSAnSMO0bSBuYXkgxJHDoyBo4buPaSBHZW1p
bmkgJyArIHN0YXRlLmNhbGxzICsgJyBs4bqnbicgKyAoc3RhdGUucGVyRGF5ID8gJyAvICcgKyBz
dGF0ZS5wZXJEYXkgOiAnJykgKyAnLCBs4buXaSAnICsgc3RhdGUuZXJyb3JzICsgJyBs4bqnbi4n
OwogICAgaWYgKHN0YXRlLmxhc3QpIHVzYWdlICs9ICcgTOG6p24gY3Xhu5FpIGzDumMgJyArIHRp
bWUoc3RhdGUubGFzdC5hdCkgKyAoc3RhdGUubGFzdC5lcnJvciA/ICc6IGzhu5dpIOKAlCAnICsg
c3RhdGUubGFzdC5lcnJvciA6ICc6IHRy4bqjIGzhu51pIHNhdSAnICsgKHN0YXRlLmxhc3QubXMg
LyAxMDAwKS50b0ZpeGVkKDEpLnJlcGxhY2UoJy4nLCAnLCcpICsgJyBnacOieS4nKTsKICAgIGlm
ICghc3RhdGUuc3RvcmVkKSB1c2FnZSArPSAnIFJlbGF5IG7DoHkga2jDtG5nIGPDsyB0aMawIG3h
u6VjIGzGsHUgKFBBQ0tTX0RJUik6IGPDoGkgxJHhurd0IG3huqV0IGtoaSByZWxheSBraOG7n2kg
xJHhu5luZyBs4bqhaS4nOwogICAgJCgndXNhZ2UnKS50ZXh0Q29udGVudCA9IHVzYWdlOwogIH0K
ICBhc3luYyBmdW5jdGlvbiBsb2FkKHF1aWV0KSB7CiAgICBpZiAoISQoJ2tleScpLnZhbHVlKSBy
ZXR1cm4gc3RhdHVzKCdOaOG6rXAgbcOjIHF14bqjbiB0cuG7iyB0csaw4bubYy4nLCAnYmFkJyk7
CiAgICByZW1lbWJlcigpOwogICAgdHJ5IHsgc3RhdGUgPSBhd2FpdCBjYWxsKCdHRVQnLCAndHJh
bmctdGhhaScpOyByZW5kZXIoKTsgaWYgKCFxdWlldCkgc3RhdHVzKCfEkMOjIHThuqNpLicsICdv
aycpOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsgc3RhdHVzKGVycm9yLm1lc3NhZ2UsICdiYWQnKTsg
fQogIH0KICAkKCdsb2FkJykuYWRkRXZlbnRMaXN0ZW5lcignY2xpY2snLCAoKSA9PiBsb2FkKGZh
bHNlKSk7CiAgJCgnc2F2ZWtleScpLmFkZEV2ZW50TGlzdGVuZXIoJ2NsaWNrJywgYXN5bmMgKCkg
PT4gewogICAgY29uc3QgYXBpS2V5ID0gJCgnYXBpa2V5JykudmFsdWUudHJpbSgpOwogICAgaWYg
KCFhcGlLZXkpIHJldHVybiBzdGF0dXMoJ0TDoW4ga2jDs2EgR2VtaW5pIEFQSSB2w6BvIMO0IHRy
xrDhu5tjLicsICdiYWQnKTsKICAgIHRyeSB7IHN0YXRlID0gYXdhaXQgY2FsbCgnUFVUJywgJ2Nh
aS1kYXQnLCB7IGFwaUtleSB9KTsgJCgnYXBpa2V5JykudmFsdWUgPSAnJzsgcmVuZGVyKCk7IHN0
YXR1cygnxJDDoyBsxrB1IGtow7NhLiBC4bqlbSAiVGjhu60gZ+G7jWkgR2VtaW5pIiDEkeG7gyB4
ZW0ga2jDs2EgZMO5bmcgxJHGsOG7o2Mga2jDtG5nLicsICdvaycpOyB9CiAgICBjYXRjaCAoZXJy
b3IpIHsgc3RhdHVzKGVycm9yLm1lc3NhZ2UsICdiYWQnKTsgfQogIH0pOwogICQoJ2NsZWFya2V5
JykuYWRkRXZlbnRMaXN0ZW5lcignY2xpY2snLCBhc3luYyAoKSA9PiB7CiAgICBpZiAoIWNvbmZp
cm0oJ1jDs2Ega2jDs2EgR2VtaW5pIEFQSSBraOG7j2kgcmVsYXk/IFRyYW5nIGdhbWUgc+G6vSBr
aMO0bmcgZMO5bmcgxJHGsOG7o2MgR2VtaW5pIHThu5tpIGtoaSBi4bqhbiBkw6FuIGtow7NhIG3h
u5tpLicpKSByZXR1cm47CiAgICB0cnkgeyBzdGF0ZSA9IGF3YWl0IGNhbGwoJ1BVVCcsICdjYWkt
ZGF0JywgeyBjbGVhcktleTogdHJ1ZSB9KTsgcmVuZGVyKCk7IHN0YXR1cygnxJDDoyB4w7NhIGto
w7NhLicsICdvaycpOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsgc3RhdHVzKGVycm9yLm1lc3NhZ2Us
ICdiYWQnKTsgfQogIH0pOwogICQoJ3NhdmUnKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIGFz
eW5jICgpID0+IHsKICAgIHRyeSB7CiAgICAgIHN0YXRlID0gYXdhaXQgY2FsbCgnUFVUJywgJ2Nh
aS1kYXQnLCB7IG1vZGVsOiAkKCdtb2RlbCcpLnZhbHVlLCB0aGlua2luZzogJCgndGhpbmtpbmcn
KS52YWx1ZSwgcGVyTWludXRlOiBOdW1iZXIoJCgncGVyTWludXRlJykudmFsdWUpLAogICAgICAg
IHBlckRheTogTnVtYmVyKCQoJ3BlckRheScpLnZhbHVlKSwgZW5hYmxlZDogJCgnZW5hYmxlZCcp
LmNoZWNrZWQgfSk7CiAgICAgIHJlbmRlcigpOyBzdGF0dXMoJ8SQw6MgbMawdS4nLCAnb2snKTsK
ICAgIH0gY2F0Y2ggKGVycm9yKSB7IHN0YXR1cyhlcnJvci5tZXNzYWdlLCAnYmFkJyk7IH0KICB9
KTsKICAkKCdsaXN0JykuYWRkRXZlbnRMaXN0ZW5lcignY2xpY2snLCBhc3luYyAoKSA9PiB7CiAg
ICB0cnkgewogICAgICBjb25zdCBkYXRhID0gYXdhaXQgY2FsbCgnR0VUJywgJ21vZGVscycpOwog
ICAgICAkKCdtb2RlbHMnKS5pbm5lckhUTUwgPSAnJzsKICAgICAgZm9yIChjb25zdCBuYW1lIG9m
IGRhdGEubW9kZWxzKSB7IGNvbnN0IG8gPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCdvcHRpb24n
KTsgby52YWx1ZSA9IG5hbWU7ICQoJ21vZGVscycpLmFwcGVuZENoaWxkKG8pOyB9CiAgICAgIHN0
YXR1cygnS2jDs2EgbsOgeSBkw7luZyDEkcaw4bujYyAnICsgZGF0YS5tb2RlbHMubGVuZ3RoICsg
JyBtb2RlbCAoYuG6pW0gdsOgbyDDtCBNb2RlbCDEkeG7gyBjaOG7jW4pOiAnICsgZGF0YS5tb2Rl
bHMuZmlsdGVyKChuKSA9PiAvZmxhc2gvLnRlc3QobikpLnNsaWNlKDAsIDEyKS5qb2luKCcsICcp
LCAnb2snKTsKICAgIH0gY2F0Y2ggKGVycm9yKSB7IHN0YXR1cyhlcnJvci5tZXNzYWdlLCAnYmFk
Jyk7IH0KICB9KTsKICAkKCdjb3B5JykuYWRkRXZlbnRMaXN0ZW5lcignY2xpY2snLCBhc3luYyAo
KSA9PiB7CiAgICBpZiAoIXN0YXRlIHx8ICFzdGF0ZS5jb2RlKSByZXR1cm47CiAgICB0cnkgeyBh
d2FpdCBuYXZpZ2F0b3IuY2xpcGJvYXJkLndyaXRlVGV4dChzdGF0ZS5jb2RlKTsgc3RhdHVzKCfE
kMOjIGNow6lwIG3Doy4nLCAnb2snKTsgfSBjYXRjaCAoZXJyb3IpIHsgc3RhdHVzKCdLaMO0bmcg
Y2jDqXAgxJHGsOG7o2M6IGNo4buNbiBtw6MgcuG7k2kgY2jDqXAgdGF5LicsICdiYWQnKTsgfQog
IH0pOwogICQoJ25ld2NvZGUnKS5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIGFzeW5jICgpID0+
IHsKICAgIGlmICghY29uZmlybSgnxJDhu5VpIG3DoyBjaG8gbmfGsOG7nWkgY2jGoWk/IEFpIMSR
YW5nIGTDuW5nIG3DoyBjxakgcGjhuqNpIGTDoW4gbcOjIG3hu5tpLicpKSByZXR1cm47CiAgICB0
cnkgeyBzdGF0ZSA9IGF3YWl0IGNhbGwoJ1BPU1QnLCAnZG9pLW1hJyk7IHJlbmRlcigpOyBzdGF0
dXMoJ8SQw6MgxJHhu5VpIG3Doy4nLCAnb2snKTsgfQogICAgY2F0Y2ggKGVycm9yKSB7IHN0YXR1
cyhlcnJvci5tZXNzYWdlLCAnYmFkJyk7IH0KICB9KTsKICAkKCd0ZXN0JykuYWRkRXZlbnRMaXN0
ZW5lcignY2xpY2snLCBhc3luYyAoKSA9PiB7CiAgICAkKCd0ZXN0cmVzdWx0JykudGV4dENvbnRl
bnQgPSAnxJBhbmcgaOG7j2kgR2VtaW5p4oCmJzsKICAgICQoJ3Rlc3RyZXN1bHQnKS5jbGFzc05h
bWUgPSAnbm90ZSc7CiAgICB0cnkgewogICAgICBjb25zdCBkYXRhID0gYXdhaXQgY2FsbCgnUE9T
VCcsICd0aHUnKTsKICAgICAgbGV0IHNheSA9IGRhdGEudGV4dDsKICAgICAgdHJ5IHsgc2F5ID0g
SlNPTi5wYXJzZShkYXRhLnRleHQpLnNheSB8fCBkYXRhLnRleHQ7IH0gY2F0Y2ggKGVycm9yKSB7
fQogICAgICAkKCd0ZXN0cmVzdWx0JykudGV4dENvbnRlbnQgPSAnR2VtaW5pICgnICsgZGF0YS5t
b2RlbCArICcpIHRy4bqjIGzhu51pIHNhdSAnICsgKGRhdGEubXMgLyAxMDAwKS50b0ZpeGVkKDEp
LnJlcGxhY2UoJy4nLCAnLCcpICsgJyBnacOieTogJyArIHNheTsKICAgICAgJCgndGVzdHJlc3Vs
dCcpLmNsYXNzTmFtZSA9ICdvayc7CiAgICB9IGNhdGNoIChlcnJvcikgeyAkKCd0ZXN0cmVzdWx0
JykudGV4dENvbnRlbnQgPSBlcnJvci5tZXNzYWdlOyAkKCd0ZXN0cmVzdWx0JykuY2xhc3NOYW1l
ID0gJ2JhZCc7IH0KICAgIGxvYWQodHJ1ZSk7CiAgfSk7CiAgaWYgKCQoJ2tleScpLnZhbHVlKSBs
b2FkKHRydWUpOwo8L3NjcmlwdD4KPC9ib2R5PjwvaHRtbD4KYDsKCm1vZHVsZS5leHBvcnRzID0g
eyBjcmVhdGVHZW1pbmksIG5ld0NvZGUsIG5vZGVGZXRjaCwgU1VHR0VTVEVELCBERUZBVUxUUyB9
Owo=
LF2_PAYLOAD
}

write_package_json() {
	base64 -d >"$1" <<'LF2_PAYLOAD'
ewogICJuYW1lIjogIm9wZW5sZjItb25saW5lLXJlbGF5IiwKICAidmVyc2lvbiI6ICIxLjAuMCIs
CiAgInByaXZhdGUiOiB0cnVlLAogICJkZXNjcmlwdGlvbiI6ICJXZWJTb2NrZXQgcmVsYXkgZm9y
IE9wZW5MRjIgd2ViIHBsYXllcnM6IHJvb21zIG9mIHVwIHRvIDggcGxheWVycyBieSByb29tIGNv
ZGUsIGtlcHQgaW4gc3RlcCBieSB0aGUgcmVsYXksIGFuZCB0aGUgZ2FtZSBmaWxlcyBpdCBzZXJ2
ZXMiLAogICJsaWNlbnNlIjogIk1JVCIsCiAgIm1haW4iOiAic2VydmVyLmpzIiwKICAiYmluIjog
ewogICAgIm9wZW5sZjItcmVsYXkiOiAic2VydmVyLmpzIgogIH0sCiAgInNjcmlwdHMiOiB7CiAg
ICAic3RhcnQiOiAibm9kZSBzZXJ2ZXIuanMiLAogICAgInRlc3QiOiAibm9kZSAtLXRlc3QgXCJ0
ZXN0LyoudGVzdC5qc1wiIgogIH0sCiAgImVuZ2luZXMiOiB7CiAgICAibm9kZSI6ICI+PTIwIgog
IH0sCiAgImRlcGVuZGVuY2llcyI6IHsKICAgICJ3cyI6ICJeOC4xOC4wIgogIH0KfQo=
LF2_PAYLOAD
}
# <<< generated

# Last line on purpose: bash reads the whole script before running anything, so a cut-off
# download does nothing, and commands cannot swallow the script through stdin.
[ "${LF2_INSTALLER_LIB:-}" = 1 ] || main "$@"
