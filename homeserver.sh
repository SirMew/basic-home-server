#!/usr/bin/env bash
# homeserver.sh: set up a Debian 13 home server with
#   Tailscale + Caddy (on the host) and Baikal, Jellyfin, Seafile (Podman pods from YAML).
#
# Usage: sudo ./homeserver.sh [install|prereqs|check-space|tailscale|pods|seahub|caddy|update|uninstall|help]
#
# Pods are ROOTFUL: they run under root's Podman, so every podman command needs sudo.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CONF="${HOMESERVER_CONF:-$SCRIPT_DIR/homeserver.conf}"
CONF_LOADED=0
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF"
  CONF_LOADED=1
fi

# ----------------------------------------------------------------- defaults --
: "${TS_AUTHKEY:=}"
: "${TS_NODE_NAME:=}"
: "${TS_HOSTNAME:=}"
: "${CERT_MODE:=caddy}"
: "${HS_TZ:=$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}"
: "${BOOT_START:=1}"

: "${SEAFILE_ADMIN_EMAIL:=admin@example.com}"
: "${SEAFILE_IMAGE:=docker.io/seafileltd/seafile-mc:11.0-latest}"
: "${MARIADB_IMAGE:=docker.io/library/mariadb:11.4}"
: "${BAIKAL_IMAGE:=docker.io/ckulka/baikal:nginx}"
: "${JELLYFIN_IMAGE:=docker.io/jellyfin/jellyfin:latest}"

: "${SEAFILE_PORT:=8082}"
: "${BAIKAL_PORT:=8081}"
: "${JELLYFIN_PORT:=8096}"
: "${BAIKAL_HTTPS_PORT:=9445}"
: "${HTTP_PORT:=80}"
: "${HTTPS_PORT:=443}"

# Minimum free space (GB) the script insists on, per folder, before installing.
# Set these to what you actually plan to store. Folders on the same partition are added together.
: "${SKIP_SPACE_CHECK:=0}"
: "${MIN_FREE_GB_IMAGES:=10}"      # container images in /var/lib/containers
: "${MIN_FREE_GB_SEAFILE:=20}"     # Seafile library data
: "${MIN_FREE_GB_JELLYFIN:=5}"     # applied to EACH of Jellyfin's config and cache folders
: "${MIN_FREE_GB_MEDIA:=50}"       # applied to EACH of the movies and shows folders

: "${HS_DIR:=/etc/homeserver}"
: "${DATA_DIR:=/srv/homeserver}"
: "${MEDIA_MOVIES:=/srv/media/movies}"
: "${MEDIA_SHOWS:=/srv/media/shows}"
: "${SEAFILE_MARIADB_DIR:=$DATA_DIR/seafile/mariadb}"
: "${SEAFILE_SHARED_DIR:=$DATA_DIR/seafile/shared}"
: "${BAIKAL_CONFIG_DIR:=$DATA_DIR/baikal/config}"
: "${BAIKAL_DATA_DIR:=$DATA_DIR/baikal/data}"
: "${JELLYFIN_CONFIG_DIR:=$DATA_DIR/jellyfin/config}"
: "${JELLYFIN_CACHE_DIR:=$DATA_DIR/jellyfin/cache}"

PODS_DIR="$HS_DIR/pods"
SECRETS_FILE="$HS_DIR/secrets.env"
STATE_FILE="$HS_DIR/state.env"
CADDYFILE=/etc/caddy/Caddyfile
CERT_DIR=/etc/ssl/tailscale
QUADLET_DIR=/etc/containers/systemd

TS_HOST=""
BASE_URL=""      # https://<host> or https://<host>:<port> when HTTPS_PORT is not 443

# ------------------------------------------------------------------ helpers --
log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

show_config() {
  if [ "$CONF_LOADED" = 1 ]; then
    info "config file: $CONF"
  else
    warn "no config file at $CONF, so the built-in defaults are in use."
    if [ -f "$SCRIPT_DIR/homeserver.conf.example" ]; then
      warn "homeserver.conf.example is never read: copy it to homeserver.conf and edit that copy."
    fi
  fi
  info "ports: seafile=$SEAFILE_PORT baikal=$BAIKAL_PORT jellyfin=$JELLYFIN_PORT | public: http=$HTTP_PORT https=$HTTPS_PORT baikal-https=$BAIKAL_HTTPS_PORT"
}

require_root() { [ "$(id -u)" -eq 0 ] || die "run as root: sudo ./homeserver.sh ${1:-install}"; }

wait_http() {  # url timeout_seconds label
  local url="$1" timeout="$2" label="$3" code="" i=0
  while [ "$i" -lt "$timeout" ]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)"
    case "$code" in 200|301|302|303|401) info "$label is up (HTTP $code)"; return 0 ;; esac
    sleep 5; i=$((i + 5))
  done
  warn "$label did not become ready within ${timeout}s (last HTTP code: ${code:-none})"
  return 1
}

# ---------------------------------------------------------------- preflight --
preflight() {
  log "Preflight checks"
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "${ID:-}" != debian ] || [ "${VERSION_ID:-}" != 13 ]; then
    warn "this script targets Debian 13; found ${PRETTY_NAME:-unknown}. Continuing."
  fi
  command -v apt-get >/dev/null 2>&1 || die "apt-get not found: Debian/Ubuntu only"
  check_space
}

validate_config() {
  local names=(HTTP_PORT HTTPS_PORT BAIKAL_HTTPS_PORT SEAFILE_PORT BAIKAL_PORT JELLYFIN_PORT) n v seen=" "
  for n in "${names[@]}"; do
    v="${!n}"
    case "$v" in ''|*[!0-9]*) die "$n must be a number (got '$v')" ;; esac
    if [ "$v" -lt 1 ] || [ "$v" -gt 65535 ]; then die "$n must be between 1 and 65535 (got $v)"; fi
    case "$seen" in *" $v "*) die "port $v is used more than once in your config (see $n)" ;; esac
    seen="$seen$v "
  done
  case "$CERT_MODE" in caddy|files) ;; *) die "CERT_MODE must be 'caddy' or 'files' (got '$CERT_MODE')" ;; esac
}

# Fails unless every partition that will hold images, data or media has enough free space.
# Folders that share a partition are added together.
check_space() {
  if [ "$SKIP_SPACE_CHECK" = 1 ]; then warn "disk space check skipped (SKIP_SPACE_CHECK=1)"; return 0; fi
  log "Checking free disk space"
  local -A need avail mnt_of desc
  add_need() {  # path required_gb label
    local path="$1" gb="$2" label="$3" probe="$1" dev free_kb mnt
    while [ ! -e "$probe" ] && [ "$probe" != / ]; do probe="$(dirname "$probe")"; done
    read -r dev free_kb mnt < <(df -Pk "$probe" | awk 'NR==2 {print $1, $4, $6}')
    need[$dev]=$(( ${need[$dev]:-0} + gb ))
    avail[$dev]=$(( free_kb / 1024 / 1024 ))
    mnt_of[$dev]="$mnt"
    desc[$dev]="${desc[$dev]:-}        - ${label}: ${gb} GB  (${path})"$'\n'
  }
  add_need /var/lib/containers   "$MIN_FREE_GB_IMAGES"   "container images"
  add_need "$SEAFILE_SHARED_DIR" "$MIN_FREE_GB_SEAFILE"  "Seafile data"
  add_need "$SEAFILE_MARIADB_DIR" 2                      "Seafile database"
  add_need "$BAIKAL_DATA_DIR"     1                      "Baikal"
  add_need "$JELLYFIN_CONFIG_DIR" "$MIN_FREE_GB_JELLYFIN" "Jellyfin metadata"
  add_need "$JELLYFIN_CACHE_DIR"  "$MIN_FREE_GB_JELLYFIN" "Jellyfin cache and transcodes"
  add_need "$MEDIA_MOVIES"        "$MIN_FREE_GB_MEDIA"   "movies"
  add_need "$MEDIA_SHOWS"         "$MIN_FREE_GB_MEDIA"   "shows"

  local dev failed=0
  for dev in "${!need[@]}"; do
    printf '    %-20s %5s GB free, %5s GB wanted   (%s)\n' "${mnt_of[$dev]}" "${avail[$dev]}" "${need[$dev]}" "$dev"
    if [ "${avail[$dev]}" -lt "${need[$dev]}" ]; then
      failed=1
      printf '      ^ NOT ENOUGH SPACE. This partition is needed for:\n%s' "${desc[$dev]}"
    fi
  done
  if [ "$failed" = 1 ]; then
    die "not enough free space (see above). Enlarge the partition, point the folders at a bigger disk in
homeserver.conf, or lower the MIN_FREE_GB_* values. See README: 'Disk space and partitions'.
To skip this check deliberately: SKIP_SPACE_CHECK=1."
  fi
  info "disk space OK"
}

check_ports() {
  command -v ss >/dev/null 2>&1 || return 0
  local pair port pod
  for pair in "$SEAFILE_PORT:seafile-stack" "$BAIKAL_PORT:baikal-prod" "$JELLYFIN_PORT:jellyfin-prod"; do
    port="${pair%%:*}"; pod="${pair##*:}"
    if ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN && ! podman pod exists "$pod" 2>/dev/null; then
      warn "port $port is already in use by something else; the $pod pod will fail to start"
    fi
  done
}

# ----------------------------------------------------------------- prereqs --
prereqs() {
  require_root prereqs
  preflight
  log "Installing packages (podman, caddy, helpers)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y podman caddy curl jq gettext-base openssl python3 ca-certificates iproute2 vim
  info "podman: $(podman --version)"
  info "caddy:  $(caddy version 2>/dev/null | head -1)"
}

# --------------------------------------------------------------- tailscale --
resolve_ts_host() {
  # Priority: explicit config > live Tailscale name > last saved name
  if [ -n "$TS_HOSTNAME" ]; then
    TS_HOST="$TS_HOSTNAME"
  else
    TS_HOST=""
    if command -v tailscale >/dev/null 2>&1; then
      TS_HOST="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')" || true
    fi
    if [ -z "$TS_HOST" ] && [ -f "$STATE_FILE" ]; then
      # shellcheck disable=SC1090
      . "$STATE_FILE"
    fi
  fi
  [ -n "$TS_HOST" ] || die "cannot determine the Tailscale hostname. Run: sudo ./homeserver.sh tailscale"
  mkdir -p "$HS_DIR"; chmod 700 "$HS_DIR"
  printf 'TS_HOST=%s\n' "$TS_HOST" > "$STATE_FILE"
  BASE_URL="https://$TS_HOST"
  if [ "$HTTPS_PORT" != 443 ]; then BASE_URL="$BASE_URL:$HTTPS_PORT"; fi
}

tailscale_setup() {
  require_root tailscale
  log "Tailscale"
  if ! command -v tailscale >/dev/null 2>&1; then
    info "installing Tailscale with the official installer (https://tailscale.com/install.sh)"
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  systemctl enable --now tailscaled

  local state
  state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' || true)"
  if [ "$state" != Running ]; then
    local args=(up)
    if [ -n "$TS_AUTHKEY" ]; then args+=(--authkey="$TS_AUTHKEY"); fi
    if [ -n "$TS_NODE_NAME" ]; then args+=(--hostname="$TS_NODE_NAME"); fi
    info "running: tailscale ${args[*]/--authkey=*/--authkey=...}"
    info "if a login URL is printed, open it in a browser and approve this machine."
    tailscale "${args[@]}"
  else
    info "already connected to the tailnet"
  fi

  resolve_ts_host
  info "this machine is: $TS_HOST"

  if [ -z "$(tailscale status --json | jq -r '(.CertDomains // [])[]' 2>/dev/null)" ]; then
    warn "Tailscale reports no HTTPS certificate domains. Enable MagicDNS AND 'HTTPS Certificates'"
    warn "in the Tailscale admin console (DNS page), or HTTPS will not work."
  fi
}

# ----------------------------------------------------- secrets and folders --
load_secrets() {
  mkdir -p "$HS_DIR"; chmod 700 "$HS_DIR"
  if [ ! -f "$SECRETS_FILE" ]; then
    if [ -d "$SEAFILE_MARIADB_DIR" ] && [ -n "$(ls -A "$SEAFILE_MARIADB_DIR" 2>/dev/null)" ]; then
      die "$SEAFILE_MARIADB_DIR already contains a database but $SECRETS_FILE does not exist.
Create $SECRETS_FILE with the EXISTING passwords (MARIADB_ROOT_PASSWORD, MARIADB_PASSWORD,
SEAFILE_ADMIN_PASSWORD), mode 600, then re-run. New random ones would not match the database."
    fi
    log "Generating passwords in $SECRETS_FILE"
    local gen='openssl rand -base64 36 | tr -dc A-Za-z0-9 | head -c 28'
    umask 077
    {
      printf 'MARIADB_ROOT_PASSWORD=%s\n' "$(bash -c "$gen")"
      printf 'MARIADB_PASSWORD=%s\n'      "$(bash -c "$gen")"
      printf 'SEAFILE_ADMIN_PASSWORD=%s\n' "$(bash -c "$gen")"
    } > "$SECRETS_FILE"
    umask 022
  fi
  chmod 600 "$SECRETS_FILE"
  # shellcheck disable=SC1090
  . "$SECRETS_FILE"
  : "${MARIADB_ROOT_PASSWORD:?missing in $SECRETS_FILE}"
  : "${MARIADB_PASSWORD:?missing in $SECRETS_FILE}"
  : "${SEAFILE_ADMIN_PASSWORD:?missing in $SECRETS_FILE}"
}

make_dirs() {
  log "Creating data folders under $DATA_DIR"
  mkdir -p "$SEAFILE_MARIADB_DIR" "$SEAFILE_SHARED_DIR" \
           "$BAIKAL_CONFIG_DIR" "$BAIKAL_DATA_DIR" \
           "$JELLYFIN_CONFIG_DIR" "$JELLYFIN_CACHE_DIR" \
           "$MEDIA_MOVIES" "$MEDIA_SHOWS" "$PODS_DIR"
  chmod 700 "$PODS_DIR"
}

# ----------------------------------------------------------------- render ---
render_pods() {
  log "Rendering pod YAMLs into $PODS_DIR"
  export TS_HOST BASE_URL HS_TZ SEAFILE_ADMIN_EMAIL MARIADB_ROOT_PASSWORD MARIADB_PASSWORD SEAFILE_ADMIN_PASSWORD \
         SEAFILE_IMAGE MARIADB_IMAGE BAIKAL_IMAGE JELLYFIN_IMAGE \
         SEAFILE_PORT BAIKAL_PORT JELLYFIN_PORT \
         SEAFILE_MARIADB_DIR SEAFILE_SHARED_DIR BAIKAL_CONFIG_DIR BAIKAL_DATA_DIR \
         JELLYFIN_CONFIG_DIR JELLYFIN_CACHE_DIR MEDIA_MOVIES MEDIA_SHOWS
  local vars='${TS_HOST} ${BASE_URL} ${HS_TZ} ${SEAFILE_ADMIN_EMAIL} ${MARIADB_ROOT_PASSWORD} ${MARIADB_PASSWORD} ${SEAFILE_ADMIN_PASSWORD}
    ${SEAFILE_IMAGE} ${MARIADB_IMAGE} ${BAIKAL_IMAGE} ${JELLYFIN_IMAGE}
    ${SEAFILE_PORT} ${BAIKAL_PORT} ${JELLYFIN_PORT}
    ${SEAFILE_MARIADB_DIR} ${SEAFILE_SHARED_DIR} ${BAIKAL_CONFIG_DIR} ${BAIKAL_DATA_DIR}
    ${JELLYFIN_CONFIG_DIR} ${JELLYFIN_CACHE_DIR} ${MEDIA_MOVIES} ${MEDIA_SHOWS}'
  local pair tpl out
  umask 077
  for pair in baikal:baikal-prod jellyfin:jellyfin-prod seafile:seafile-prod; do
    tpl="$SCRIPT_DIR/templates/${pair%%:*}.yaml.tpl"
    out="$PODS_DIR/${pair##*:}.yaml"
    [ -f "$tpl" ] || die "missing template $tpl"
    envsubst "$vars" < "$tpl" > "$out"
    chmod 600 "$out"
    info "wrote $out"
  done
  umask 022
}

# -------------------------------------------------------------- start pods --
start_pod() {  # unit-name yaml "folders this pod needs mounted"
  local unit="hs-$1" yaml="$2" dirs="${3:-}"
  if [ "$BOOT_START" = 1 ]; then
    mkdir -p "$QUADLET_DIR"
    cat > "$QUADLET_DIR/$unit.kube" <<Q_EOF
[Unit]
Description=$unit pod ($(basename "$yaml"))
After=network-online.target
Wants=network-online.target
# Do not start before the disks holding this pod's data/media are mounted
RequiresMountsFor=${dirs}

[Kube]
Yaml=$yaml

[Install]
WantedBy=multi-user.target
Q_EOF
    systemctl daemon-reload
    if ! systemctl restart "$unit.service"; then
      die "$unit.service failed to start. To see why, run:  journalctl -u $unit.service -n 50 --no-pager"
    fi
    info "started $unit.service (starts at boot)"
  else
    podman kube play --replace "$yaml"
    info "started $(basename "$yaml") with podman kube play (will NOT start at boot)"
  fi
}

start_all_pods() {
  start_pod baikal   "$PODS_DIR/baikal-prod.yaml"   "$BAIKAL_CONFIG_DIR $BAIKAL_DATA_DIR"
  start_pod jellyfin "$PODS_DIR/jellyfin-prod.yaml" "$JELLYFIN_CONFIG_DIR $JELLYFIN_CACHE_DIR $MEDIA_MOVIES $MEDIA_SHOWS"
  start_pod seafile  "$PODS_DIR/seafile-prod.yaml"  "$SEAFILE_MARIADB_DIR $SEAFILE_SHARED_DIR"
}

pods() {
  require_root pods
  command -v podman >/dev/null 2>&1 || die "podman not installed: run ./homeserver.sh prereqs"
  resolve_ts_host
  load_secrets
  make_dirs
  render_pods
  check_ports
  log "Starting pods (first start pulls images and can take several minutes)"
  start_all_pods
  seahub_settings
}

# --------------------------------------------------- seahub_settings update --
patch_seahub_file() {  # file base_url
  python3 - "$1" "$2" <<'PY'
import re, sys
path, base = sys.argv[1], sys.argv[2].rstrip('/')
s = open(path).read()

# drop any previous managed block
s = re.sub(r'\n?# BEGIN homeserver-setup.*?# END homeserver-setup\n?', '\n', s, flags=re.S)

# drop existing top-level assignments we manage (list values may span lines)
s = re.sub(r'(?ms)^[ \t]*CSRF_TRUSTED_ORIGINS[ \t]*=[ \t]*\[.*?\][ \t]*\n?', '', s)
for name in ("SERVICE_URL", "FILE_SERVER_ROOT", "CSRF_TRUSTED_ORIGINS"):
    s = re.sub(r'(?m)^[ \t]*' + name + r'[ \t]*=.*\n?', '', s)

s = s.rstrip('\n') + '\n'
s += (
    '\n# BEGIN homeserver-setup (managed by homeserver.sh; edits inside are overwritten)\n'
    'SERVICE_URL = "%(b)s"\n'
    'FILE_SERVER_ROOT = "%(b)s/seafhttp"\n'
    'CSRF_TRUSTED_ORIGINS = ["%(b)s"]\n'
    '# END homeserver-setup\n'
) % {"b": base}
open(path, "w").write(s)
PY
}

seahub_settings() {
  require_root seahub
  resolve_ts_host
  local conf="$SEAFILE_SHARED_DIR/seafile/conf"
  local f="$conf/seahub_settings.py"
  log "Seafile: updating seahub_settings.py for $BASE_URL"

  info "waiting for Seafile to finish first-time setup (up to 10 minutes)"
  wait_http "http://127.0.0.1:${SEAFILE_PORT}/" 600 "Seafile" || true
  [ -f "$f" ] || { warn "$f not found yet; re-run later with: sudo ./homeserver.sh seahub"; return 0; }

  local before after
  before="$(sha256sum "$f" | cut -d' ' -f1)"
  cp -a "$f" "$f.bak.$(date +%Y%m%d-%H%M%S)"
  patch_seahub_file "$f" "$BASE_URL"

  # Older layouts keep SERVICE_URL in ccnet.conf as well
  if [ -f "$conf/ccnet.conf" ] && grep -q '^SERVICE_URL' "$conf/ccnet.conf"; then
    cp -a "$conf/ccnet.conf" "$conf/ccnet.conf.bak.$(date +%Y%m%d-%H%M%S)"
    sed -i -E "s#^(SERVICE_URL[[:space:]]*=[[:space:]]*).*#\\1${BASE_URL}#" "$conf/ccnet.conf"
    after="changed-ccnet"
  fi
  after="${after:-}$(sha256sum "$f" | cut -d' ' -f1)"

  if [ "$after" != "$before" ]; then
    info "settings changed; restarting Seafile"
    podman restart seafile-stack-seafile
    wait_http "http://127.0.0.1:${SEAFILE_PORT}/" 300 "Seafile" || true
  else
    info "settings already correct; no restart needed"
  fi
}

# -------------------------------------------------------------------- caddy --
write_cert_renewal() {
  cat > /usr/local/sbin/hs-renew-cert.sh <<R_EOF
#!/bin/sh
set -eu
tailscale cert --cert-file "$CERT_DIR/$TS_HOST.crt" --key-file "$CERT_DIR/$TS_HOST.key" "$TS_HOST"
chown root:caddy "$CERT_DIR/$TS_HOST.crt" "$CERT_DIR/$TS_HOST.key"
chmod 644 "$CERT_DIR/$TS_HOST.crt"
chmod 640 "$CERT_DIR/$TS_HOST.key"
systemctl reload caddy
R_EOF
  chmod 755 /usr/local/sbin/hs-renew-cert.sh
  cat > /etc/systemd/system/hs-renew-cert.service <<'S_EOF'
[Unit]
Description=Renew Tailscale HTTPS certificate
After=tailscaled.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/hs-renew-cert.sh
S_EOF
  cat > /etc/systemd/system/hs-renew-cert.timer <<'S_EOF'
[Unit]
Description=Weekly Tailscale certificate renewal

[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=1h

[Install]
WantedBy=timers.target
S_EOF
  systemctl daemon-reload
  systemctl enable --now hs-renew-cert.timer
}

# Prints the Caddyfile to stdout (pure function, no side effects).
render_caddyfile() {
  local tls_line="" site="$TS_HOST"
  if [ "$CERT_MODE" = files ]; then tls_line="tls $CERT_DIR/$TS_HOST.crt $CERT_DIR/$TS_HOST.key"; fi
  if [ "$HTTPS_PORT" != 443 ]; then site="$TS_HOST:$HTTPS_PORT"; fi
  cat <<C_EOF
# Managed by homeserver.sh. Re-running the script regenerates this file.

{
	# We provide our own HTTP -> HTTPS redirect below, on the configured HTTP port
	auto_https disable_redirects
}

# Redirect plain HTTP to HTTPS
:${HTTP_PORT} {
	redir ${BASE_URL}{uri} permanent
}

# Seafile at the root, Jellyfin under /jellyfin
${site} {
	${tls_line}
	encode zstd gzip
	header {
		Strict-Transport-Security "max-age=31536000"
		X-Content-Type-Options "nosniff"
		Referrer-Policy "same-origin"
	}

	handle /jellyfin/* {
		reverse_proxy 127.0.0.1:${JELLYFIN_PORT}
	}

	handle {
		reverse_proxy 127.0.0.1:${SEAFILE_PORT}
	}
}

# Baikal gets its own HTTPS port so it can use the root path (/admin/, /dav.php)
${TS_HOST}:${BAIKAL_HTTPS_PORT} {
	${tls_line}
	encode zstd gzip
	header {
		Strict-Transport-Security "max-age=31536000"
		X-Content-Type-Options "nosniff"
		Referrer-Policy "same-origin"
	}

	redir /.well-known/caldav  /dav.php 301
	redir /.well-known/carddav /dav.php 301

	reverse_proxy 127.0.0.1:${BAIKAL_PORT}
}
C_EOF
}

caddy_setup() {
  require_root caddy
  resolve_ts_host
  log "Caddy (HTTPS via Tailscale certificates, mode: $CERT_MODE)"
  id caddy >/dev/null 2>&1 || die "user 'caddy' not found: run ./homeserver.sh prereqs"

  case "$CERT_MODE" in
    caddy)
      local def=/etc/default/tailscaled
      touch "$def"
      if grep -q '^TS_PERMIT_CERT_UID=' "$def"; then
        sed -i 's/^TS_PERMIT_CERT_UID=.*/TS_PERMIT_CERT_UID=caddy/' "$def"
      else
        echo 'TS_PERMIT_CERT_UID=caddy' >> "$def"
      fi
      systemctl restart tailscaled
      sleep 3
      ;;
    files)
      mkdir -p "$CERT_DIR"
      tailscale cert --cert-file "$CERT_DIR/$TS_HOST.crt" --key-file "$CERT_DIR/$TS_HOST.key" "$TS_HOST" \
        || die "tailscale cert failed. Enable HTTPS Certificates + MagicDNS in the Tailscale admin console."
      chown root:caddy "$CERT_DIR/$TS_HOST.crt" "$CERT_DIR/$TS_HOST.key"
      chmod 644 "$CERT_DIR/$TS_HOST.crt"; chmod 640 "$CERT_DIR/$TS_HOST.key"
      write_cert_renewal
      ;;
  esac

  local new backup=""
  new="$(mktemp)"
  render_caddyfile > "$new"
  caddy fmt --overwrite "$new" >/dev/null 2>&1 || true
  if ! caddy validate --config "$new" --adapter caddyfile; then
    rm -f "$new"
    die "the generated Caddyfile is invalid (validation output above)"
  fi

  if [ -f "$CADDYFILE" ] && ! cmp -s "$new" "$CADDYFILE"; then
    backup="$CADDYFILE.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "$CADDYFILE" "$backup"
    info "existing Caddyfile backed up to $backup"
  fi
  install -m 644 "$new" "$CADDYFILE"
  rm -f "$new"

  systemctl enable caddy
  if ! systemctl reload-or-restart caddy; then
    if [ -n "$backup" ]; then
      cp -a "$backup" "$CADDYFILE"
      systemctl reload-or-restart caddy || true
      warn "restored the previous Caddyfile"
    fi
    die "caddy failed to load the new config. To see why, run:  journalctl -u caddy -n 50 --no-pager"
  fi
  info "Caddy is running with $CADDYFILE"
}

# ----------------------------------------------------------- update / remove --
update_images() {
  require_root update
  log "Pulling images and restarting pods"
  local img
  for img in "$BAIKAL_IMAGE" "$JELLYFIN_IMAGE" "$SEAFILE_IMAGE" "$MARIADB_IMAGE"; do podman pull "$img"; done
  resolve_ts_host; load_secrets
  render_pods        # pick up any change made in homeserver.conf
  start_all_pods
}

# Stops and disables Caddy and removes the Caddyfile, but ONLY if this script generated it.
# The Caddyfile is backed up into the directory the script was run from before it is removed.
remove_caddy_config() {
  if [ ! -f "$CADDYFILE" ]; then
    info "no Caddyfile at $CADDYFILE: Caddy left alone."
    return 0
  fi
  if ! grep -q '^# Managed by homeserver.sh' "$CADDYFILE"; then
    warn "$CADDYFILE was not generated by this script, so Caddy and its config were left alone."
    return 0
  fi
  local backup_dir backup
  backup_dir="$(pwd -P)"
  backup="$backup_dir/Caddyfile.backup-$(date +%Y%m%d-%H%M%S)"
  if ! cp -a "$CADDYFILE" "$backup" 2>/dev/null; then
    warn "could not write a backup to $backup_dir, so Caddy and its Caddyfile were left alone."
    warn "Run the script from a folder you can write to, or back up $CADDYFILE yourself first."
    return 0
  fi
  if [ -n "${SUDO_USER:-}" ]; then
    chown "$SUDO_USER:$(id -gn "$SUDO_USER" 2>/dev/null || echo "$SUDO_USER")" "$backup" 2>/dev/null || true
  fi
  systemctl disable --now caddy 2>/dev/null || true
  rm -f "$CADDYFILE"
  info "Caddy stopped and disabled."
  info "Caddyfile backed up to: $backup"
  info "and removed from:       $CADDYFILE"
  if compgen -G "$CADDYFILE.bak.*" >/dev/null; then
    info "Older Caddyfile backups remain in $(dirname "$CADDYFILE")/ ($(basename "$CADDYFILE").bak.*)."
  fi
}

uninstall() {
  require_root uninstall
  log "Removing pods and their systemd units (data in $DATA_DIR is KEPT)"
  local u
  for u in hs-baikal hs-jellyfin hs-seafile; do
    systemctl stop "$u.service" 2>/dev/null || true
    rm -f "$QUADLET_DIR/$u.kube"
  done
  systemctl daemon-reload
  podman pod rm -f baikal-prod jellyfin-prod seafile-stack 2>/dev/null || true
  systemctl disable --now hs-renew-cert.timer 2>/dev/null || true
  rm -f /etc/systemd/system/hs-renew-cert.* /usr/local/sbin/hs-renew-cert.sh
  remove_caddy_config
  info ""
  info "Left in place: Tailscale, $DATA_DIR, $HS_DIR (including secrets.env, which matches the existing database)."
  info "To bring everything back later: sudo ./homeserver.sh install   (it re-enables Caddy and regenerates the Caddyfile)."
  info ""
  info "To delete all data as well:  sudo rm -rf $DATA_DIR $HS_DIR   (this cannot be undone)"
}

summary() {
  cat <<SUM

================================================================================
 Install finished. Open these from any device on your tailnet:

   Seafile   ${BASE_URL}/
   Jellyfin  ${BASE_URL}/jellyfin/
   Baikal    https://${TS_HOST}:${BAIKAL_HTTPS_PORT}/admin/      (first-run setup wizard)
   CalDAV    https://${TS_HOST}:${BAIKAL_HTTPS_PORT}/dav.php

 Seafile admin:  ${SEAFILE_ADMIN_EMAIL}
 Passwords:      ${SECRETS_FILE}   (root only)
 Media folders:  ${MEDIA_MOVIES}  and  ${MEDIA_SHOWS}  (appear in Jellyfin as /movies and /shows)

 Jellyfin:       set its Base URL to /jellyfin by hand, or /jellyfin/ returns 404.
                 Open http://127.0.0.1:${JELLYFIN_PORT} on this machine (README section 5).

 To check that everything works, run the commands in the README section
 "Checking that it works" yourself, in your own terminal.
================================================================================
SUM
}

install_all() {
  require_root install
  prereqs
  tailscale_setup
  load_secrets
  pods
  caddy_setup
  summary
}

usage() {
  cat <<U_EOF
Usage: sudo ./homeserver.sh <command>

  install      Everything below, in order (safe to re-run)
  prereqs      Install podman, caddy, vim and helper packages (runs the disk space check)
  check-space  Only check that the partitions are big enough
  tailscale    Install Tailscale and join the tailnet
  pods         Render YAMLs, start Baikal/Jellyfin/Seafile, update seahub_settings.py
  seahub       Re-apply the hostname in Seafile's seahub_settings.py (use after a rename)
  caddy        (Re)write the Caddyfile and reload Caddy
  update       Pull newer images and restart the pods
  uninstall    Remove pods and units, stop Caddy and remove its Caddyfile (backed up here; keeps your data)

Config: ${CONF}  (see homeserver.conf.example)
Troubleshooting commands are in the README; you run them yourself.
U_EOF
}

main() {
  local cmd="${1:-help}"
  case "$cmd" in
    install|pods|caddy|update) validate_config; show_config ;;
  esac
  case "$cmd" in
    install)     install_all ;;
    prereqs)     prereqs ;;
    check-space) preflight_space_only ;;
    tailscale)   tailscale_setup ;;
    pods)        pods ;;
    seahub)      seahub_settings ;;
    caddy)       caddy_setup ;;
    update)      update_images ;;
    uninstall)   uninstall ;;
    help|-h|--help) usage ;;
    *) usage >&2; die "unknown command: $cmd" ;;
  esac
}

preflight_space_only() { check_space; }

# Allow sourcing for tests without running main
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
