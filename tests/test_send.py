"""send.sh over a stub adb that runs the phone's commands here, in a directory for /data/local/tmp, and can cut a piece
short, hang in it, go away for some calls, or lose a call's answer."""
import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest

from stub_adb import StubAdb

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
# The calls that send a piece are counted in $STATE/n. $CUT: those (" 2 3 ") get half their bytes and end; $HANG: those
# never end; $DOWN: that many connects after a cut fail. $LOSE: the answer to the first call matching it is lost.
BODY = r"""
[ "$1" = -s ] && shift 2
case "$1" in
  connect)
    down=$(cat "$STATE/down" 2>/dev/null || echo 0)
    if [ "$down" -gt 0 ]; then echo $((down - 1)) > "$STATE/down"; echo "failed to connect"; else echo "connected to $2"; fi
    exit 0 ;;
  shell) shift ;;
  *) exit 0 ;;
esac
[ "$(cat "$STATE/down" 2>/dev/null || echo 0)" -eq 0 ] || exit 1
[ "$*" != true ] || exit 0
printf '%s' "$*" | sed "s#/data/local/tmp#$STATE/tmp#g" > "$STATE/cmd.$$"
case "$*" in
  *"cat > "*)
    n=$(($(cat "$STATE/n" 2>/dev/null || echo 0) + 1)); echo $n > "$STATE/n"
    case " $HANG " in *" $n "*) exec sleep 60 ;; esac
    case " $CUT " in
      *" $n "*) head -c 500 | sh "$STATE/cmd.$$" > /dev/null; echo "${DOWN:-0}" > "$STATE/down"; exit 1 ;;
    esac ;;
esac
if [ -n "$LOSE" ] && [ ! -e "$STATE/lost" ]; then
  case "$*" in *"$LOSE"*) : > "$STATE/lost"; sh "$STATE/cmd.$$" > /dev/null; exit 1 ;; esac
fi
sh "$STATE/cmd.$$"
"""
TOOLS = {"pm": 'echo "$*" >> "$STATE/pm"; cp "$3" "$STATE/installed"; echo "${SAYS:-Success}"; exit ${PM_RC:-0}',
         "setsid": 'shift; "$@" &'}


class Send(unittest.TestCase):
    def setUp(self):
        self.top = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.top)
        self.stub = StubAdb(self.top, BODY)
        for name, text in TOOLS.items():
            path = os.path.join(self.top, name)
            with open(path, "w") as f:
                f.write("#!/bin/sh\n%s\n" % text)
            os.chmod(path, 0o755)
        self.state = os.path.join(self.top, "state")
        self.tmp = os.path.join(self.state, "tmp")
        os.makedirs(self.tmp)
        self.data = os.urandom(4500)   # five pieces of 1000
        self.apk = os.path.join(self.top, "app.apk")
        with open(self.apk, "wb") as f:
            f.write(self.data)

    def run_it(self, code, **env_extra):
        script = ('adb_loop_path=%s\nadb_loop_default=lan:5555\n. "$adb_loop_path/phone.sh"\n. "$adb_loop_path/link.sh"\n'
                  '. "$adb_loop_path/send.sh"\nin_container() { true; }\nsleep() { :; }\nANDROID_SERIAL=lan:5555\n'
                  'export ANDROID_SERIAL\n%s\n' % (ROOT, code))
        env = self.stub.env()
        env.update(STATE=self.state, ADB_LOOP_PIECE="1000", **env_extra)
        return subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, timeout=60,
                              stdin=subprocess.DEVNULL)

    def send(self, **env_extra):
        r = self.run_it('send_file %s app && echo "path $send_path"' % self.apk, **env_extra)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        path = r.stdout.rsplit("path ", 1)[1].strip().replace("/data/local/tmp", self.tmp)
        with open(path, "rb") as f:
            self.assertEqual(hashlib.md5(f.read()).digest(), hashlib.md5(self.data).digest())
        self.assertEqual(os.listdir(self.tmp), [os.path.basename(path)])
        return r

    def pieces_sent(self):
        with open(os.path.join(self.state, "n")) as f:
            return int(f.read())

    def test_whole_in_one_go(self):
        r = self.send()
        self.assertIn("in 5 pieces", r.stdout)
        self.assertEqual(self.pieces_sent(), 5)

    def test_a_cut_piece_alone_is_sent_again(self):
        r = self.send(CUT="3")
        self.assertIn("did not cross: connecting again", r.stderr)
        self.assertEqual(self.pieces_sent(), 6)

    def test_a_piece_that_hangs_is_ended_at_the_stall_limit(self):
        r = self.send(HANG="2", ADB_LOOP_STALL="1")
        self.assertIn("did not cross in 1 s", r.stderr)
        self.assertEqual(self.pieces_sent(), 6)

    def test_a_phone_that_goes_away_is_waited_for(self):
        self.send(CUT="2", DOWN="4")
        self.assertEqual(self.pieces_sent(), 6)

    def test_pieces_that_come_between_failures_keep_it_going(self):
        self.send(CUT="2 4 6 8")
        self.assertEqual(self.pieces_sent(), 9)

    def test_nothing_coming_ends_it_and_the_next_run_goes_on(self):
        r = self.run_it("send_file %s app" % self.apk, CUT="3 4 5")
        self.assertEqual(r.returncode, 1)
        self.assertIn("run again to go on", r.stderr)
        r = self.send()
        self.assertIn("2 of them there already", r.stdout)
        self.assertEqual(self.pieces_sent(), 5 + 3)

    def test_an_answer_lost_costs_no_piece(self):
        r = self.send(LOSE="&& echo came")
        self.assertIn("connecting again", r.stderr)
        self.assertEqual(self.pieces_sent(), 5)

    def test_another_builds_pieces_are_removed(self):
        for name in ("adb_loop.app.0123.1000.p0000", "adb_loop.app.0123.1000.cut.1.2"):
            with open(os.path.join(self.tmp, name), "w") as f:
                f.write("x")
        self.send()

    def test_pieces_that_are_not_the_file_are_sent_again_once(self):
        r = self.run_it("send_file %s app" % self.apk, CUT="2 3 4")
        self.assertEqual(r.returncode, 1)
        name = [n for n in os.listdir(self.tmp) if n.endswith("p0000")][0]
        with open(os.path.join(self.tmp, name), "r+b") as f:
            f.seek(500)
            f.write(b"wrong bytes of the same length")
        r = self.send()
        self.assertIn("sending them again", r.stderr)

    def install(self, **env_extra):
        path = os.path.join(self.tmp, "adb_loop.app.apk")
        shutil.copy(self.apk, path)
        return self.run_it("send_install /data/local/tmp/adb_loop.app.apk", **env_extra)

    def pm_calls(self):
        with open(os.path.join(self.state, "pm")) as f:
            return len(f.read().splitlines())

    def test_the_phone_installs_from_its_own_copy(self):
        r = self.install()
        self.assertEqual((r.returncode, r.stdout), (0, "Success\n"), r.stderr)
        with open(os.path.join(self.state, "installed"), "rb") as f:
            self.assertEqual(f.read(), self.data)
        self.assertEqual(os.listdir(self.tmp), [])

    def test_a_lost_answer_does_not_install_twice(self):
        r = self.install(LOSE="pm install")
        self.assertEqual((r.returncode, r.stdout), (0, "Success\n"), r.stderr)
        self.assertEqual(self.pm_calls(), 1)

    def test_pms_failure_is_its_own(self):
        r = self.install(SAYS="Failure [INSTALL_FAILED_X: why]", PM_RC="1")
        self.assertEqual((r.returncode, r.stdout), (1, "Failure [INSTALL_FAILED_X: why]\n"))


if __name__ == "__main__":
    unittest.main()
