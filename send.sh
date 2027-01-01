# shellcheck shell=sh
# shellcheck disable=SC2154  # phone_stall, phone_wait_tries: phone.sh
# send.sh: a file sent to the phone over a link that stalls and drops, and an APK installed from it there. Sourced by
# install.sh, after phone.sh and link.sh.
#
# adb install sends the APK itself, in one call that cannot resume: on a sleeping phone's Wi-Fi it ran into its limit of
# 300 s, and the next try began at nothing (sign_reader, 2027-01-01). So, as a pull does, a send goes on from what the
# phone has, through as many calls as the link needs:
#
#   send_file FILE NAME   FILE through gzip (a debug APK of 19.7 MB is 7.8 MB so) in pieces of ADB_LOOP_PIECE bytes (1 MiB),
#                         each in a call of its own that ends after phone_stall seconds. A piece has its name on the
#                         phone only once it is whole there, so what a cut call left never counts, and bytes of it that
#                         come late go nowhere. After a call that failed the phone is waited for (phone_wait, which
#                         drops a dead connection and makes a new one) and asked which pieces it has. send_attempts
#                         calls in a row that bring nothing end it, exit 1; the next run goes on, since the pieces are
#                         named by what they are parts of. Then the phone puts them together, and the file's md5 there
#                         must be the one here. Sets send_path to it.
#   send_install PATH     pm install over that file, in a session of its own on the phone, its answer in a file there: a
#                         link that drops meanwhile does not end it. Prints what pm said; its status, 124 when no answer
#                         came in send_install_limit seconds. Removes the file.
#
# The files are in /data/local/tmp, adb_loop.NAME.*; those of another build of the same NAME are removed first.

send_piece=${ADB_LOOP_PIECE:-1048576}
send_dir=/data/local/tmp
send_attempts=3
send_install_limit=240

# One call to the phone, its answer without carriage returns; whether it came whole is for the caller to see in it, by a
# last line of its own ("end").
send_ask() { timeout "$1" adb shell "$2" </dev/null 2>/dev/null | tr -d '\r'; }

send_file() {
  send_tmp=$(mktemp -d) || return 1
  send_file_from "$1" "$2"
  send_rc=$?
  rm -rf "$send_tmp"
  return "$send_rc"
}

send_file_from() {
  s_t0=$(date +%s); s_boost_t=$s_t0
  s_md5=$(md5sum < "$1") || return 1
  s_md5=${s_md5%% *}
  gzip -1nc "$1" > "$send_tmp/gz" || return 1
  s_sum=$(md5sum < "$send_tmp/gz")
  split -b "$send_piece" -a 4 -d "$send_tmp/gz" "$send_tmp/p" || return 1
  s_all=$(find "$send_tmp" -name 'p[0-9]*' | wc -l)
  s_name=adb_loop.$2.${s_sum%% *}.$send_piece
  # shellcheck disable=SC2034  # read by the caller
  send_path=$send_dir/$s_name.apk
  s_said=; s_stuck=0; s_had=-1; s_again=
  while :; do
    # the pieces there, by name and size; another build's, and what a cut call left, removed
    s_there=$(send_ask 30 "cd $send_dir && for f in adb_loop.$2.*; do case \$f in $s_name.p*) stat -c '%n %s' \$f;; *) rm -f \$f;; esac; done; echo end")
    case "$s_there" in
      *end) ;;
      *) send_wait "the phone did not say what it has" || return 1; continue ;;
    esac
    s_n=0
    rm -f "$send_tmp"/there.*
    for s_f in "$send_tmp"/p[0-9]*; do
      if printf '%s\n' "$s_there" | grep -qxF "$s_name.${s_f##*/} $(stat -c %s "$s_f")"; then
        s_n=$((s_n + 1)); : > "$send_tmp/there.${s_f##*/}"
      fi
    done
    if [ -z "$s_said" ]; then
      s_said="sending $(($(stat -c %s "$send_tmp/gz") / 1000)) kB ($(($(stat -c %s "$1") / 1000)) kB unpacked) in $s_all pieces"
      [ "$s_n" -eq 0 ] || s_said="$s_said, $s_n of them there already"
      echo "$s_said"
    fi
    [ "$s_n" -le "$s_had" ] || { s_had=$s_n; s_stuck=0; }
    if [ "$s_n" -lt "$s_all" ]; then
      send_pieces && continue
      send_wait "$s_why" || return 1
      continue
    fi
    s_got=$(send_ask 120 "cd $send_dir && cat $s_name.p* | gzip -dc > $s_name.apk; chmod 644 $s_name.apk; md5sum < $s_name.apk && echo end")
    case "$s_got" in
      "$s_md5 "*end) break ;;
      *end)
        # whole by their sizes and not the file: once more from nothing
        [ -z "$s_again" ] || { echo "the pieces do not make the file on the phone" >&2; return 1; }
        echo "the pieces do not make the file on the phone: sending them again" >&2
        s_again=yes; s_had=-1
        send_ask 30 "rm -f $send_dir/$s_name.*" >/dev/null ;;
      *) send_wait "the phone did not put the pieces together" || return 1 ;;
    esac
  done
  send_ask 30 "rm -f $send_dir/$s_name.p*" >/dev/null
  echo "sent in $(($(date +%s) - s_t0)) s"
}

# The pieces not there yet, in order; stops at the first that does not cross, with s_why
send_pieces() {
  for s_f in "$send_tmp"/p[0-9]*; do
    [ ! -e "$send_tmp/there.${s_f##*/}" ] || continue
    if [ "${link_boosted:-}" = yes ] && [ $(($(date +%s) - s_boost_t)) -ge 300 ]; then
      link_boost 600 quiet; s_boost_t=$(date +%s)
    fi
    # not .p*: a part does not count as a piece
    s_part=$s_name.cut.$$.$(date +%s%N)
    s_size=$(stat -c %s "$s_f")
    s_out=$(timeout "$phone_stall" adb shell "cd $send_dir && cat > $s_part && [ \$(stat -c %s $s_part) -eq $s_size ] && mv $s_part $s_name.${s_f##*/} && echo came" < "$s_f" 2>/dev/null)
    s_rc=$?
    case "$s_out" in
      came*) s_stuck=0; s_had=$((s_had + 1)) ;;
      *)
        s_why="piece ${s_f##*/p} (of $s_all, from 0000) did not cross"
        [ "$s_rc" -ne 124 ] || s_why="$s_why in $phone_stall s"
        return 1 ;;
    esac
  done
}

# After a call that failed for the reason $1: the phone back, or exit 1
send_wait() {
  s_stuck=$((s_stuck + 1))
  if [ "$s_stuck" -ge "$send_attempts" ]; then
    echo "$1, and nothing came in $s_stuck tries: run again to go on (the pieces there are kept)" >&2
    return 1
  fi
  echo "$1: connecting again" >&2
  phone_wait "$phone_wait_tries" && return 0
  echo "the phone went away: run again to go on (the pieces there are kept)" >&2
  return 1
}

send_install() {
  s_run=$send_dir/adb_loop.install.$$.$(date +%s)
  s_end=$(($(date +%s) + send_install_limit))
  # one question, asked until it is answered: it starts the install when nothing has, so that a call whose answer was
  # lost is asked again without a second install
  s_ask="if [ -f $s_run.out ]; then cat $s_run.out; echo end; elif [ ! -f $s_run.said ]; then : > $s_run.said; setsid -d sh -c 'pm install -r $1 </dev/null > $s_run.said 2>&1; echo \"status \$?\" >> $s_run.said; mv $s_run.said $s_run.out' </dev/null >/dev/null 2>&1; fi"
  while :; do
    s_got=$(send_ask 20 "$s_ask")
    case "$s_got" in *end) break ;; esac
    if [ "$(date +%s)" -ge "$s_end" ]; then
      echo "the phone did not say how the install went in $send_install_limit s" >&2
      return 124
    fi
    phone_wait 1 || true
    sleep 1
  done
  send_ask 20 "rm -f $1 $s_run.out" >/dev/null
  printf '%s\n' "$s_got" | grep -v -e '^end$' -e '^status '
  s_rc=$(printf '%s\n' "$s_got" | sed -n 's/^status //p')
  return "${s_rc:-1}"
}
