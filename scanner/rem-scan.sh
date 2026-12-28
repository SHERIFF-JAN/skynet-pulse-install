#!/bin/sh
# ==================================================================
#  REM SCANNER on an OpenWrt router — one command for everything.
#  Installed as /usr/bin/rem-scan by scanner/install-scanner.sh.
#
#    rem-scan run        scan now (cron runs this), result goes to the cloud
#    rem-scan check      test the binding code: fetch host configs from the cloud
#    rem-scan status     settings, schedule, last scan
#    rem-scan log        last scan log
#    rem-scan every N    scan every N hours (1,2,3,4,6,8,12,24; 0 = off)
#    rem-scan uninstall  remove the scanner from the router
#
#  The scanner must measure the provider's network, not the VPN. If the
#  router's default route goes through a VPN, the scanner runs as user
#  "remscan" and only its traffic is routed straight to the WAN.
# ==================================================================
set -u

CONF=/etc/rem-scanner/settings
LIB=/usr/lib/rem-scanner
RUN=/tmp/rem-scanner
LOG=$RUN/scan.log
LOCK=$RUN/lock
USR=remscan
UID_=7337
TABLE=173      # busybox ip: table id must be 1..255
PRIO=7337
MARK=0x7337
CRONTAB=/etc/crontabs/root

# settings (written by the installer, root only)
CODE=""; NET=""; ISP=""; SCOPE=all; WAN_IF=wan; EVERY=6; EXTRA=""
[ -f "$CONF" ] && . "$CONF"

say(){ printf '%s\n' "$*"; }
log(){ printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; logger -t rem-scan "$*" 2>/dev/null || :; }
die(){ say "[ERR ] $*" >&2; log "error: $*"; exit 1; }

need_root(){ [ "$(id -u)" = 0 ] || die "run as root"; }

# ---- scanner user -------------------------------------------------
ensure_user(){
  grep -q "^$USR:" /etc/passwd 2>/dev/null && return 0
  grep -q "^$USR:" /etc/group 2>/dev/null || echo "$USR:x:$UID_:" >>/etc/group
  echo "$USR:x:$UID_:$UID_:REM Scanner:$RUN:/bin/false" >>/etc/passwd
  [ -f /etc/shadow ] && ! grep -q "^$USR:" /etc/shadow && echo "$USR:*:0:0:99999:7:::" >>/etc/shadow
  return 0
}

# ---- VPN bypass -----------------------------------------------------
wan_dev=""; wan_gw=""
wan_info(){
  st=$(ubus call "network.interface.$WAN_IF" status 2>/dev/null) || st=""
  if [ -n "$st" ] && command -v jsonfilter >/dev/null 2>&1; then
    wan_dev=$(echo "$st" | jsonfilter -e '@.l3_device' 2>/dev/null)
    wan_gw=$(echo "$st" | jsonfilter -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null | head -n1)
  fi
  [ "$wan_gw" = "0.0.0.0" ] && wan_gw=""
}

route_dev(){ ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1; }

BYPASS=""
bypass_on(){
  wan_info
  [ -n "$wan_dev" ] || { log "WAN '$WAN_IF' not found — scanning over the default route"; return 0; }
  cur=$(route_dev)
  if [ "$cur" = "$wan_dev" ]; then
    log "default route is WAN ($wan_dev) — no VPN bypass needed"; return 0
  fi
  log "default route is '$cur' (VPN?) — routing scanner traffic straight to WAN $wan_dev${wan_gw:+ via $wan_gw}"
  if [ -n "$wan_gw" ]; then
    ip route replace default via "$wan_gw" dev "$wan_dev" table $TABLE || return 1
  else
    ip route replace default dev "$wan_dev" table $TABLE || return 1
  fi
  # keep the LAN / link routes in the scanner's table too (only the default route changes)
  # shellcheck disable=SC2086
  ip route show table main 2>/dev/null | grep -v '^default' | grep -v '^0\.0\.0\.0/1' | grep -v '^128\.0\.0\.0/1' |
    while read -r r; do ip route replace $r table $TABLE 2>/dev/null; done
  ip rule del priority $PRIO 2>/dev/null
  if ip rule add uidrange $UID_-$UID_ lookup $TABLE priority $PRIO 2>/dev/null; then
    BYPASS=uid
  elif command -v nft >/dev/null 2>&1; then
    nft delete table inet remscan 2>/dev/null
    nft -f - <<EOF || return 1
table inet remscan {
  chain out {
    type route hook output priority mangle; policy accept;
    meta skuid $UID_ meta mark set $MARK
  }
  chain post {
    type nat hook postrouting priority srcnat; policy accept;
    meta mark $MARK oifname "$wan_dev" masquerade
  }
}
EOF
    ip rule add fwmark $MARK lookup $TABLE priority $PRIO || return 1
    BYPASS=mark
  else
    log "neither 'ip rule uidrange' (ip-full) nor nft available — install ip-full"; return 1
  fi
  return 0
}

bypass_off(){
  [ -n "$BYPASS" ] || return 0
  ip rule del priority $PRIO 2>/dev/null
  ip route flush table $TABLE 2>/dev/null
  [ "$BYPASS" = mark ] && nft delete table inet remscan 2>/dev/null
  BYPASS=""
}

# ---- binary -------------------------------------------------------
BIN=$RUN/rem-scanner
unpack(){
  [ -f "$LIB/rem-scanner.gz" ] || die "scanner is not installed ($LIB/rem-scanner.gz missing)"
  mkdir -p "$RUN/home" "$RUN/results" || die "cannot create $RUN"
  free_kb=$(df -k "$RUN" 2>/dev/null | awk 'NR==2{print $4}')
  [ -z "$free_kb" ] || [ "$free_kb" -gt 40000 ] || die "not enough space in $RUN (${free_kb} KB free, need ~40 MB)"
  gunzip -c "$LIB/rem-scanner.gz" >"$BIN.tmp" && mv "$BIN.tmp" "$BIN" || { rm -f "$BIN.tmp"; die "cannot unpack the scanner"; }
  chmod 755 "$BIN"
  chown -R $USR:$USR "$RUN/home" "$RUN/results" 2>/dev/null
  chmod 700 "$RUN/home"
}

# go runtime: stay well inside the router's RAM
mem_env(){
  total=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)
  lim=$(( ${total:-262144} / 1024 / 3 ))
  [ "$lim" -lt 48 ] && lim=48
  echo "GOMEMLIMIT=${lim}MiB"
}

run_scanner(){ # args…
  env_="REM_SCANNER_HOME=$RUN/home REM_DEVICE=$(cat /proc/sys/kernel/hostname 2>/dev/null || echo router) $(mem_env)"
  if [ -n "$BYPASS" ] && command -v start-stop-daemon >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    env $env_ HOME="$RUN/home" start-stop-daemon -S -c $USR -x "$BIN" -- "$@"
  elif [ -n "$BYPASS" ]; then
    die "start-stop-daemon not found: cannot run the scanner outside the VPN"
  else
    # shellcheck disable=SC2086
    env $env_ "$BIN" "$@"
  fi
}

cleanup(){
  bypass_off
  rm -f "$BIN" "$BIN.tmp"
  # keep the 3 newest results
  ls -1t "$RUN"/results/scan-*.json 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f" "${f%.json}.csv"; done
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = $$ ] && rm -rf "$LOCK"
}

take_lock(){
  if ! mkdir "$LOCK" 2>/dev/null; then
    pid=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then die "a scan is already running (pid $pid)"; fi
    rm -rf "$LOCK"; mkdir "$LOCK" || die "cannot take $LOCK"
  fi
  echo $$ >"$LOCK/pid"
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
}

# ---- commands -----------------------------------------------------
cmd_run(){
  need_root
  [ -n "$CODE" ] || die "binding code is not set: run install-scanner.sh again"
  mkdir -p "$RUN"
  [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 200000 ] && mv "$LOG" "$LOG.old"
  take_lock
  log "scan started"
  ensure_user
  unpack
  bypass_on || die "VPN bypass failed — scan cancelled (results would measure the VPN)"
  set -- -auto -code "$CODE" -scope "$SCOPE" -out "$RUN/results"
  [ -n "$NET" ] && set -- "$@" -net "$NET"
  [ -n "$ISP" ] && set -- "$@" -isp "$ISP"
  # shellcheck disable=SC2086
  set -- "$@" $EXTRA
  run_scanner "$@" >>"$LOG" 2>&1
  rc=$?
  if [ $rc = 0 ]; then log "scan finished"; else log "scan failed (exit $rc)"; fi
  return $rc
}

cmd_check(){
  need_root
  [ -n "$CODE" ] || die "binding code is not set"
  mkdir -p "$RUN" || die "cannot create $RUN"; take_lock; ensure_user; unpack
  bypass_on || die "VPN bypass failed"
  out=$(run_scanner -code "$CODE" -getconfig 2>&1); rc=$?
  n=$(echo "$out" | sed -n 's/^CONFIG_JSON //p' | grep -o '"link"' | wc -l)
  if [ $rc = 0 ] && [ "$n" -gt 0 ]; then say "[ OK ] cloud linked, hosts to test: $n"; return 0; fi
  echo "$out" | tail -n 5
  die "cannot get configs from the cloud (check the binding code)"
}

cron_line(){ # $1 hours
  m=$(( $(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -dc 0-9 | cut -c1-4 | sed 's/^0*//;s/^$/0/') % 60 ))
  case "$1" in
    24) echo "$m 4 * * * /usr/bin/rem-scan run >/dev/null 2>&1 # rem-scanner";;
    *)  echo "$m */$1 * * * /usr/bin/rem-scan run >/dev/null 2>&1 # rem-scanner";;
  esac
}

cmd_every(){
  need_root
  h="${1:-}"
  case "$h" in 0|1|2|3|4|6|8|12|24) ;; *) die "hours: 1, 2, 3, 4, 6, 8, 12 or 24 (0 = off)";; esac
  touch "$CRONTAB"
  grep -v '# rem-scanner$' "$CRONTAB" >"$CRONTAB.tmp"; mv "$CRONTAB.tmp" "$CRONTAB"
  [ "$h" = 0 ] || cron_line "$h" >>"$CRONTAB"
  if [ -f "$CONF" ]; then
    grep -v '^EVERY=' "$CONF" >"$CONF.tmp"; echo "EVERY=$h" >>"$CONF.tmp"; mv "$CONF.tmp" "$CONF"; chmod 600 "$CONF"
  fi
  /etc/init.d/cron enable 2>/dev/null; /etc/init.d/cron restart 2>/dev/null
  if [ "$h" = 0 ]; then say "[ OK ] auto-scan off"; else say "[ OK ] auto-scan every $h h"; fi
}

cmd_status(){
  ver=$(cat "$LIB/version" 2>/dev/null || echo "?")
  say "REM Scanner $ver"
  if [ -n "$CODE" ]; then say "cloud:     linked"; else say "cloud:     NOT linked"; fi
  say "network:   ${NET:-—}   isp: ${ISP:-all}   scope: $SCOPE"
  line=$(grep '# rem-scanner$' "$CRONTAB" 2>/dev/null | head -n1)
  if [ -n "$line" ]; then say "auto-scan: every ${EVERY} h  ($line)"; else say "auto-scan: off"; fi
  if [ -d "$LOCK" ]; then say "now:       scanning (pid $(cat "$LOCK/pid" 2>/dev/null))"; fi
  [ -f "$LOG" ] && say "last:      $(grep -E 'scan (finished|failed|started)' "$LOG" | tail -n1)"
  wan_info; say "WAN:       ${wan_dev:-?} ${wan_gw:+via $wan_gw}   default route: $(route_dev)"
}

cmd_log(){ [ -f "$LOG" ] && tail -n "${1:-60}" "$LOG" || say "no log yet"; }

cmd_uninstall(){
  need_root
  cmd_every 0 >/dev/null
  rm -rf "$LIB" /etc/rem-scanner "$RUN" "$LOCK"
  sed -i "/^$USR:/d" /etc/passwd /etc/group 2>/dev/null
  [ -f /etc/shadow ] && sed -i "/^$USR:/d" /etc/shadow
  rm -f /usr/bin/rem-scan
  say "[ OK ] REM Scanner removed"
}

case "${1:-status}" in
  run)       cmd_run ;;
  check)     cmd_check ;;
  status)    cmd_status ;;
  log)       shift; cmd_log "$@" ;;
  every)     shift; cmd_every "$@" ;;
  uninstall) cmd_uninstall ;;
  *) sed -n '6,11p' "$0" | sed 's/^#   //'; exit 2 ;;
esac
