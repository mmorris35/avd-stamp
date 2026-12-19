#!/usr/bin/env python3
"""Twins for ci/repo_gate.py: each refusal fires on its case and stays quiet on its near miss."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import repo_gate as g  # noqa: E402

P = "AC" + ".L2-3." + "1.1"  # built so this file carries no literal identifier


class Twins(unittest.TestCase):
    def test_state_and_plan_files_are_refused(self):
        for path in ("terraform.tfstate", "env/x.tfstate.backup", "plan.tfplan", "crash.log"):
            self.assertTrue(g.file_hits(path), path)

    def test_ordinary_files_pass(self):
        for path in ("main.tf", "README.md", "docs/state.md"):
            self.assertEqual(g.file_hits(path), [], path)

    def test_tfvars_refused_except_the_example(self):
        self.assertTrue(g.file_hits("mine.tfvars.json"))
        self.assertTrue(g.file_hits("prod.tfvars"))
        self.assertEqual(g.file_hits("example.tfvars.json"), [])

    def test_practice_identifier_refused(self):
        self.assertTrue(g.text_hits("x", "maps to " + P))
        self.assertTrue(g.text_hits("x", "see control 3.5" + ".3"))

    def test_versions_and_prose_pass(self):
        self.assertEqual(g.text_hits("x", "azurerm 5.16.0 and Windows 11 24H2; CMMC Level 2 practices"), [])


if __name__ == "__main__":
    unittest.main()
