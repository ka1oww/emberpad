"""Tests for build-commit.sh: python3 -I scripts/test_build_commit.py"""
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "build-commit.sh")


class BuildCommitTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = os.path.join(folder.name, "repo")
        self.copy_script(self.repo)
        self.git("init", "-q")
        self.write("App.swift", "one")
        self.git("add", ".")
        self.git("commit", "-q", "-m", "first")
        self.head = self.git("rev-parse", "HEAD")

    def copy_script(self, root):
        os.makedirs(os.path.join(root, "scripts"))
        shutil.copy(SCRIPT, os.path.join(root, "scripts"))

    def write(self, name, text):
        with open(os.path.join(self.repo, name), "w") as file:
            file.write(text)

    def git(self, *arguments):
        command = ["git", "-C", self.repo, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                   "-c", "commit.gpgsign=false", *arguments]
        return subprocess.run(command, check=True, capture_output=True, text=True).stdout.strip()

    def printed(self, root, **environment):
        run = subprocess.run([os.path.join(root, "scripts", "build-commit.sh")], check=True, capture_output=True,
                             text=True, cwd="/", env={**os.environ, **environment})
        return run.stdout.strip()

    def test_a_clean_checkout_prints_its_commit(self):
        self.assertEqual(self.printed(self.repo), self.head)

    def test_an_edited_file_is_marked(self):
        self.write("App.swift", "two")
        self.assertEqual(self.printed(self.repo), self.head + "-dirty")

    def test_a_new_file_is_marked(self):
        self.git("config", "status.showUntrackedFiles", "no")
        self.write("New.swift", "new")
        self.assertEqual(self.printed(self.repo), self.head + "-dirty")

    def test_a_copy_inside_another_repository_prints_nothing(self):
        copy = os.path.join(self.repo, "data", "export")
        self.copy_script(copy)
        self.assertEqual(self.printed(copy), "")
        self.assertEqual(self.printed(copy, GIT_DIR=os.path.join(self.repo, ".git")), "")

    def test_a_copy_outside_any_repository_prints_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            self.copy_script(os.path.join(folder, "export"))
            self.assertEqual(self.printed(os.path.join(folder, "export")), "")


if __name__ == "__main__":
    unittest.main()
