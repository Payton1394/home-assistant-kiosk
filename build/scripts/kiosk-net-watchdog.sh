#!/bin/bash
# kiosk-net-watchdog.sh -- run every minute by kiosk-net-watchdog.timer, on wired and Wi-Fi kiosks alike.
#
# Pings the default gateway over the link the kiosk is actually using (Ethernet when it has a carrier and a
# default route, otherwise Wi-Fi) and, while the gateway stays silent, escalates one step at a time:
#
#   1. FAIL_THRESHOLD failed checks in a row: restart NetworkManager (at most every RESTART_COOLDOWN s).
#   2. Still down after that:
#        Wi-Fi    -- if the Wi-Fi chip itself has stopped answering its driver (iw fails with -110, the
#                    brcmfmac firmware hang), reload the driver; a NetworkManager restart cannot revive it.
#        Ethernet -- take eth0 down and up.
#      (after STEP2_AFTER s of outage, at most every RELOAD_COOLDOWN s)
#   3. The gateway has been unreachable for REBOOT_AFTER s: reboot the Pi. At most once per REBOOT_COOLDOWN;
#      if the last watchdog reboot did not bring the network back (a whole-house outage, not this kiosk),
#      the next one waits REBOOT_BACKOFF, so an outage elsewhere never turns into a reboot loop.
#
# Why (2026-12-07): the Kitchen kiosk's Wi-Fi chip hung at 15:31 on 2026-12-06 (every driver call -110). The
# Pi ran on, cut off, for 18 hours: step 1 was the only remedy and it ran 314 times without effect, and the
# nightly reboot is sent over the network so it never arrived. The same hang happened on 2026-11-11.
#
# Testing: DRY_RUN=1 logs what would be done instead of doing it; TARGET, NOW, STATE_DIR, PERSIST_DIR, LOG and
# TEST_IW_LINK (what iw is taken to have said) can be set to walk the steps without touching the real state.

LOG=${LOG:-/home/kiosk/kiosk-net.log}
LOG_MAX_BYTES=20000000       # keep the log (it survives reboots: the evidence after a hang) but bounded
STATE_DIR=${STATE_DIR:-/run/kiosk-net-watchdog}               # cleared at boot
PERSIST_DIR=${PERSIST_DIR:-/var/lib/kiosk-net-watchdog}       # survives reboots
FAIL_THRESHOLD=2             # consecutive failed checks (one a minute) before step 1
RESTART_COOLDOWN=180         # s between NetworkManager restarts
STEP2_AFTER=180              # s of outage before step 2 (time for the NetworkManager restart to reconnect)
RELOAD_COOLDOWN=600          # s between driver reloads / eth0 bounces
REBOOT_AFTER=600             # s of continuous outage before a reboot
REBOOT_COOLDOWN=3600         # s between watchdog reboots
REBOOT_BACKOFF=21600         # s before another reboot when the last one did not help
NOW=${NOW:-$(date +%s)}

mkdir -p "$STATE_DIR" "$PERSIST_DIR"
timestamp() { date -d "@$NOW" "+%Y-%m-%d %H:%M:%S"; }
say() { echo "==== $(timestamp) watchdog: $* ====" >> "$LOG"; logger -t kiosk-net-watchdog "$*"; }
get() { cat "$1" 2>/dev/null || echo "${2:-0}"; }
act() { if [ -n "$DRY_RUN" ]; then say "DRY RUN, would run: $*"; else "$@"; fi; }

if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt "$LOG_MAX_BYTES" ]; then
  mv -f "$LOG" "$LOG.1"
fi

# The link in use.
if [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" = "1" ] && /usr/sbin/ip -4 route show default dev eth0 2>/dev/null | grep -q .; then
  IFACE=eth0
else
  IFACE=wlan0
fi
# Its own default gateway (no route = no connectivity: an empty target counts as a failed check).
TARGET=${TARGET:-$(/usr/sbin/ip -4 route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')}

gateway_ok() { [ -n "$TARGET" ] && ping -I "$IFACE" -c2 -W3 "$TARGET" >/dev/null 2>&1; }

if gateway_ok; then
  if [ -f "$STATE_DIR/down_since" ]; then
    say "$IFACE: gateway $TARGET answers again after $(( NOW - $(get "$STATE_DIR/down_since") ))s"
  fi
  rm -f "$STATE_DIR/down_since" "$STATE_DIR/restarted_once" "$PERSIST_DIR/reboot_unrecovered"
  echo 0 > "$STATE_DIR/fail_count"
  exit 0
fi

COUNT=$(( $(get "$STATE_DIR/fail_count") + 1 ))
echo "$COUNT" > "$STATE_DIR/fail_count"
[ -f "$STATE_DIR/down_since" ] || echo "$NOW" > "$STATE_DIR/down_since"
DOWN_FOR=$(( NOW - $(get "$STATE_DIR/down_since" "$NOW") ))
[ "$COUNT" -lt "$FAIL_THRESHOLD" ] && exit 0

# Step 3: down long enough -> reboot, unless a recent watchdog reboot rules it out.
if [ "$DOWN_FOR" -ge "$REBOOT_AFTER" ]; then
  LAST_REBOOT=$(get "$PERSIST_DIR/last_reboot")
  WAIT=$REBOOT_COOLDOWN
  [ -f "$PERSIST_DIR/reboot_unrecovered" ] && WAIT=$REBOOT_BACKOFF
  if [ $(( NOW - LAST_REBOOT )) -ge "$WAIT" ]; then
    say "$IFACE: no reply from gateway '$TARGET' for ${DOWN_FOR}s after the restarts above; rebooting the Pi"
    echo "$NOW" > "$PERSIST_DIR/last_reboot"
    echo "$NOW" > "$PERSIST_DIR/reboot_unrecovered"     # cleared by the first good check after the reboot
    sync
    act systemctl reboot
    exit 0
  fi
fi

# Step 1: restart NetworkManager.
LAST_RESTART=$(get "$STATE_DIR/last_restart")
if [ $(( NOW - LAST_RESTART )) -ge "$RESTART_COOLDOWN" ] && [ ! -f "$STATE_DIR/restarted_once" ]; then
  say "$IFACE: $COUNT consecutive ping failures to '$TARGET', restarting NetworkManager"
  {
    echo "--- iw dev wlan0 link ---"; timeout 10 iw dev wlan0 link 2>&1
    echo "--- nmcli dev show $IFACE ---"; timeout 10 nmcli dev show "$IFACE" 2>&1
    echo "--- journalctl -u NetworkManager (last 5 min) ---"; journalctl -u NetworkManager --since "5 minutes ago" 2>&1 | tail -40
    echo "--- dmesg (brcmf / eth0 / macb, last 20) ---"; dmesg 2>/dev/null | grep -E "brcmf|eth0|macb" | tail -20
  } >> "$LOG"
  act systemctl restart NetworkManager
  echo "$NOW" > "$STATE_DIR/last_restart"
  touch "$STATE_DIR/restarted_once"
  exit 0
fi

# Step 2: the restart did not help (given STEP2_AFTER s of outage to reconnect) -> reset the link itself.
LAST_RELOAD=$(get "$STATE_DIR/last_reload")
if [ "$DOWN_FOR" -ge "$STEP2_AFTER" ] && [ $(( NOW - LAST_RELOAD )) -ge "$RELOAD_COOLDOWN" ]; then
  echo "$NOW" > "$STATE_DIR/last_reload"
  if [ "$IFACE" = wlan0 ]; then
    if [ -n "$TEST_IW_LINK" ]; then LINK=$TEST_IW_LINK; RC=0   # test hook: pretend iw said this
    else LINK=$(timeout 10 iw dev wlan0 link 2>&1); RC=$?; fi
    if [ "$RC" -eq 124 ] || echo "$LINK" | grep -q -- "-110" || ! ip link show wlan0 >/dev/null 2>&1; then
      say "wlan0: the Wi-Fi chip is not answering its driver (${LINK:0:80}); reloading brcmfmac"
      dmesg 2>/dev/null | grep brcmf | tail -10 >> "$LOG"
      if [ -z "$DRY_RUN" ]; then
        if timeout 60 modprobe -r brcmfmac_cyw brcmfmac && timeout 60 modprobe brcmfmac; then
          sleep 5
          systemctl restart iwd NetworkManager
          say "wlan0: brcmfmac reloaded, iwd + NetworkManager restarted"
        else
          say "wlan0: the driver reload failed; the reboot step takes over at ${REBOOT_AFTER}s"
        fi
      else
        act modprobe -r brcmfmac_cyw brcmfmac
      fi
    else
      say "wlan0: still no gateway, but the Wi-Fi chip answers (${LINK:0:80}); not reloading the driver"
      act systemctl restart NetworkManager
    fi
  else
    say "eth0: still no gateway after the NetworkManager restart; taking eth0 down and up"
    act ip link set eth0 down
    [ -z "$DRY_RUN" ] && sleep 3
    act ip link set eth0 up
  fi
  exit 0
fi

# Between steps: the NetworkManager restart may be repeated on its own cooldown.
if [ $(( NOW - LAST_RESTART )) -ge "$RESTART_COOLDOWN" ]; then
  say "$IFACE: still no gateway after ${DOWN_FOR}s, restarting NetworkManager again"
  act systemctl restart NetworkManager
  echo "$NOW" > "$STATE_DIR/last_restart"
fi
