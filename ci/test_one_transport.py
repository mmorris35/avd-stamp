#!/usr/bin/env python3
"""Twins for ci/one_transport.py: the tree is clean (count 0), and a CLI REST call put back in lib/ fails by name."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import one_transport as g  # noqa: E402

VERB = "az " + "rest"  # built so this file names the pattern without carrying it


class Twins(unittest.TestCase):
    def test_pattern_hits_are_named(self):
        self.assertEqual(g.text_hits("lib/x.ps1", "& " + VERB + " --method get --url $u"), ["lib/x.ps1:1: " + VERB])
        self.assertEqual(g.text_hits("ops/y.ps1", "@('rest', '--method', $m)"), ["ops/y.ps1:1: az argument list 'rest', '--method'"])
        self.assertEqual(g.text_hits("README.md", "every call is one `" + VERB + "` process"), ["README.md:1: " + VERB])

    def test_prose_without_the_verb_passes(self):
        self.assertEqual(g.text_hits("lib/x.ps1", "Send-LiveRequest; az account show; the rest of the list; REST transport"), [])
        self.assertEqual(g.text_hits("lib/x.ps1", "az account get-access-token --resource-type arm"), [])

    def test_scope_is_tracked_files_outside_tests_and_the_allow_list(self):
        self.assertTrue(g.in_scope("lib/identity/BootstrapClient.ps1"))
        self.assertTrue(g.in_scope("ops/fleet-identity/README.md"))
        self.assertTrue(g.in_scope("data/bootstrap-client.json"))
        self.assertFalse(g.in_scope("tests/pester/BootstrapClient.Tests.ps1"))
        self.assertFalse(g.in_scope("ci/one_transport.py"))
        for path in g.ALLOW:
            self.assertFalse(g.in_scope(path))
            self.assertTrue(g.ALLOW[path])

    def test_tree_is_clean_with_count_zero(self):
        files = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()
        self.assertTrue(files)
        old = os.getcwd()
        os.chdir(ROOT)
        try:
            hits = g.tree_hits(files)
        finally:
            os.chdir(old)
        self.assertEqual(hits, [])
        self.assertEqual(len(hits), 0)

    def test_twin_a_cli_rest_call_put_back_in_lib_fails_the_tree_check_by_name(self):
        # A real tree: a temporary git repository holding the check and one lib/ file with the verb put back.
        tmp = tempfile.mkdtemp(prefix="one-transport-twin-")
        try:
            os.makedirs(os.path.join(tmp, "ci"))
            os.makedirs(os.path.join(tmp, "lib", "identity"))
            shutil.copy(os.path.join(HERE, "one_transport.py"), os.path.join(tmp, "ci", "one_transport.py"))
            with open(os.path.join(tmp, "lib", "identity", "Back.ps1"), "w", encoding="utf-8") as f:
                f.write("$r = & " + VERB + " --method get --url $Url --output json\n")
            with open(os.path.join(tmp, "lib", "Fine.ps1"), "w", encoding="utf-8") as f:
                f.write("Send-LiveRequest -Client $c -Request $r\n")
            env = dict(os.environ, GIT_AUTHOR_NAME="twin", GIT_AUTHOR_EMAIL="twin@example.invalid",
                       GIT_COMMITTER_NAME="twin", GIT_COMMITTER_EMAIL="twin@example.invalid")
            for cmd in (["git", "init", "-q"], ["git", "add", "-A"], ["git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "twin"]):
                subprocess.run(cmd, cwd=tmp, check=True, env=env, capture_output=True)
            r = subprocess.run([sys.executable, "ci/one_transport.py", "--tree"], cwd=tmp, capture_output=True, text=True)
            self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
            self.assertIn("REFUSED lib/identity/Back.ps1:1: " + VERB, r.stdout)
            self.assertNotIn("Fine.ps1", r.stdout)
            self.assertIn("RESULT: FAIL (1 hit(s)", r.stdout)
            # The same tree with the file removed passes with count 0.
            os.remove(os.path.join(tmp, "lib", "identity", "Back.ps1"))
            subprocess.run(["git", "add", "-A"], cwd=tmp, check=True, env=env, capture_output=True)
            subprocess.run(["git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "clean"], cwd=tmp, check=True, env=env, capture_output=True)
            r2 = subprocess.run([sys.executable, "ci/one_transport.py", "--tree"], cwd=tmp, capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("RESULT: PASS (0 hit(s)", r2.stdout)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
