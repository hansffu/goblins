"""Exercise test-step selection against actual Git hunks in private repositories."""
from pathlib import Path
import subprocess
import tempfile
import unittest

from step_selection import changed_tests


PATH = "tests/test_sample.py"
SOURCE = """import unittest

class Fixture(unittest.TestCase):
    def setUp(self):
        self.value = 1

    def test_inherited(self):
        self.assertNotEqual(self.value, 0)

class Sample(Fixture):
    def test_first(self):
        def nested():
            return 1
        self.assertEqual(nested(), self.value)

    @unittest.skipIf(False, "reason")
    def test_second(self):
        self.assertTrue(self.value)

    def test_third(self):
        self.assertIsNotNone(self.value)
        self.assertGreater(self.value, 0)

    def test_unchanged(self):
        self.assertIsInstance(self.value, int)
"""


class StepSelectionTests(unittest.TestCase):
    def git(self, *args):
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
                        "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
                       cwd=self.root, check=True, capture_output=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="goblins-step-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.file = self.root / PATH
        self.file.parent.mkdir()
        self.file.write_text(SOURCE)
        self.git("init", "-b", "main")
        self.git("add", PATH)
        self.git("commit", "-m", "base")

    def test_branch_staged_and_unstaged_edits_use_the_merge_base(self):
        # A shared change on main alone must not widen the selection.
        self.file.write_text(SOURCE.replace("self.value = 1", "self.value = 2"))
        self.git("commit", "-am", "main moved")
        self.git("checkout", "-b", "topic", "HEAD^")
        branch = SOURCE.replace("return 1", "return self.value")
        self.file.write_text(branch)
        self.git("commit", "-am", "nested function")
        staged = branch.replace('"reason"', '"another reason"')
        self.file.write_text(staged)
        self.git("add", PATH)
        # Removing the last assertion leaves no new lines in this method.
        self.file.write_text(staged.replace("        self.assertGreater(self.value, 0)\n", ""))
        self.assertEqual(changed_tests("main", [PATH], self.root), {PATH: [
            "test_sample.Sample.test_first", "test_sample.Sample.test_second", "test_sample.Sample.test_third"]})

    def test_shared_or_ambiguous_edits_select_the_module(self):
        for change in (
            SOURCE.replace("import unittest", "import unittest, os"),
            SOURCE.replace("self.value = 1", "self.value = 2").replace("return 1", "return 2"),
            SOURCE.replace("assertNotEqual", "assertGreater"),
            SOURCE.replace("class Sample", "class Renamed"),
            SOURCE.replace("test_first", "test_renamed"),
            SOURCE[:SOURCE.index("    def test_unchanged")],
            SOURCE.replace("test_first", "test_second"),
            SOURCE.replace("return 1", "return ("),
        ):
            with self.subTest(change=change):
                self.file.write_text(change)
                self.assertEqual(changed_tests("HEAD", [PATH], self.root), {PATH: ["test_sample"]})

    def test_new_modules_run_in_full_alongside_a_new_method_in_an_existing_module(self):
        added, untracked = "tests/test_added.py", "tests/test_untracked.py"
        for path in (added, untracked):
            (self.root / path).write_text(SOURCE)
        self.git("add", added)
        self.file.write_text(SOURCE + "\n    def test_new(self):\n        self.assertEqual(self.value, 1)\n")
        self.assertEqual(changed_tests("HEAD", [PATH, added, untracked], self.root), {
            PATH: ["test_sample.Sample.test_new"], added: ["test_added"], untracked: ["test_untracked"]})
