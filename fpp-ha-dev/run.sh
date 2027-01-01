#!/bin/bash
set -e

# ============================================================
# FPP - Falcon Player App for Home Assistant (Dev)
# NOTE: This file is duplicated in fpp-ha/run.sh — keep in sync
# ============================================================

# Mark as container so FPP skips hardware-specific checks
if [ -f "/.dockerenv" ]; then
    echo "docker" > /etc/fpp/container
fi

PERSISTENT_DIR="/data/fpp-media"
SYNC_INTERVAL=30

# ------------------------------------------------------------------
# Persistent Storage Detection
# ------------------------------------------------------------------
# Check if HA supervisor already provides persistent storage at
# /home/fpp/media (via data:rw map with path: in config.yaml).
# If so, skip all manual persistence logic.
MEDIA_DEV=$(stat -c "%d" /home/fpp/media 2>/dev/null || echo "")
ROOT_DEV=$(stat -c "%d" / 2>/dev/null || echo "")
if [ -n "$MEDIA_DEV" ] && [ -n "$ROOT_DEV" ] && [ "$MEDIA_DEV" != "$ROOT_DEV" ]; then
    echo "[fpp] Supervisor persistent storage active at /home/fpp/media" >&2
    PERSISTENCE_NEEDED=false
else
    echo "[fpp] Persistent storage: $PERSISTENT_DIR" >&2
    PERSISTENCE_NEEDED=true
fi

BIND_MOUNT_OK=false
SYNC_PID=""

if [ "$PERSISTENCE_NEEDED" = true ]; then
    mkdir -p "$PERSISTENT_DIR"
    if mount --bind "$PERSISTENT_DIR" /home/fpp/media 2>&1; then
        BIND_MOUNT_OK=true
        echo "[fpp] Bind mount active" >&2
    else
        echo "[fpp] Using rsync-based persistence" >&2
        # Restore persistent data on subsequent runs
        if [ -f "$PERSISTENT_DIR/settings" ]; then
            echo "[fpp] Restoring persistent data..." >&2
            cp -a "$PERSISTENT_DIR/." /home/fpp/media/ 2>&1
        fi
    fi
fi

# ------------------------------------------------------------------
# FPP Initialization
# ------------------------------------------------------------------
mkdir -p /home/fpp/media/logs
/opt/fpp/src/fppinit start

# First-run save + sync loop (only when we manage persistence ourselves)
if [ "$PERSISTENCE_NEEDED" = true ] && [ "$BIND_MOUNT_OK" = false ]; then
    if [ ! -f "$PERSISTENT_DIR/settings" ]; then
        echo "[fpp] Saving initial defaults to persistent storage..." >&2
        cp -a /home/fpp/media/. "$PERSISTENT_DIR/" 2>&1
    fi
    (
        while true; do
            sleep "$SYNC_INTERVAL"
            # Use flock to avoid concurrent rsync --delete races (e.g. with final sync on shutdown)
            if command -v flock >/dev/null 2>&1; then
                flock -n /tmp/fpp-rsync.lock rsync -a --delete /home/fpp/media/ "$PERSISTENT_DIR/" >/dev/null 2>&1 || true
            else
                rsync -a --delete /home/fpp/media/ "$PERSISTENT_DIR/" >/dev/null 2>&1 || true
            fi
        done
    ) &
    SYNC_PID=$!
    echo "[fpp] Sync loop started (PID $SYNC_PID, every ${SYNC_INTERVAL}s)" >&2
fi

# ------------------------------------------------------------------
# Container setup
# ------------------------------------------------------------------
echo "docker" > /etc/fpp/container 2>/dev/null || true

# Apply settings
sed -i 's/^HostName = .*/HostName = "fpp-docker"/' /home/fpp/media/settings || true
sed -i 's/^HostDescription = .*/HostDescription = "Home Assistant FPP"/' /home/fpp/media/settings || true

# ------------------------------------------------------------------
# Configure Web UI port (host_network mode: Supervisor port mappings are
# not applied by Docker, so Apache must bind to the configured port)
# ------------------------------------------------------------------
WEB_PORT=80
if [ -n "${SUPERVISOR_TOKEN:-}" ]; then
    _cfg_port=$(curl -fsS --max-time 5 -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
        http://supervisor/addons/self/info 2>/dev/null \
        | tr -d '\n' \
        | sed -n 's/.*"80\/tcp"[[:space:]]*:[[:space:]]*"\{0,1\}\([0-9][0-9]*\)"\{0,1\}.*/\1/p' \
        | head -n 1)
    case "${_cfg_port:-}" in
        ''|*[!0-9]*) ;;
        *)
            if [ "$_cfg_port" -ge 1 ] && [ "$_cfg_port" -le 65535 ]; then
                WEB_PORT="$_cfg_port"
            fi
            ;;
    esac
fi
echo "$WEB_PORT" > /run/fpp-web-port
echo "[fpp] Web UI port: $WEB_PORT" >&2

APACHE_PORT_FILE="/etc/apache2/.fpp-web-port"
OLD_WEB_PORT=80
if [ -f "$APACHE_PORT_FILE" ]; then
    _old_port=$(cat "$APACHE_PORT_FILE" 2>/dev/null || echo 80)
    case "${_old_port:-}" in
        ''|*[!0-9]*) ;;
        *) OLD_WEB_PORT="$_old_port" ;;
    esac
fi
# Rewrite Apache listeners/vhosts to WEB_PORT. Always run (idempotent) so
# configs left half-patched by older versions are repaired too. Handles bare
# ports, IPv4 wildcards and bracketed IPv6 (e.g. "Listen [::]:80"), plus
# FPP master's FPP_HTTP_PORT define.
_rewrite_conf() {
    local _file="$1" _line _new="" _real
    _real=$(readlink -f "$_file" 2>/dev/null || echo "$_file")
    [ -f "$_real" ] || return 0
    while IFS= read -r _line || [ -n "$_line" ]; do
        if [[ "$_line" =~ ^([[:space:]]*Listen[[:space:]]+)((\[[^]]+\]|[0-9.*]+):)?(80|${OLD_WEB_PORT})([[:space:]]|$) ]]; then
            _line="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${WEB_PORT}${BASH_REMATCH[5]}"
        elif [[ "$_line" =~ ^([[:space:]]*<VirtualHost[[:space:]]+[^:>]*:)(80|${OLD_WEB_PORT})(>) ]]; then
            _line="${BASH_REMATCH[1]}${WEB_PORT}${BASH_REMATCH[3]}"
        elif [[ "$_line" =~ ^([[:space:]]*Define[[:space:]]+FPP_HTTP_PORT[[:space:]]+)[0-9]+([[:space:]]*)$ ]]; then
            _line="${BASH_REMATCH[1]}${WEB_PORT}${BASH_REMATCH[2]}"
        fi
        _new+="$_line"$'\n'
    done < "$_real"
    printf '%s' "$_new" > "$_real" 2>/dev/null || true
}
for _conf in /etc/apache2/ports.conf /etc/apache2/sites-enabled/* \
             /etc/apache2/sites-available/* /etc/apache2/conf-enabled/* \
             /etc/apache2/conf-available/*; do
    [ -f "$_conf" ] || continue
    _rewrite_conf "$_conf"
done

# FPP master supports a configurable HTTP port via the FPP_HTTP_PORT Apache
# define and the HTTPPort setting (used by PHP/fppd for URLs and mDNS).
if grep -q 'FPP_HTTP_PORT' /etc/apache2/sites-enabled/* /opt/fpp/etc/apache2.site 2>/dev/null; then
    sed -i '/^HTTPPort[[:space:]]*=/d' /home/fpp/media/settings 2>/dev/null || true
    if [ "$WEB_PORT" != "80" ]; then
        echo "HTTPPort = \"${WEB_PORT}\"" >> /home/fpp/media/settings 2>/dev/null || true
    fi
fi
echo "$WEB_PORT" > "$APACHE_PORT_FILE" 2>/dev/null || true

# ------------------------------------------------------------------
# Fix permissions for web UI write access
# ------------------------------------------------------------------
# fppinit sets ownership to fpp:fpp, but PHP-FPM may run as www-data.
# Prefer group permissions over world-writable; fall back to a+rwX only if needed.
echo "[fpp] Setting permissions..." >&2
chown -R fpp:www-data /home/fpp/media 2>/dev/null || chown -R fpp:fpp /home/fpp/media 2>/dev/null || true
if ! chmod -R g+rwX /home/fpp/media 2>&1; then
    chmod -R a+rwX /home/fpp/media 2>&1 || true
fi
# Best effort: ensure www-data can write via group membership for new files
usermod -a -G fpp www-data 2>/dev/null || usermod -aG fpp www-data 2>/dev/null || true

# ------------------------------------------------------------------
# Signal handling
# ------------------------------------------------------------------
cleanup() {
    echo "[fpp] Shutting down..." >&2
    if [ -n "$SYNC_PID" ]; then
        echo "[fpp] Final sync..." >&2
        kill "$SYNC_PID" 2>/dev/null || true
        # Final sync with flock to avoid racing the background loop
        if command -v flock >/dev/null 2>&1; then
            flock -w 5 /tmp/fpp-rsync.lock rsync -a --delete /home/fpp/media/ "$PERSISTENT_DIR/" >/dev/null 2>&1 || rsync -a --delete /home/fpp/media/ "$PERSISTENT_DIR/" >/dev/null 2>&1 || true
        else
            rsync -a --delete /home/fpp/media/ "$PERSISTENT_DIR/" >/dev/null 2>&1 || true
        fi
    fi
    [ -n "$APACHE_PID" ] && kill "$APACHE_PID" 2>/dev/null || true
    # Stop Avahi and D-Bus (best effort; pidfiles may not exist)
    [ -f /run/avahi-daemon/pid ] && kill "$(cat /run/avahi-daemon/pid)" 2>/dev/null || true
    [ -f /run/dbus/pid ] && kill "$(cat /run/dbus/pid)" 2>/dev/null || true
    wait 2>/dev/null || true
    echo "[fpp] Shutdown complete" >&2
    exit 0
}
trap cleanup SIGTERM SIGINT

# ------------------------------------------------------------------
# Start services
# ------------------------------------------------------------------
# D-Bus system bus - required for Avahi
# FPP uses libavahi-client which contacts avahi-daemon via D-Bus;
# without a system bus the client fails with "Daemon not running"
# (Warning 43) even if the avahi socket exists.
echo "[fpp] Starting D-Bus..." >&2
mkdir -p /run/dbus
if [ -S /run/dbus/system_bus_socket ]; then
    echo "[fpp] D-Bus already running" >&2
elif /usr/bin/dbus-daemon --system --fork 2>&1; then
    echo "[fpp] D-Bus started" >&2
    sleep 1
else
    echo "[fpp] WARNING: D-Bus failed to start (mDNS discovery may fail)" >&2
fi

# Avahi (mDNS) daemon - required for FPP network discovery
# Without it fppd raises Warning 43 ("mDNS/Avahi client failure").
# --no-drop-root/--no-chroot: the add-on sandbox grants neither SETUID/
# SETGID nor SYS_CHROOT, which privilege drop + chroot helper require.
echo "[fpp] Starting avahi-daemon..." >&2
mkdir -p /run/avahi-daemon
if [ -S /run/avahi-daemon/socket ]; then
    echo "[fpp] avahi-daemon already running" >&2
elif /usr/sbin/avahi-daemon --no-drop-root --no-chroot -D; then
    sleep 1
    if [ -S /run/avahi-daemon/socket ]; then
        echo "[fpp] avahi-daemon started" >&2
    else
        echo "[fpp] WARNING: avahi-daemon exited immediately - check for another mDNS stack on UDP 5353" >&2
    fi
else
    echo "[fpp] WARNING: avahi-daemon failed to start (mDNS discovery disabled)" >&2
fi

echo "[fpp] Starting FPP daemon..." >&2
/opt/fpp/scripts/fppd_start

echo "[fpp] Starting web server..." >&2
mkdir -p /run/php

PHP_FPM=""
for p in php-fpm8.4 php-fpm8.3 php-fpm8.2 php-fpm; do
    if command -v "$p" >/dev/null 2>&1; then
        PHP_FPM=$(command -v "$p")
        echo "[fpp] Found PHP-FPM: $PHP_FPM" >&2
        break
    fi
done

if [ -n "$PHP_FPM" ]; then
    PHP_CONFIG=$(find /etc/php -maxdepth 3 -name "php-fpm.conf" 2>/dev/null | head -1)
    if [ -n "$PHP_CONFIG" ]; then
        echo "[fpp] Starting $PHP_FPM with config $PHP_CONFIG" >&2
        "$PHP_FPM" --fpm-config "$PHP_CONFIG" 2>&1
        echo "[fpp] PHP-FPM started successfully" >&2
    else
        echo "[fpp] WARNING: No php-fpm.conf found, starting $PHP_FPM without config" >&2
        "$PHP_FPM" 2>&1
    fi
else
    echo "[fpp] WARNING: php-fpm binary not found" >&2
fi

/usr/sbin/apache2ctl -D FOREGROUND &
APACHE_PID=$!
echo "[fpp] Apache started (PID $APACHE_PID)" >&2

wait "$APACHE_PID"
