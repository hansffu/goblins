"""BoxLite's runner and the default image: a box boots offline, and an image that breaks the contract is refused.

Run on a host with /dev/kvm and user namespaces, which BoxLite's jail needs.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from build_support import cache_directory, fixture_path
from support import FLAKE

# Runs a command as the same user with no network, not even loopback, so the
# image cannot come from a registry.
OFFLINE = [sys.executable, "-c", """
import os, sys
uid, gid = os.getuid(), os.getgid()
os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
for name, text in ("setgroups", "deny"), ("uid_map", f"{uid} {uid} 1"), ("gid_map", f"{gid} {gid} 1"):
    with open(f"/proc/self/{name}", "w") as file:
        file.write(text)
os.execvp(sys.argv[1], sys.argv[1:])
"""]


def check(name):
    return fixture_path(f"{FLAKE}#checks.x86_64-linux.{name}")


class BoxImageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not os.access("/dev/kvm", os.R_OK | os.W_OK):
            raise unittest.SkipTest("needs access to /dev/kvm")
        if subprocess.run([*OFFLINE, "true"], capture_output=True).returncode:
            raise unittest.SkipTest("needs user namespaces")

    def run_box(self, image, *command):
        cache_directory().mkdir(parents=True, exist_ok=True)
        # BoxLite's home must be on a disk, and /tmp may be a tmpfs.
        home = Path(tempfile.mkdtemp(prefix="box-", dir=cache_directory()))
        try:
            return subprocess.run([*OFFLINE, check("vm-runner") / "bin/goblins-vm-runner", image, home, *command],
                                  capture_output=True, text=True, timeout=120)
        finally:
            # BoxLite leaves the unpacked image, with the store's read-only folders.
            subprocess.run(["chmod", "-R", "u+w", home], check=True)
            shutil.rmtree(home)

    def test_the_default_image_boots_offline_with_an_intact_store(self):
        result = self.run_box(check("box-image"), "/bin/sh", "-c",
                              "nix-store --verify --check-contents && id -u && exit 7")
        self.assertEqual((result.returncode, result.stdout), (7, "0\n"), result.stderr)

    def test_an_image_that_breaks_the_contract_is_refused_with_every_reason(self):
        result = self.run_box(check("broken-box-image"), "/bin/sh", "-c", "echo ran")
        self.assertEqual((result.returncode, result.stdout), (1, ""), result.stderr)
        for reason in ("/bin/mount is missing", "/etc/passwd must be a regular file",
                       "/nix/store/00000000000000000000000000000000-unregistered is not registered"):
            self.assertIn("image contract: " + reason, result.stderr)

    def test_a_directory_that_is_not_an_oci_layout_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            result = self.run_box(folder, "true")
        self.assertEqual(result.returncode, 1)
        self.assertIn("It must be an OCI layout directory with one image for linux/amd64", result.stderr)
