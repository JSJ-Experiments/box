#!/system/bin/sh
# Event-driven Mihomo network auto-route switcher (zero polling / zero battery drain).
# Triggered by net.inotify on /data/misc/net changes and once on box startup.
# Opt-in via enable_mihomo_auto_route="true" in /data/adb/box/settings.ini.
# Only updates the configured auto groups on transport/profile changes;
# manual selections in Main Proxy / Manual Select / Clean IP are never overwritten.

export PATH="/data/adb/magisk:/data/adb/ksu/bin:/data/adb/ap/bin:$PATH:/system/bin:/data/data/com.termux/files/usr/bin"

BASE_DIR="/data/adb/box"
SETTINGS_FILE="${BASE_DIR}/settings.ini"

if [ ! -f "${SETTINGS_FILE}" ]; then
  exit 0
fi

. "${SETTINGS_FILE}"

if [ "${enable_mihomo_auto_route:-false}" != "true" ]; then
  exit 0
fi

API="${mihomo_auto_route_api:-http://127.0.0.1:9090}"
ROUTE_GROUP="${mihomo_auto_route_group:-Auto ARM}"
CELL_TARGET="${mihomo_auto_route_cell_target:-ARM CM6}"
WIFI_TARGET="${mihomo_auto_route_wifi_target:-ARM CT}"
TSJP_GROUP="${mihomo_auto_tsjp_group:-}"
TSJP_CELL_TARGET="${mihomo_auto_tsjp_cell_target:-TSJP CM6}"
TSJP_WIFI_TARGET="${mihomo_auto_tsjp_wifi_target:-TSJP CT}"
CLEAN_GROUP="${mihomo_auto_clean_group:-}"
CLEAN_CELL_TARGET="${mihomo_auto_clean_cell_target:-cf-hu-cm6-pc-via-arm}"
CLEAN_WIFI_TARGET="${mihomo_auto_clean_wifi_target:-Clean IP CT}"
WIFI_SSIDS="${mihomo_auto_route_wifi_ssids:-}"

STATE_DIR="${BASE_DIR}/run/state"
STATE_FILE="${STATE_DIR}/last_route_profile"
LOCK_FILE="${STATE_DIR}/route_switch.lock"
LOG_FILE="${BASE_DIR}/run/netroute.log"

mkdir -p "${STATE_DIR}" >/dev/null 2>&1 || true

log_msg() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "${LOG_FILE}" 2>/dev/null || true
  if [ -f "${LOG_FILE}" ] && [ "$(wc -l < "${LOG_FILE}" 2>/dev/null || echo 0)" -gt 120 ]; then
    tail -n 80 "${LOG_FILE}" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "${LOG_FILE}" 2>/dev/null || true
  fi
}

url_encode_path() {
  printf '%s' "$1" | sed 's/%/%25/g; s/ /%20/g'
}

MODE="${1:-event}"
FORCE="false"
if [ "${MODE}" = "--force" ]; then
  FORCE="true"
elif [ "${MODE}" = "--boot" ]; then
  FORCE="true"
  i=0
  while [ "$i" -lt 15 ]; do
    curl -sf --max-time 1 "${API}/version" >/dev/null 2>&1 && break
    sleep 1
    i=$((i + 1))
  done
elif [ "${MODE}" = "--async" ]; then
  now=$(date +%s)
  printf '%s\n' "${now}" > "${LOCK_FILE}"
  sleep 1
  latest=$(cat "${LOCK_FILE}" 2>/dev/null || echo 0)
  [ "${latest}" != "${now}" ] && exit 0
fi

ssid_matches_list() {
  local needle list item needle_lc item_lc
  needle="$1"
  list="$2"
  needle_lc=$(printf '%s' "$needle" | tr 'A-Z' 'a-z')
  old_ifs="$IFS"
  IFS=','
  for item in $list; do
    item_lc=$(printf '%s' "$item" | tr 'A-Z' 'a-z')
    if [ -n "$item_lc" ] && [ "$needle_lc" = "$item_lc" ]; then
      IFS="$old_ifs"
      return 0
    fi
  done
  IFS="$old_ifs"
  return 1
}

detect_profile() {
  local conn net_id info ssid
  # Filter dumpsys connectivity directly to avoid Android ARG_MAX limits
  conn=$(dumpsys connectivity 2>/dev/null | grep -E "Active default network:|NetworkAgentInfo\{network\{" | head -n 20)
  net_id=$(printf '%s\n' "$conn" | sed -n 's/.*Active default network: *\([0-9][0-9]*\).*/\1/p' | head -n1)
  if [ -z "$net_id" ]; then
    echo "none:no_active_net"
    return 0
  fi

  info=$(printf '%s\n' "$conn" | grep "NetworkAgentInfo{network{${net_id}}" | head -n1)
  if printf '%s' "$info" | grep -q "Transports: CELLULAR"; then
    echo "cm6:cellular"
    return 0
  fi

  if printf '%s' "$info" | grep -q "Transports: WIFI"; then
    ssid=$(printf '%s\n' "$info" | sed -n 's/.*SSID: "\([^"]*\)".*/\1/p' | head -n1)
    if [ -z "$ssid" ] || [ "$ssid" = "<unknown ssid>" ]; then
      ssid=$(cmd wifi status 2>/dev/null | sed -n 's/.*Wifi is connected to "\([^"]*\)".*/\1/p' | head -n1)
    fi
    if ssid_matches_list "$ssid" "$WIFI_SSIDS"; then
      echo "ct:wifi:${ssid}"
    else
      echo "ct:wifi_other:${ssid:-unknown}"
    fi
    return 0
  fi

  echo "none:other_transport"
}

detected=$(detect_profile)
profile="${detected%%:*}"
detail="${detected#*:}"

if [ "${profile}" = "none" ]; then
  log_msg "skip (${detail})"
  exit 0
fi

prev=""
[ -f "${STATE_FILE}" ] && prev=$(cat "${STATE_FILE}" 2>/dev/null || true)

if [ "${FORCE}" != "true" ] && [ "${profile}" = "${prev}" ]; then
  exit 0
fi

if [ "${profile}" = "cm6" ]; then
  route_target="${CELL_TARGET}"
  tsjp_target="${TSJP_CELL_TARGET}"
  clean_target="${CLEAN_CELL_TARGET}"
else
  route_target="${WIFI_TARGET}"
  tsjp_target="${TSJP_WIFI_TARGET}"
  clean_target="${CLEAN_WIFI_TARGET}"
fi

switch_group() {
  local grp="$1"
  local tgt="$2"
  local enc
  [ -z "${grp}" ] || [ -z "${tgt}" ] && return 0
  enc=$(url_encode_path "${grp}")
  curl -sf --max-time 2 -X PUT -H "Content-Type: application/json" \
    -d "{\"name\":\"${tgt}\"}" "${API}/proxies/${enc}" >/dev/null 2>&1
}

ok1=1; switch_group "${ROUTE_GROUP}" "${route_target}" || ok1=0
ok2=1; switch_group "${TSJP_GROUP}" "${tsjp_target}" || ok2=0
ok3=1; switch_group "${CLEAN_GROUP}" "${clean_target}" || ok3=0

if [ "${ok1}" = "1" ] && [ "${ok2}" = "1" ] && [ "${ok3}" = "1" ]; then
  printf '%s\n' "${profile}" > "${STATE_FILE}"
  log_msg "switched -> ${profile} (${detail}): ${ROUTE_GROUP}=${route_target}${TSJP_GROUP:+, ${TSJP_GROUP}=${tsjp_target}}${CLEAN_GROUP:+, ${CLEAN_GROUP}=${clean_target}}"
else
  log_msg "api_error (${detail}): ok1=${ok1} ok2=${ok2} ok3=${ok3}"
fi
