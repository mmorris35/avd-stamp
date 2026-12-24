#!/usr/bin/env python3
"""Twins for ci/neutral_names.py. They use a made-up list and a made-up key (never the real ones), so
no listed name appears in this file."""
import hashlib
import os
import re
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(__file__))
import neutral_names as nn  # noqa: E402


KEY = bytes.fromhex("0123456789abcdef" * 4)
OTHER_KEY = bytes.fromhex("fedcba9876543210" * 4)


def made_up_file(key=KEY):
    handle = tempfile.NamedTemporaryFile("w", delete=False, suffix=".hmac")
    handle.write(nn.list_text(["zork", "acme widget", ""], key))
    handle.close()
    return handle.name


class Twins(unittest.TestCase):
    def setUp(self):
        self.words, self.multi = nn.load(KEY, made_up_file())

    def hits(self, text):
        return nn.hits_in(text, self.words, self.multi, KEY)

    def test_a_single_word_is_refused_as_a_whole_token(self):
        # Mutant: compare raw text without lowercasing fails here.
        self.assertEqual(self.hits("Ask ZORK about it"), ["word"])

    def test_a_word_inside_an_ordinary_word_passes(self):
        # Mutant: substring match for single words ("bezorkle" refused) fails here.
        self.assertEqual(self.hits("bezorkle and zorkish are fine"), [])

    def test_a_multi_word_name_is_refused_joined_hyphenated_and_spaced(self):
        # Mutant: whole-token matching only for multi-word entries (joined form passes) fails here.
        for text in ("Acme Widget", "acme-widget", "AcmeWidget", "the acme_widget cli"):
            self.assertEqual(self.hits(text), ["multi"], text)

    def test_a_word_glued_into_an_identifier_is_refused(self):
        # Mutant: drop the case and digit boundary split (match whole tokens only) fails here.
        for text in ("ZorkPolicy", "ZORKBuddy", "zork2", "fetchZork", "let zork_count = 1"):
            self.assertEqual(self.hits(text), ["word"], text)

    def test_ordinary_words_that_contain_a_word_still_pass(self):
        # Mutant: substring matching inside a sub-token fails here.
        for text in ("bezorkle", "Zorkish", "BEZORKLE"):
            self.assertEqual(self.hits(text), [], text)

    def test_invisible_formatting_characters_do_not_hide_a_name(self):
        # Mutant: skip the Cf strip (a zero-width joiner splits the word) fails here.
        self.assertEqual(self.hits("zo‍r​k"), ["word"])

    def test_compatibility_forms_are_normalised(self):
        # Mutant: skip NFKC (full-width letters pass) fails here.
        self.assertEqual(self.hits("ｚｏｒｋ"), ["word"])

    def test_clean_text_passes(self):
        self.assertEqual(self.hits("Read-only Conditional Access rehearsal."), [])

    def test_entry_for_kinds(self):
        self.assertTrue(nn.entry_for("Zork", KEY).endswith(" word"))
        self.assertTrue(nn.entry_for("Acme-Widget", KEY).endswith(" multi 10"))


class Key(unittest.TestCase):
    def key_from(self, value, file_text=None):
        home = tempfile.mkdtemp()
        if file_text is not None:
            os.makedirs(os.path.join(home, ".config", "avd-stamp"))
            with open(os.path.join(home, ".config", "avd-stamp", "neutral-names.key"), "w", encoding="utf-8") as handle:
                handle.write(file_text)
        with mock.patch.dict(os.environ, {"HOME": home, "USERPROFILE": home, nn.KEY_VARIABLE: value}):
            return nn.load_key()

    def test_no_key_refuses(self):
        # Mutant: return "clean" when the key is missing fails here. An unset Actions secret arrives as an empty string.
        with self.assertRaisesRegex(SystemExit, "REFUSED neutral-names-key: no key"):
            self.key_from("")

    def test_no_key_refuses_through_the_command_line(self):
        # Mutant: main() catches the refusal and answers 0 fails here.
        with mock.patch.dict(os.environ, {"HOME": tempfile.mkdtemp(), nn.KEY_VARIABLE: ""}):
            with self.assertRaises(SystemExit) as stop:
                nn.main(["--text", __file__])
        self.assertNotIn(stop.exception.code, (0, None))

    def test_a_key_that_is_not_64_hex_refuses_without_showing_it(self):
        with self.assertRaises(SystemExit) as stop:
            self.key_from("not-a-key")
        self.assertIn("not 64 hex", str(stop.exception))
        self.assertNotIn("not-a-key", str(stop.exception))

    def test_the_variable_or_the_private_file(self):
        self.assertEqual(self.key_from(KEY.hex()), KEY)
        self.assertEqual(self.key_from("", KEY.hex() + "\n"), KEY)

    def test_another_key_refuses(self):
        # Mutant: drop the check entry (another key matches nothing, so everything passes) fails here.
        with self.assertRaisesRegex(SystemExit, "made with another key"):
            nn.load(OTHER_KEY, made_up_file())

    def changed_list(self, change):
        path = made_up_file()
        with open(path, encoding="utf-8") as handle:
            lines = change(handle.read().splitlines())
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        return path

    def test_a_list_changed_without_the_key_refuses(self):
        # Mutant: a check entry over the check text alone fails here. Lines: comment, check, two entries.
        changes = {
            "one entry deleted": lambda lines: lines[:-1],
            "one entry changed": lambda lines: lines[:-1] + ["0" * 64 + lines[-1][64:]],
            "one length changed": lambda lines: [line.replace("multi 11", "multi 12").replace("multi 10", "multi 12") for line in lines],
            "one entry added": lambda lines: lines + ["0" * 64 + " word"],
            "no check entry": lambda lines: lines[:1] + lines[2:],
        }
        for name, change in changes.items():
            with self.subTest(name), self.assertRaisesRegex(SystemExit, "changed without it"):
                nn.load(KEY, self.changed_list(change))

    def test_a_list_without_entries_refuses(self):
        with self.assertRaisesRegex(SystemExit, "no entries"):
            nn.load(KEY, self.changed_list(lambda lines: lines[:2]))
        with self.assertRaisesRegex(SystemExit, "no names"):
            nn.list_text(["", "  "], KEY)

    def test_a_guess_without_the_key_is_not_in_the_list(self):
        # Mutant: plain sha256 instead of the keyed hash fails here.
        text = open(made_up_file(), encoding="utf-8").read()
        for guess in ("zork", "acmewidget"):
            self.assertNotIn(hashlib.sha256(guess.encode()).hexdigest(), text)


class RealList(unittest.TestCase):
    def test_every_line_of_the_real_list_has_the_shape(self):
        # No key here: the gate itself proves the key. A length is given for "multi" only.
        lines = [line for line in open(nn.LIST, encoding="utf-8").read().splitlines() if not line.startswith("#")]
        self.assertRegex(lines[0], r"^[0-9a-f]{64} check$")
        self.assertGreater(len(lines), 1)
        for line in lines[1:]:
            self.assertTrue(re.fullmatch(r"[0-9a-f]{64} (word|multi [0-9]+)", line), "a line without the shape")

    def test_the_guessable_list_is_gone(self):
        self.assertFalse(os.path.exists("ci/denylist.sha256"))


if __name__ == "__main__":
    unittest.main()
