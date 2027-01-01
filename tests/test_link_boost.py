"""link.sh's link boost: the phone's side run here, with stand-ins for the phone's id, cmd, setsid and log and
directories of the test's own for /sys/power and the pid file; the host's side over a stub adb."""
import os
import shutil
import subprocess
import tempfile
import time
import unittest

from stub_adb import StubAdb

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

# The phone's commands: cmd logs its arguments (and fails with $NO_HIPERF), id says $UID_IS, setsid drops toybox's -d.
TOOLS = {
    "id": 'echo "${UID_IS:-0}"',
    "cmd": '[ -z "$NO_HIPERF" ] || exit 255\necho "$*" >> "$PHONE/cmd.log"',
    "setsid": '[ "$1" = -d ] && shift\nexec "$@"',
    "log": 'echo "$*" >> "$PHONE/log.log"',
}


def wait_for(check, seconds=10):
    end = time.time() + seconds
    while time.time() < end:
        if check():
            return True
        time.sleep(0.1)
    return False


class PhoneSide(unittest.TestCase):
    def setUp(self):
        self.top = tempfile.mkdtemp()
        self.addCleanup(self.cleanup)
        self.bin = os.path.join(self.top, "bin")
        self.sys = os.path.join(self.top, "sys")
        self.tmp = os.path.join(self.top, "tmp")
        for d in (self.bin, self.sys, self.tmp):
            os.mkdir(d)
        for name, body in TOOLS.items():
            path = os.path.join(self.bin, name)
            with open(path, "w") as f:
                f.write("#!/bin/sh\n%s\n" % body)
            os.chmod(path, 0o755)

    def cleanup(self):
        self.boost(0)
        shutil.rmtree(self.top)

    def boost(self, seconds, sys=None, **env_extra):
        env = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], PHONE=self.top, **env_extra)
        code = '. "%s/link.sh"\nsh -c "$link_boost_script" adb_loop_boost %s adb_loop_link %s %s' % (
            ROOT, seconds, self.tmp, sys or self.sys)
        return subprocess.run(["sh", "-c", code], env=env, capture_output=True, text=True, timeout=20).stdout

    def read(self, *path):
        p = os.path.join(self.top, *path)
        if not os.path.exists(p):
            return ""
        with open(p) as f:
            return f.read()

    def pid_file(self):
        return os.path.join(self.tmp, "adb_loop_link.pid")

    def test_on_then_off_by_its_timer(self):
        self.assertEqual(self.boost(1), "boost: on 1 lock\n")
        self.assertEqual(self.read("sys", "wake_lock"), "adb_loop_link 61000000000\n")
        self.assertEqual(self.read("cmd.log"), "wifi force-hi-perf-mode enabled\n")
        self.assertTrue(wait_for(lambda: "disabled" in self.read("cmd.log")))
        self.assertTrue(wait_for(lambda: not os.path.exists(self.pid_file())))
        self.assertEqual(self.read("sys", "wake_unlock"), "adb_loop_link\n")
        self.assertTrue(wait_for(lambda: "link boost ended after 1 s" in self.read("log.log")))   # written last

    def test_ended_at_once(self):
        self.boost(60)
        self.assertTrue(wait_for(lambda: os.path.exists(self.pid_file())))
        pid = self.read("tmp", "adb_loop_link.pid").strip()
        self.assertEqual(self.boost(0), "boost: off\n")
        self.assertTrue(wait_for(lambda: not os.path.exists("/proc/" + pid)))
        self.assertFalse(os.path.exists(self.pid_file()))
        self.assertEqual(self.read("cmd.log").splitlines()[-1], "wifi force-hi-perf-mode disabled")
        self.assertEqual(self.read("sys", "wake_unlock"), "adb_loop_link\n")
        self.assertEqual(self.read("log.log"), "")

    def test_its_end_lets_both_wake_locks_go(self):
        # /sys/power/wake_unlock takes one name a write; the file here goes to the script's output instead
        os.symlink("/dev/stdout", os.path.join(self.top, "sys", "wake_unlock"))
        self.assertEqual(self.boost(0), "adb_loop_wake\nadb_loop_link\nboost: off\n")

    def test_called_again_replaces_the_timer(self):
        self.boost(60)
        self.assertTrue(wait_for(lambda: os.path.exists(self.pid_file())))
        first = self.read("tmp", "adb_loop_link.pid").strip()
        self.assertEqual(self.boost(60), "boost: on 60 lock\n")
        self.assertTrue(wait_for(lambda: not os.path.exists("/proc/" + first)))
        self.assertNotEqual(self.read("tmp", "adb_loop_link.pid").strip(), first)
        self.assertNotIn("disabled", self.read("cmd.log"))

    def test_without_a_wake_lock(self):
        self.assertEqual(self.boost(60, sys=os.path.join(self.top, "none")), "boost: on 60 nolock\n")

    def test_not_root(self):
        self.assertEqual(self.boost(60, UID_IS="2000"), "boost: not root\n")
        self.assertEqual(self.read("cmd.log"), "")

    def test_no_hi_perf_mode(self):
        self.assertEqual(self.boost(60, NO_HIPERF="1"), "boost: no hi-perf mode\n")
        self.assertFalse(os.path.exists(self.pid_file()))


class HostSide(unittest.TestCase):
    def run_it(self, code, answer="", serial="lan:5555", body=None, **env_extra):
        top = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, top)
        if body is None:
            body = 'cat > /dev/null 2>&1 </dev/null\nprintf "%%s\\n" %s' % answer if answer else ""
        stub = StubAdb(top, body.replace("$TOP", top))
        self.shells = lambda: [c for c in stub.calls() if c.startswith("shell echo \"adb_loop_wake")]
        env = stub.env()
        env.pop("ADB_LOOP_BOOST", None)
        env["ANDROID_SERIAL"] = serial
        env.update(env_extra)
        r = subprocess.run(["sh", "-c", '. "%s/link.sh"\n%s' % (ROOT, code)], env=env, capture_output=True,
                           text=True, timeout=30)
        # a call's arguments span lines (the script); each call has one line with adb_loop_boost
        return r, [c for c in stub.calls() if "adb_loop_boost" in c]

    def test_on_and_off(self):
        r, calls = self.run_it('link_boost 360; echo "boosted=$link_boosted"; link_unboost; echo "after=$link_boosted"',
                               answer="'boost: on 360 lock'")
        self.assertEqual(r.stdout.splitlines()[:2],
                         ["Wi-Fi's power save off on the phone for up to 360 s (link boost)", "boosted=yes"])
        self.assertIn("after=", r.stdout.splitlines())
        self.assertEqual(len(calls), 2)
        self.assertIn("adb_loop_boost 360 adb_loop_link", calls[0])
        self.assertIn("adb_loop_boost 0 adb_loop_link", calls[1])

    def test_not_root_says_so_and_ends_nothing(self):
        r, calls = self.run_it("sleep() { :; }; link_boost 360; link_unboost",
                               body='case "$1" in root) echo "refused" ;; *) echo "boost: not root" ;; esac')
        self.assertEqual(r.stdout, "Wi-Fi's power save left as it is: adb is not root on the phone (refused)\n")
        self.assertEqual(len(calls), 1)

    def test_quiet_never_switches_adb_to_root(self):
        # pull.sh's monitor: adb root would drop the streams
        r, calls = self.run_it("link_root() { echo switched; }; link_boost 600 quiet", answer="'boost: not root'")
        self.assertEqual((r.stdout, len(calls)), ("", 1))

    def test_quiet(self):
        r, _ = self.run_it("link_boost 600 quiet", answer="'boost: on 600 lock'")
        self.assertEqual(r.stdout, "")

    def test_not_on_the_emulator_or_when_asked_not_to(self):
        for serial, extra in (("emulator-5554", {}), ("lan:5555", {"ADB_LOOP_BOOST": "0"})):
            r, calls = self.run_it("link_boost 360; link_unboost", answer="'boost: on 360 lock'", serial=serial, **extra)
            self.assertEqual((r.stdout, calls), ("", []))

    # a phone whose plain shells hang (killed by the try's limit) for its first SILENT calls, then answer; the boost
    # then says BOOST, or hangs when BOOST is "hang"
    @staticmethod
    def sleeper(silent, boost="printf 'boost: on 360 lock\\n'"):
        if boost == "hang":
            boost = "exec sleep 5"
        return ('if [ "${2#*adb_loop_wake 4}" != "$2" ]; then\n'
                '  n=$(cat "$TOP/n" 2>/dev/null || echo 0); echo $((n + 1)) > "$TOP/n"\n'
                '  [ "$n" -ge %d ] || exec sleep 5\n'
                '  exit 0\n'
                'fi\n%s' % (silent, boost))

    def test_waits_for_a_silent_phone_before_its_limit(self):
        # 2026-12-19: the first shell to the sleeping phone took over 30 s, the boost's 20 s ran out on it
        r, calls = self.run_it("link_boost_try=1; link_boost_wait=30; link_boost 360\n"
                               "echo \"waited=$link_boost_waited\"",
                               body=self.sleeper(5))
        lines = r.stdout.splitlines()
        self.assertRegex(lines[0], r"^Wi-Fi's power save off on the phone for up to 360 s \(link boost; "
                                   r"the phone answered after \d+ s\)$")
        self.assertGreaterEqual(int(lines[1].split("=")[1]), 5)
        self.assertEqual(len(self.shells()), 6)
        self.assertEqual(len(calls), 1)

    def test_a_phone_that_sleeps_again_after_its_answer(self):
        # 2026-12-27: awake 0.1 s for the plain shell, asleep again for the boost's whole 20 s
        r, _ = self.run_it("link_boost_limit=1; link_boost 360",
                           body='case "$2" in *wake_lock*adb_loop_boost*) [ -e "$TOP/held" ] || exec sleep 5\n'
                                '  echo "boost: on 360 lock";;\n'
                                '*"> /sys/power/wake_lock"*) : > "$TOP/held";; esac')
        self.assertIn("power save off on the phone for up to 360 s", r.stdout)

    def test_a_phone_that_does_not_answer_gets_no_boost(self):
        r, calls = self.run_it("link_boost_try=1; link_boost_wait=2; link_boost 360; echo \"boosted=$link_boosted\"",
                               body=self.sleeper(99))
        self.assertRegex(r.stdout, r"^Wi-Fi's power save left as it is: the phone did not answer adb for [23] s\n"
                                   r"boosted=\n$")
        self.assertEqual(calls, [])

    def test_a_shell_that_fails_at_once_is_not_waited_on(self):
        r, calls = self.run_it("link_boost 360", body='[ "${2#*adb_loop_wake 4}" = "$2" ] || exit 1\necho boost: on 360 lock')
        self.assertEqual(r.stdout, "Wi-Fi's power save left as it is: adb's shell to the phone failed (exit 1)\n")
        self.assertEqual((len(self.shells()), calls), (1, []))

    def test_a_boost_over_its_limit_says_so(self):
        r, calls = self.run_it("link_boost_limit=1; link_boost 360", body=self.sleeper(0, "hang"))
        self.assertEqual(r.stdout, "Wi-Fi's power save left as it is: the phone answered, then the link boost took"
                                   " over 1 s\n")
        self.assertEqual(len(calls), 1)

    def test_a_failing_adb_call_says_its_exit(self):
        r, _ = self.run_it("link_boost 360", body=self.sleeper(0, "echo 'error: closed'; exit 1"))
        self.assertEqual(r.stdout, "Wi-Fi's power save left as it is: the link boost's adb call failed"
                                   " (exit 1 error: closed)\n")

    def test_the_link_line_says_boost(self):
        r, _ = self.run_it('link_read "$(printf "screen: mScreenOn=false\\nsuspendopt: null\\nboost: 4168\\n")"\n'
                           'link_summary; link_hints')
        self.assertIn("screen off, power save off (boost)", r.stdout)
        self.assertNotIn("turn the screen on", r.stdout)


if __name__ == "__main__":
    unittest.main()
