from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import build


class RetentionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        change = patch.multiple(build, ROOT=self.root, BUILD=self.root / ".build")
        change.start()
        self.addCleanup(change.stop)
        self.folder = build.BUILD / "LastSuccess/mac"

    def publish(self, value):
        build.run("mac", lambda stage, fd: (stage / "value").write_text(value))

    def test_failure_replacement_and_ownership(self):
        self.publish("one")
        latest = self.folder / "latest"
        old = latest.resolve()
        other = self.folder / "run-12345678"
        other.mkdir()
        (self.folder / "run-87654321").symlink_to(other)
        partial = self.folder / "run-abcdefgh"
        partial.mkdir()
        (partial / ".managed").touch()
        with self.assertRaises(RuntimeError):
            build.run("mac", lambda stage, fd: self.fail_build(stage))
        self.assertEqual(latest.resolve(), old)
        self.assertEqual((latest / "value").read_text(), "one")
        self.assertFalse(partial.exists())
        self.publish("two")
        self.assertFalse(old.exists())
        self.assertTrue(other.exists())
        self.assertEqual((latest / "value").read_text(), "two")
        self.assertEqual(len(list(self.folder.glob("run-*/.managed"))), 1)

    @staticmethod
    def fail_build(stage):
        (stage / "value").write_text("incomplete")
        raise RuntimeError("failed")

    def test_platforms_and_verification(self):
        commands = []

        def execute(command, **kwargs):
            commands.append(command)
            if command[0] == "cp":
                exe = command[-1] / "Contents/MacOS/Synomancer"
                exe.parent.mkdir(parents=True)
                exe.touch(mode=0o755)

        with patch.object(subprocess, "run", side_effect=execute):
            build.run("mac", lambda stage, fd: build.release("mac", False, True, stage, fd))
            with self.assertRaises(RuntimeError):
                build.run("ipad", lambda stage, fd: build.release("ipad", True, True, stage, fd))
        self.assertIn(build.BUILD / "DerivedData", commands[0])
        self.assertIn(build.BUILD / "DerivedData/iPad", commands[3])
        self.assertEqual(commands[2][0], "codesign")
        self.assertTrue((self.folder / "latest").is_dir())
        self.assertFalse((self.folder.parent / "ipad/latest").exists())

    def test_signed_ipad_reuses_cache_and_replaces_only_its_result(self):
        self.publish("mac")
        folder = self.folder.parent / "ipad"
        derived = build.BUILD / "DerivedData/iPad"
        product = derived / "Build/Products/Release-iphoneos/Synomancer.app"
        builds = []

        def execute(command, **kwargs):
            if command[0] == "xcodebuild":
                self.assertIn("Synomancer-iPad-Release", command)
                self.assertEqual(command[command.index("-derivedDataPath") + 1], derived)
                self.assertIn(build.BUILD / "SourcePackages/iPad", command)
                self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)
                derived.mkdir(parents=True, exist_ok=True)
                builds.append(derived.stat().st_ino)
            elif command[0] == "cp":
                self.assertEqual(command[-2], product)
                app = command[-1]
                app.mkdir()
                (app / "Synomancer").touch(mode=0o755)
            else:
                self.assertEqual(command[0], "codesign")
                self.assertTrue((command[-1] / "Synomancer").is_file())

        with patch.object(subprocess, "run", side_effect=execute):
            for _ in range(2):
                build.run("ipad", lambda stage, fd: build.release("ipad", False, True, stage, fd))
        self.assertEqual(len(builds), 2)
        self.assertEqual(builds[0], builds[1])
        self.assertEqual(len(list(folder.glob("run-*"))), 1)
        self.assertTrue((folder / "latest/Synomancer.app/Synomancer").is_file())
        self.assertEqual((self.folder / "latest/value").read_text(), "mac")

    def test_signature_failure_keeps_previous_release(self):
        self.publish("signed")
        latest = self.folder / "latest"

        def execute(command, **kwargs):
            if command[0] == "cp":
                exe = command[-1] / "Contents/MacOS/Synomancer"
                exe.parent.mkdir(parents=True)
                exe.touch(mode=0o755)
            if command[0] == "codesign":
                raise subprocess.CalledProcessError(1, command)

        with patch.object(subprocess, "run", side_effect=execute):
            with self.assertRaises(subprocess.CalledProcessError):
                build.run("mac", lambda stage, fd: build.release("mac", False, True, stage, fd))
        self.assertEqual((latest / "value").read_text(), "signed")
        self.assertEqual(len(list(self.folder.glob("run-*"))), 1)

    def test_parallel_runs(self):
        script = self.root / "Tools/FixedPageQA/mouse.sh"
        script.parent.mkdir(parents=True)
        script.write_text('set -e\nmkdir busy\ntrap "rmdir busy" EXIT\nsleep .25\necho "$1" > "$SYNOMANCER_QA_DIR/result"\n')
        driver = self.root / "Scripts/build.py"
        driver.parent.mkdir()
        driver.write_bytes(Path(build.__file__).read_bytes())
        procs = [subprocess.Popen([sys.executable, driver, "mouse", str(i)]) for i in range(2)]
        self.assertEqual([proc.wait(timeout=10) for proc in procs], [0, 0])
        folder = self.folder.parent / "mouse"
        self.assertEqual(len(list(folder.glob("run-*"))), 1)
        self.assertIn((folder / "latest/result").read_text().strip(), ["0", "1"])


if __name__ == "__main__":
    unittest.main()
