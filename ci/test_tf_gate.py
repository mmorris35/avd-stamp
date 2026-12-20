#!/usr/bin/env python3
"""Twins for ci/tf_gate.py: each refusal fires on its case and stays quiet on its near miss."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import tf_gate as g  # noqa: E402

GOOD = '''
variable "oidc_request_token" {
  description = "per-run token"
  type        = string
  ephemeral   = true
  sensitive   = true
}
'''

NO_EPHEMERAL = '''
variable "oidc_request_token" {
  type      = string
  sensitive = true
}
'''

NO_SENSITIVE = '''
variable "oidc_request_url" {
  type      = string
  ephemeral = true
}
'''

NEITHER_WITH_VALIDATION = '''
variable "stamp_oidc_request_token_v2" {
  type = string
  validation {
    condition     = length(var.stamp_oidc_request_token_v2) > 0
    error_message = "x"
  }
}
'''

SECRET_VAR = '''
variable "client_secret" {
  type      = string
  sensitive = true
  ephemeral = true
}
'''

PROVIDER_SECRET = '''
provider "azurerm" {
  features {}
  client_secret = var.something
}
'''

PROVIDER_OK = '''
provider "azurerm" {
  features {}
  use_oidc           = true
  oidc_request_token = var.oidc_request_token
}
'''


class Twins(unittest.TestCase):
    def test_ephemeral_sensitive_token_passes(self):
        self.assertEqual(g.text_hits("x.tf", GOOD), [])

    def test_token_without_ephemeral_refused(self):
        hits = g.text_hits("x.tf", NO_EPHEMERAL)
        self.assertEqual(len(hits), 1)
        self.assertIn("ephemeral = true", hits[0])
        self.assertNotIn("sensitive", hits[0])

    def test_url_without_sensitive_refused(self):
        hits = g.text_hits("x.tf", NO_SENSITIVE)
        self.assertEqual(len(hits), 1)
        self.assertIn("sensitive = true", hits[0])

    def test_nested_validation_block_does_not_hide_missing_flags(self):
        hits = g.text_hits("x.tf", NEITHER_WITH_VALIDATION)
        self.assertEqual(len(hits), 1)
        self.assertIn("ephemeral = true and sensitive = true", hits[0])

    def test_client_secret_variable_refused_even_when_ephemeral(self):
        hits = g.text_hits("x.tf", SECRET_VAR)
        self.assertEqual(len(hits), 1)
        self.assertIn("client secret", hits[0])

    def test_provider_client_secret_refused(self):
        hits = g.text_hits("x.tf", PROVIDER_SECRET)
        self.assertEqual(len(hits), 1)
        self.assertIn("client secret", hits[0])

    def test_provider_oidc_passes(self):
        self.assertEqual(g.text_hits("x.tf", PROVIDER_OK), [])

    def test_unrelated_variable_passes(self):
        self.assertEqual(g.text_hits("x.tf", 'variable "location" {\n  type = string\n}\n'), [])


if __name__ == "__main__":
    unittest.main()
