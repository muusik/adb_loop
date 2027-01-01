# shellcheck shell=sh
# shellcheck disable=SC2034  # the link_* variables are read by pull.sh
# link.sh: what the link to the phone is, in words: the Wi-Fi it is on (its generation, the band and channel, the access
# point's name, the signal, the rate the phone sends at), whether the screen is off and Wi-Fi's power save with it,
# battery saver, a VPN on the phone and which way adb goes. Sourced by pull.sh, which shows it while a pull runs.
#
# link_boost and link_unboost (below) turn Wi-Fi's power save off for a transfer, with a time limit kept on the phone.
#
# One adb call of about half a second (cmd wifi status, dumpsys deviceidle, settings, ip); not dumpsys wifi, which on a
# phone with a long connection history prints megabytes and took over a minute. ADB_LOOP_LINK=0 asks nothing.
#
# What slows a pull, measured on a Moto Z2 over wireless adb (2026-11-11): the screen off, ~7 → ~1 MB/s on the same
# 5 GHz access point, since Android turns on Wi-Fi's power save with it ("suspend optimizations"); 2.4 GHz with a weak
# signal, ~1 MB/s with the screen on.

# the phone's side, as lines; the WifiInfo line is Android's own (cmd wifi from Android 11, dumpsys wifi before)
# shellcheck disable=SC2016  # expanded on the phone
link_probe_cmd='cmd wifi status </dev/null 2>/dev/null | grep -m1 "WifiInfo:" || dumpsys wifi </dev/null 2>/dev/null | grep -m1 "mWifiInfo"
echo "screen: $(dumpsys deviceidle </dev/null 2>/dev/null | grep -m1 -o "mScreenOn=[a-z]*")"
echo "saver: $(settings get global low_power </dev/null 2>/dev/null)"
echo "suspendopt: $(settings get global wifi_suspend_optimizations_enabled </dev/null 2>/dev/null)"
echo "vpn: $(ip -o -4 addr 2>/dev/null | grep -m1 -oE "(tun|ppp|wg|ipsec)[0-9]+ +inet [0-9.]+")"
echo "vpnapp: $(dumpsys connectivity </dev/null 2>/dev/null | grep -m1 -oE "VPN:[A-Za-z0-9_.]+")"
p=$(cat /data/local/tmp/adb_loop_link.pid 2>/dev/null); [ -n "$p" ] && [ -d "/proc/$p" ] && echo "boost: $p"'

link_probe() {
  [ "${ADB_LOOP_LINK:-1}" != 0 ] || return 0
  case "${ANDROID_SERIAL:-}" in emulator-*) return 0 ;; esac
  timeout 10 adb exec-out "$link_probe_cmd" 2>/dev/null | tr -d '\r'
}

# sets the link_* variables from link_probe's text
link_read() {
  link_info=$(printf '%s\n' "$1" | grep -m1 -E 'WifiInfo')
  link_ssid=$(printf '%s' "$link_info" | sed -n 's/^[^"]*SSID: "\([^"]*\)".*/\1/p')
  link_bssid=$(printf '%s' "$link_info" | sed -n 's/.*BSSID: \([0-9a-f:]*\).*/\1/p')
  link_ip=$(printf '%s' "$link_info" | sed -n 's|.*IP: /\([0-9.]*\).*|\1|p')
  link_std=$(printf '%s' "$link_info" | sed -n 's/.*Wi-Fi standard: \([^,]*\),.*/\1/p')
  link_rssi=$(printf '%s' "$link_info" | sed -n 's/.*RSSI: \(-\{0,1\}[0-9]*\),.*/\1/p')
  link_tx=$(printf '%s' "$link_info" | sed -n 's/.*, Tx Link speed: \(-\{0,1\}[0-9]*\)Mbps.*/\1/p')
  [ -n "$link_tx" ] || link_tx=$(printf '%s' "$link_info" | sed -n 's/.*, Link speed: \(-\{0,1\}[0-9]*\)Mbps.*/\1/p')
  link_txmax=$(printf '%s' "$link_info" | sed -n 's/.*Max Supported Tx Link speed: \(-\{0,1\}[0-9]*\)Mbps.*/\1/p')
  link_freq=$(printf '%s' "$link_info" | sed -n 's/.*Frequency: \(-\{0,1\}[0-9]*\)MHz.*/\1/p')
  case "$link_info" in
    *"Supplicant state: COMPLETED"*) link_wifi=yes ;;
    "") link_wifi= ;;
    *) link_wifi=no ;;
  esac
  case "$1" in
    *"mScreenOn=true"*) link_screen=on ;;
    *"mScreenOn=false"*) link_screen=off ;;
    *) link_screen= ;;
  esac
  link_saver=$(printf '%s\n' "$1" | sed -n 's/^saver: //p')
  link_suspend=$(printf '%s\n' "$1" | sed -n 's/^suspendopt: //p')
  link_vpn_if=$(printf '%s\n' "$1" | sed -n 's/^vpn: \([a-z]*[0-9]*\) .*/\1/p')
  link_vpn_ip=$(printf '%s\n' "$1" | sed -n 's/^vpn: .* inet \([0-9.]*\)$/\1/p')
  # com.tailscale.ipn → tailscale
  link_vpn_app=$(printf '%s\n' "$1" | sed -n 's/^vpnapp: VPN:[a-z]*\.\([A-Za-z0-9_]*\).*/\1/p')
  [ -z "$link_vpn_if" ] || [ -n "$link_vpn_app" ] || link_vpn_app=$link_vpn_if
  # Wi-Fi's power save follows the screen unless the setting turns it off (unset is on)
  link_powersave=
  if [ "$link_screen" = off ] && [ "$link_suspend" != 0 ]; then link_powersave=on
  elif [ -n "$link_screen" ]; then link_powersave=off; fi
  if printf '%s\n' "$1" | grep -q '^boost: [0-9]'; then link_powersave=boosted; fi
  link_derive
}

# the names people know: Wi-Fi 4/5/6/7 (802.11n/ac/ax/be), the band, its channel, the signal in a word, adb's way
link_derive() {
  case "$link_std" in
    11be) link_gen="Wi-Fi 7" ;;
    11ax) if [ "${link_freq:-0}" -ge 5925 ]; then link_gen="Wi-Fi 6E"; else link_gen="Wi-Fi 6"; fi ;;
    11ac) link_gen="Wi-Fi 5" ;;
    11n) link_gen="Wi-Fi 4" ;;
    11ad) link_gen="WiGig" ;;
    "") link_gen= ;;
    *) link_gen="older Wi-Fi" ;;
  esac
  link_band=; link_channel=
  f=${link_freq:-0}
  if [ "$f" -ge 2400 ] && [ "$f" -lt 2500 ]; then
    link_band="2.4 GHz"
    if [ "$f" -eq 2484 ]; then link_channel=14; else link_channel=$(((f - 2407) / 5)); fi
  elif [ "$f" -ge 4900 ] && [ "$f" -lt 5925 ]; then
    link_band="5 GHz"; link_channel=$(((f - 5000) / 5))
  elif [ "$f" -ge 5925 ] && [ "$f" -lt 7200 ]; then
    link_band="6 GHz"; link_channel=$(((f - 5950) / 5))
  fi
  link_signal=
  if [ -n "$link_rssi" ] && [ "$link_rssi" -lt 0 ] && [ "$link_rssi" -gt -127 ]; then
    if [ "$link_rssi" -ge -55 ]; then link_signal=strong
    elif [ "$link_rssi" -ge -67 ]; then link_signal=good
    elif [ "$link_rssi" -ge -75 ]; then link_signal=fair
    else link_signal=weak; fi
  fi
  link_route=$(link_route)
}

# which way adb reaches the phone: over its Wi-Fi address (the LAN), its VPN address, USB, or the emulator
link_route() {
  serial=${ANDROID_SERIAL:-$(timeout 5 adb get-serialno 2>/dev/null)}
  case "$serial" in
    ""|unknown) echo "unknown" ;;
    emulator-*) echo "emulator" ;;
    *:*)
      host=${serial%:*}
      addr=$host
      case "$host" in *[!0-9.]*) addr=$(getent hosts "$host" 2>/dev/null | awk '{ print $1; exit }') ;; esac
      if [ -n "$link_vpn_ip" ] && [ "$addr" = "$link_vpn_ip" ]; then echo "VPN"
      elif [ -n "$link_ip" ] && [ "$addr" = "$link_ip" ]; then echo "LAN"
      else echo "network"; fi ;;
    *) echo "USB" ;;
  esac
}

# one line: "Wi-Fi 5, 5 GHz ch 116, wepiku, signal good (-68 dBm), 130 of 433 Mbit/s | screen on | VPN tailscale | adb over LAN"
link_summary() {
  if [ "$link_route" = emulator ]; then echo "the emulator"; return; fi
  if [ "$link_wifi" = yes ]; then
    s="${link_gen:-Wi-Fi}"
    [ -z "$link_band" ] || s="$s, $link_band ch $link_channel"
    s="$s, ${link_ssid:-hidden network}"
    [ -z "$link_signal" ] || s="$s, signal $link_signal ($link_rssi dBm)"
    if [ "${link_tx:--1}" -gt 0 ]; then
      if [ "${link_txmax:--1}" -gt 0 ]; then s="$s, $link_tx of $link_txmax Mbit/s"; else s="$s, $link_tx Mbit/s"; fi
    fi
  elif [ "$link_wifi" = no ]; then s="Wi-Fi not connected"
  else s="Wi-Fi unknown"; fi
  if [ "$link_powersave" = on ]; then s="$s | screen off: power save"
  elif [ "$link_powersave" = boosted ]; then s="$s | screen ${link_screen:-?}, power save off (boost)"
  elif [ -n "$link_screen" ]; then s="$s | screen $link_screen"; fi
  [ "$link_saver" != 1 ] || s="$s | battery saver"
  [ -z "$link_vpn_app" ] || s="$s | VPN $link_vpn_app"
  [ "$link_route" = unknown ] || s="$s | adb over $link_route"
  echo "$s"
}

# what in the link slows a pull, one hint a line; nothing when nothing does
link_hints() {
  [ "$link_route" != USB ] && [ "$link_route" != emulator ] || return 0
  [ "$link_powersave" != on ] ||
    echo "the screen is off, so Wi-Fi saves power and a pull runs several times slower: turn the screen on"
  [ "$link_saver" != 1 ] || echo "battery saver is on"
  [ "$link_band" != "2.4 GHz" ] || echo "the phone is on 2.4 GHz, several times slower than 5 GHz"
  [ "$link_signal" != weak ] || echo "the signal is weak ($link_rssi dBm)"
  [ "$link_route" != VPN ] || echo "adb goes over the VPN, not the LAN"
}

# --- the boost: Wi-Fi's power save off for a transfer
#
# With the screen off Android puts Wi-Fi in power save, and a transfer from an idle phone starts slowly or stalls (the
# Moto Z2, 2026-12-08: 4 MB in 5.2 s cold with the screen off, 1.4 s with the boost; once a stall of 260 s;
# docs/link.org). Android's cmd wifi force-hi-perf-mode turns it off, as root, but it has no time limit of its own: it
# holds until turned off or the phone restarts. So link_boost SECONDS, in one adb call, on the phone:
#
#   - takes a kernel wake lock (/sys/power/wake_lock, "name timeout_ns") that the kernel drops by itself 60 s after
#     SECONDS: while it is held the CPU does not suspend, so the timer below counts real time (a plain sleep on a
#     phone stops while the CPU suspends: a sleep 900 was still running after 27 minutes);
#   - turns hi-perf mode on;
#   - starts a timer of its own session (setsid -d, so that adb shell returns at once and the timer outlives adb's
#     connection) that after SECONDS turns hi-perf mode off, lets the wake lock go and logs "adb_loop: link boost
#     ended" in the phone's logcat.
#
# Called again it replaces the timer, so a long transfer renews it (pull.sh's monitor every 5 minutes). link_unboost
# ends it at once, as the scripts do when their transfer ends; the timer is for when they cannot (the machine gone, the
# script killed). A second job's boost replaces the first's, and the first's end then ends both: the second's transfer
# goes on, slower. Nothing on the emulator, or with ADB_LOOP_BOOST=0.
#
# It needs adb as root. An install on 2027-01-01 found it was not, said so, went on without the boost and ran into its
# limit. So when adb is not root, link_root switches it (adb root, which restarts the phone's adbd and drops every
# connection to it) and the boost is asked for again; not when quiet, as pull.sh's monitor is while the streams run.
# Where the phone refuses (Developer options, Rooted debugging) it says so, and the transfer goes on without.
# ADB_LOOP_ROOT=0 leaves adb as it is.

link_boost_name=adb_loop_link
link_boost_dir=/data/local/tmp
link_boost_sys=/sys/power

# The phone's side, run as sh -c with: $1 the seconds (0: end it now), $2 the name, $3 the pid file's directory, $4
# /sys/power. One line out: "boost: on SECONDS lock|nolock", "boost: off", "boost: not root" or "boost: no hi-perf
# mode". No single quotes in it: it goes to the phone inside them.
# shellcheck disable=SC2016  # expanded on the phone
link_boost_script='[ "$(id -u)" = 0 ] || { echo "boost: not root"; exit 0; }
f=$3/$2.pid
if [ -s "$f" ]; then p=$(cat "$f"); pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; rm -f "$f"; fi
if [ "$1" = 0 ]; then
  cmd wifi force-hi-perf-mode disabled </dev/null >/dev/null 2>&1
  echo adb_loop_wake > "$4/wake_unlock" 2>/dev/null
  echo "$2" > "$4/wake_unlock" 2>/dev/null
  echo "boost: off"; exit 0
fi
cmd wifi force-hi-perf-mode enabled </dev/null >/dev/null 2>&1 || { echo "boost: no hi-perf mode"; exit 0; }
if echo "$2 $(($1 + 60))000000000" > "$4/wake_lock" 2>/dev/null; then w=lock; else w=nolock; fi
setsid -d sh -c "echo \$\$ > $f; sleep $1; cmd wifi force-hi-perf-mode disabled </dev/null >/dev/null 2>&1; echo $2 > $4/wake_unlock 2>/dev/null; rm -f $f; log -t adb_loop link boost ended after $1 s" </dev/null >/dev/null 2>&1 &
echo $! > "$f"
echo "boost: on $1 $w"'

# A sleeping phone's link can stall for half a minute and more before its first answer (the Moto Z2 in light doze with
# the screen off, 2026-12-19: a plain adb shell echo over 30 s, the next ones under half a second), and the boost's own
# 20 s then ran out before the script reached the phone. So the phone first answers a plain shell, tries of
# link_boost_try s for up to link_boost_wait s while they run into their limit (a shell that fails at once, adb with no
# connection, is not tried again), and only then the boost has its link_boost_limit s. An answer alone does not keep the
# phone awake: on 2026-12-27 its CPU suspended again 0.1 s after one and slept through the boost's whole 20 s. So the
# same shell takes a wake lock of link_boost_hold s, longer than the boost's limit, that the kernel drops by itself
# (without root the write fails, and the shell still answers). Sets link_boost_out to the
# script's line, or "wait: SECONDS" when the phone did not answer, "shell: STATUS" when the plain shell failed, or
# "adb: STATUS LINE" when the boost's call failed (124: over the limit); and link_boost_waited to the seconds before the
# phone answered.
link_boost_try=10
link_boost_wait=60
link_boost_limit=20
link_boost_hold=40
# shellcheck disable=SC2016
link_boost_hello='echo "adb_loop_wake '"$link_boost_hold"'000000000" > /sys/power/wake_lock; true'
link_boost_call() {
  link_boost_t0=$(date +%s)
  while :; do
    timeout "$link_boost_try" adb shell "$link_boost_hello" </dev/null >/dev/null 2>&1
    link_boost_rc=$?
    link_boost_waited=$(($(date +%s) - link_boost_t0))
    [ "$link_boost_rc" -ne 0 ] || break
    [ "$link_boost_rc" -eq 124 ] || { link_boost_out="shell: $link_boost_rc"; return 0; }
    [ "$link_boost_waited" -lt "$link_boost_wait" ] || { link_boost_out="wait: $link_boost_waited"; return 0; }
  done
  link_boost_said=$(timeout "$link_boost_limit" adb shell \
    "sh -c '$link_boost_script' adb_loop_boost $1 $link_boost_name $link_boost_dir $link_boost_sys" \
    </dev/null 2>/dev/null)
  link_boost_rc=$?
  link_boost_said=$(printf '%s\n' "$link_boost_said" | tr -d '\r' | head -n 1)
  case "$link_boost_rc:$link_boost_said" in
    "0:boost: "*) link_boost_out=$link_boost_said ;;
    *) link_boost_out="adb: $link_boost_rc $link_boost_said" ;;
  esac
}

# adb as root on the phone, and the phone back from adbd's restart; 1 when it is not to be had, with link_root_why
link_root() {
  link_root_why=
  [ "${ADB_LOOP_ROOT:-1}" != 0 ] || { link_root_why="ADB_LOOP_ROOT=0"; return 1; }
  link_root_said=$(timeout 30 adb root </dev/null 2>&1 | tr -d '\r' | tail -n 1)
  link_root_i=0
  while [ "$link_root_i" -lt 10 ]; do
    sleep 1
    # phone_wait makes the connection again that adbd's restart dropped (phone.sh, which every caller but a test has)
    if ! command -v phone_wait >/dev/null || phone_wait 1; then
      link_root_id=$(timeout 10 adb shell id -u </dev/null 2>/dev/null | tr -d '\r')
      [ "$link_root_id" != 0 ] || return 0
      # an answer as another user, and no restart under way: refused
      case "$link_root_said" in *restarting*) ;; *) break ;; esac
    fi
    link_root_i=$((link_root_i + 1))
  done
  link_root_why=${link_root_said:-adb root did not answer}
  return 1
}

# Whether a boost is on that this script did not start
link_boost_others() {
  case "${ANDROID_SERIAL:-}" in emulator-*) return 1 ;; esac
  link_boost_on=$(timeout 20 adb shell "p=\$(cat $link_boost_dir/$link_boost_name.pid 2>/dev/null); [ -n \"\$p\" ] && [ -d /proc/\$p ] && echo on" </dev/null 2>/dev/null | tr -d '\r')
  [ "$link_boost_on" = on ]
}

# link_boost SECONDS [quiet]: says what it did, one line, unless quiet; link_boosted is yes when it is on
link_boost() {
  [ "${ADB_LOOP_BOOST:-1}" != 0 ] || return 0
  case "${ANDROID_SERIAL:-}" in emulator-*) return 0 ;; esac
  link_boost_call "$1"
  link_root_why=
  if [ "$link_boost_out" = "boost: not root" ] && [ "${2:-}" != quiet ] && link_root; then
    echo "adb switched to root on the phone"
    link_boost_call "$1"
  fi
  case "$link_boost_out" in "boost: on"*) link_boosted=yes ;; *) link_boosted= ;; esac
  link_boost_late=
  [ "${link_boost_waited:-0}" -lt 5 ] || link_boost_late="; the phone answered after $link_boost_waited s"
  [ "${2:-}" != quiet ] || return 0
  case "$link_boost_out" in
    "boost: on "*" lock") echo "Wi-Fi's power save off on the phone for up to $1 s (link boost$link_boost_late)" ;;
    "boost: on "*) echo "Wi-Fi's power save off on the phone for up to $1 s, without a wake lock: its end may come late" ;;
    "boost: not root") echo "Wi-Fi's power save left as it is: adb is not root on the phone${link_root_why:+ ($link_root_why)}" ;;
    "boost: no hi-perf mode") echo "Wi-Fi's power save left as it is: the phone has no cmd wifi force-hi-perf-mode" ;;
    "wait: "*) echo "Wi-Fi's power save left as it is: the phone did not answer adb for ${link_boost_out#wait: } s" ;;
    "shell: "*) echo "Wi-Fi's power save left as it is: adb's shell to the phone failed" \
                     "(exit ${link_boost_out#shell: })" ;;
    "adb: 124 "*) echo "Wi-Fi's power save left as it is: the phone answered, then the link boost took over" \
                       "$link_boost_limit s" ;;
    "adb: "*) echo "Wi-Fi's power save left as it is: the link boost's adb call failed" \
                   "(exit ${link_boost_out#adb: })" ;;
    *) echo "Wi-Fi's power save left as it is: the phone did not answer the link boost ($link_boost_out)" ;;
  esac
}

# ends a boost this script started, at once
link_unboost() {
  [ "${link_boosted:-}" = yes ] || return 0
  link_boosted=
  link_boost_call 0
  case "$link_boost_out" in
    "boost: off") ;;
    *) echo "the link boost did not answer its end: the phone's timer ends it" ;;
  esac
}
