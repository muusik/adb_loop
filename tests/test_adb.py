"""adb.sh's phone_adb over a stub adb: the command's own output, input and status, the boost around it, what it refuses;
and link.sh's switch to root, on a phone whose adb is the shell user's until adb root."""
import os
import shutil
import subprocess
import tempfile
import unittest

from stub_adb import StubAdb

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
# $STATE/root: adb is root. $REFUSES: adb root is refused. $OTHERS: another script's boost is on. adb root drops the
# connection: the next shell fails until a connect.
BODY = r"""
[ "$1" = -s ] && shift 2
case "$1" in
  connect) rm -f "$STATE/gone"; echo "connected to $2"; exit 0 ;;
  root)
    [ -z "$REFUSES" ] || { echo "ADB Root access is disabled by system setting - enable in Settings"; exit 1; }
    : > "$STATE/root"; : > "$STATE/gone"; echo "restarting adbd as root"; exit 0 ;;
esac
[ ! -e "$STATE/gone" ] || exit 1
[ "$1" = shell ] && case "$2" in
  true|*wake_lock*true) exit 0 ;;
  id) [ -e "$STATE/root" ] && echo 0 || echo 2000; exit 0 ;;
  *adb_loop_boost*)
    [ -e "$STATE/root" ] || { echo "boost: not root"; exit 0; }
    case "$2" in *"adb_loop_boost 0 "*) echo "boost: off" ;; *) echo "boost: on 120 lock" ;; esac; exit 0 ;;
  *adb_loop_link.pid*) [ -z "$OTHERS" ] || echo on; exit 0 ;;
  slow) exec sleep 30 ;;
  count) wc -c; exit 0 ;;
  *) echo "phone says $2"; exit 7 ;;
esac
"""


class Adb(unittest.TestCase):
    def setUp(self):
        self.top = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.top)
        self.stub = StubAdb(self.top, BODY)

    def run_it(self, args, stdin="", **env_extra):
        code = ('adb_loop_path=%s\nadb_loop_default=lan:5555\n. "$adb_loop_path/adb.sh"\nin_container() { true; }\n'
                'sleep() { :; }\nphone_adb %s\n' % (ROOT, args))
        env = self.stub.env()
        env.pop("ANDROID_SERIAL", None)
        env.update(STATE=self.top, **env_extra)
        return subprocess.run(["sh", "-c", code, "loop/adb.sh"], env=env, capture_output=True, text=True, timeout=60,
                              input=stdin)

    def boosts(self):
        return [c for c in self.stub.calls() if "adb_loop_boost" in c]

    def test_the_output_is_the_phones_and_the_status_the_commands(self):
        r = self.run_it("shell hello")
        self.assertEqual((r.returncode, r.stdout), (7, "phone says hello\n"), r.stderr)
        self.assertIn("adb switched to root on the phone", r.stderr)
        self.assertIn("power save off", r.stderr)

    def test_its_input_is_the_commands(self):
        r = self.run_it("shell count", stdin="twelve bytes")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "12"), r.stderr)

    def test_the_boost_ends_with_the_command(self):
        open(os.path.join(self.top, "root"), "w").close()
        self.run_it("shell hello")
        self.assertEqual(len(self.boosts()), 2)
        self.assertIn("adb_loop_boost 0 ", self.boosts()[-1])
        self.assertNotIn("root", self.stub.calls())

    def test_another_scripts_boost_is_left_alone(self):
        r = self.run_it("shell hello", OTHERS="1")
        self.assertEqual(r.returncode, 7)
        self.assertEqual(self.boosts(), [])

    def test_a_phone_that_refuses_root_is_said_and_the_command_runs(self):
        r = self.run_it("shell hello", REFUSES="1")
        self.assertEqual((r.returncode, r.stdout), (7, "phone says hello\n"))
        self.assertIn("disabled by system setting", r.stderr)

    def test_root_left_alone_when_asked(self):
        r = self.run_it("shell hello", ADB_LOOP_ROOT="0")
        self.assertEqual(r.returncode, 7)
        self.assertNotIn("root", self.stub.calls())

    def test_a_command_over_the_limit_is_ended_and_said(self):
        r = self.run_it("shell slow", ADB_LOOP_LIMIT="1")
        self.assertEqual(r.returncode, 124)
        self.assertIn("ended after 1 s", r.stderr)

    def test_installs_uninstalls_and_serials_are_refused(self):
        for args in ("install x.apk", "install-multiple x.apk", "uninstall com.example", "-s lan:5555 shell x", ""):
            r = self.run_it(args)
            self.assertEqual(r.returncode, 2, args)
            self.assertEqual(self.stub.calls(), [], args)


if __name__ == "__main__":
    unittest.main()
