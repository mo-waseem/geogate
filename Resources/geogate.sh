#!/bin/bash
# GeoGate service (runs as root from launchd).
#   geogate.sh run                 check country, apply rules once (default)
#   geogate.sh watch               run on every network change (used by launchd)
#   geogate.sh install <username>  install the service; <username> may edit the rules
#   geogate.sh uninstall           remove the service and every block it added
#
# Rules file: one rule per line, "<domain> <CC>[,<CC>...]", e.g. "facebook.com AE".
# The domain and all its subdomains work only while the public IP country is in the list.
# Fails closed: if the country cannot be found, every rule blocks.

DIR="${GG_DIR:-/Library/Application Support/GeoGate}"
HOSTS="${GG_HOSTS:-/etc/hosts}"
RESOLVER="${GG_RESOLVER:-/etc/resolver}"
LABEL="com.geogate.service"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
TAG="# geogate"
RULES="$DIR/rules.txt"
STATUS="$DIR/status.txt"

flush_dns() {
  [ -n "$GG_HOSTS" ] && return  # test mode
  dscacheutil -flushcache 2>/dev/null
  killall -HUP mDNSResponder 2>/dev/null
}

remove_hosts_lines() {
  local tmp; tmp=$(mktemp) || return 1
  grep -v "$TAG\$" "$HOSTS" > "$tmp"
  cat "$tmp" > "$HOSTS"  # cat keeps the file's owner and permissions
  rm -f "$tmp"
}

run() {
  local loc
  loc="${GG_LOC-$(curl -s --max-time 5 https://www.cloudflare.com/cdn-cgi/trace | sed -n 's/^loc=//p')}"
  [[ "$loc" =~ ^[A-Z]{2}$ ]] || loc=""

  # The rules file is user-writable and we run as root: accept only strict formats.
  local domain_re='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'
  local cc_re='^[A-Z]{2}(,[A-Z]{2})*$'
  local blocked=() domain countries rest
  if [ -f "$RULES" ]; then
    while read -r domain countries rest || [ -n "$domain" ]; do
      domain=$(printf '%s' "$domain" | tr 'A-Z' 'a-z')
      countries=$(printf '%s' "$countries" | tr 'a-z' 'A-Z')
      [[ "$domain" =~ $domain_re && "$countries" =~ $cc_re ]] || continue
      [[ -n "$loc" && ",$countries," == *",$loc,"* ]] || blocked+=("$domain")
    done < "$RULES"
  fi

  local changed=0 d h f want have
  # 1) /etc/hosts: the domain and www. (works in every app and browser).
  want=$(for d in "${blocked[@]}"; do for h in "$d" "www.$d"; do
    printf '0.0.0.0 %s %s\n:: %s %s\n' "$h" "$TAG" "$h" "$TAG"; done; done)
  have=$(grep "$TAG\$" "$HOSTS")
  if [ "$want" != "$have" ]; then
    remove_hosts_lines
    [ -n "$want" ] && printf '%s\n' "$want" >> "$HOSTS"
    changed=1
  fi

  # 2) /etc/resolver/<domain>: sends DNS for the domain and ALL subdomains to a dead port.
  mkdir -p "$RESOLVER"
  for f in "$RESOLVER"/*; do
    [ -f "$f" ] && head -1 "$f" | grep -q "^$TAG" || continue
    case " ${blocked[*]} " in *" ${f##*/} "*) ;; *) rm -f "$f"; changed=1 ;; esac
  done
  for d in "${blocked[@]}"; do
    [ -e "$RESOLVER/$d" ] && continue  # ours already, or the user's own file: leave it
    printf '%s\nnameserver 127.0.0.1\nport 1\n' "$TAG" > "$RESOLVER/$d"
    changed=1
  done

  [ $changed = 1 ] && { flush_dns; echo "$(date '+%F %T') country=${loc:-unknown} blocked=[${blocked[*]}]"; }

  { echo "country=${loc:-unknown}"
    echo "checked=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "blocked=${blocked[*]}"
  } > "$STATUS.tmp" && chmod 644 "$STATUS.tmp" && mv -f "$STATUS.tmp" "$STATUS"
}

# Prints a line each time the network changes (VPN connects, drops or switches, Wi-Fi changes),
# plus "tick" every 2 seconds. Ends when scutil ends.
network_events() {
  { printf '%s\n' 'n.add State:/Network/Global/IPv4' 'n.add State:/Network/Global/IPv6' \
      'n.add State:/Network/Global/DNS' 'n.add State:/Network/Interface/[^/]+/IPv4 pattern' 'n.watch'
    exec sleep 2147483647  # keeps scutil's input open
  } | scutil &
  local pid=$!
  while kill -0 $pid 2>/dev/null; do sleep 2; echo tick; done
}

rules_mtime() { stat -f %m "$RULES" 2>/dev/null; }

# Long-running mode used by launchd: check on every network change, when the
# rules file changes, and every BACKUP seconds in case an event is missed.
watch() {
  local BACKUP="${GG_BACKUP:-60}" line last_rules last_check m
  run; last_rules=$(rules_mtime); last_check=$SECONDS
  ${GG_EVENTS:-network_events} | {
    while read -r line; do
      if [ "$line" != tick ]; then
        while read -r -t 1 line; do :; done  # wait until the burst of changes settles
        run
        sleep 4; run  # again: some VPNs report the change before traffic uses the tunnel
        while read -r -t 1 line; do :; done  # skip changes we already handled
        last_check=$SECONDS
      fi
      m=$(rules_mtime)
      if [ "$m" != "$last_rules" ] || [ $((SECONDS - last_check)) -ge "$BACKUP" ]; then
        run; last_rules=$m; last_check=$SECONDS
      fi
    done
    echo "$(date '+%F %T') network watcher stopped, restarting"
    kill 0  # ends the whole job; launchd starts it again
  }
}

# Version 1.0 was called "Domain Guard": stop its service, keep its rules, remove its blocks.
migrate_domain_guard() {
  local old_dir="${GG_OLD_DIR:-/Library/Application Support/DomainGuard}"
  local old_plist="/Library/LaunchDaemons/com.domainguard.service.plist" f tmp
  [ -f "$old_plist" ] || [ -d "$old_dir" ] || return 0
  launchctl bootout system/com.domainguard.service 2>/dev/null
  rm -f "$old_plist" 2>/dev/null
  [ -f "$old_dir/rules.txt" ] && [ ! -f "$RULES" ] && cp "$old_dir/rules.txt" "$RULES"
  tmp=$(mktemp) && grep -v '# domainguard$' "$HOSTS" > "$tmp"; cat "$tmp" > "$HOSTS"; rm -f "$tmp"
  for f in "$RESOLVER"/*; do
    [ -f "$f" ] && head -1 "$f" | grep -q '^# domainguard' && rm -f "$f"
  done
  rm -rf "$old_dir"
  echo "$(date '+%F %T') moved from Domain Guard"
}

install() {
  local user="$1"
  id -u "$user" >/dev/null 2>&1 || { echo "unknown user: $user" >&2; exit 1; }
  mkdir -p "$DIR" && chown root:wheel "$DIR" && chmod 755 "$DIR"
  cp "$0" "$DIR/geogate.sh" && chown root:wheel "$DIR/geogate.sh" && chmod 755 "$DIR/geogate.sh"
  migrate_domain_guard
  [ -f "$RULES" ] || printf 'facebook.com AE\n' > "$RULES"
  chown "$user" "$RULES" && chmod 644 "$RULES"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$DIR/geogate.sh</string><string>watch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/var/log/geogate.log</string>
  <key>StandardErrorPath</key><string>/var/log/geogate.log</string>
</dict>
</plist>
EOF
  chown root:wheel "$PLIST" && chmod 644 "$PLIST"
  launchctl bootout "system/$LABEL" 2>/dev/null
  launchctl bootstrap system "$PLIST"
}

uninstall() {
  launchctl bootout "system/$LABEL" 2>/dev/null
  rm -f "$PLIST"
  remove_hosts_lines
  for f in "$RESOLVER"/*; do
    [ -f "$f" ] && head -1 "$f" | grep -q "^$TAG" && rm -f "$f"
  done
  flush_dns
  rm -rf "$DIR"
}

case "${1:-run}" in
  run) run ;;
  watch) watch ;;
  install) install "$2" ;;
  uninstall) uninstall ;;
  *) echo "usage: $0 [run|install <user>|uninstall]" >&2; exit 2 ;;
esac
