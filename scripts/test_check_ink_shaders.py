"""Tests for check_ink_shaders.py: python3 -I scripts/test_check_ink_shaders.py"""
import importlib.util
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("check_ink_shaders", os.path.join(HERE, "check_ink_shaders.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class CheckInkShadersTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = folder.name
        for name in check.FILES:
            self.write(name, b"as built: " + name.encode())
        self.assertEqual(check.main(["--record"], self.root), 0)

    def write(self, name, data):
        path = os.path.join(self.root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as file:
            file.write(data)

    def test_files_as_recorded_pass(self):
        self.assertEqual(check.changed(self.root), [])
        self.assertEqual(check.main([], self.root), 0)

    def test_any_changed_file_fails(self):
        for name in check.FILES:
            with self.subTest(name):
                self.write(name, b"changed")
                self.assertEqual(check.changed(self.root), [name])
                self.assertEqual(check.main([], self.root), 1)
                self.write(name, b"as built: " + name.encode())


if __name__ == "__main__":
    unittest.main()
