# shellcheck shell=sh
# adb.sh: one adb command to the phone, with what the other scripts do around theirs. Sourced by a project's loop/adb.sh,
# which takes adb's own arguments (shell, pull, push, logcat, exec-out, ...) and calls phone_adb with them:
#
#   - the phone found at whichever address answers, a dead connection dropped and made again (phone.sh);
#   - Wi-Fi's power save off while the command runs, and the phone kept awake (link.sh's link_boost), as root, which adb
#     is switched to when it is not. A boost that another script has on is left to it;
#   - a limit of ADB_LOOP_LIMIT seconds (120; 0 for none), and a line when the command ran into it.
#
# The command's output is the phone's alone: what this says goes to the error output. It returns the command's status.
# An install goes through the project's loop/install.sh, which checks what it puts over what: one here is refused, exit 2.
# So is an uninstall, which deletes the app's data. The app's files come through its loop/pull.sh, which resumes.

# shellcheck disable=SC1091,SC2154  # set by loop/project.sh
. "$adb_loop_path/phone.sh"
. "$adb_loop_path/link.sh"

phone_adb() {
  case "${1:-}" in
    "") echo "usage: $0 shell|logcat|pull|push|exec-out ... (adb's arguments, without -s)" >&2; return 2 ;;
    -*) echo "$0 finds the phone itself: adb's command without $1" >&2; return 2 ;;
    install*) echo "$0: an install goes through loop/install.sh" >&2; return 2 ;;
    uninstall) echo "$0: an uninstall deletes the app's data: not through here" >&2; return 2 ;;
  esac
  phone_reach 3
  a_limit=${ADB_LOOP_LIMIT:-120}
  a_for=$a_limit
  [ "$a_for" -gt 0 ] || a_for=3600
  # its standard input is the command's
  link_boost_others || link_boost "$a_for" </dev/null >&2
  timeout "$a_limit" adb "$@"
  a_rc=$?
  [ "$a_rc" -ne 124 ] || echo "$0: ended after $a_limit s (ADB_LOOP_LIMIT)" >&2
  link_unboost </dev/null >&2
  return "$a_rc"
}
