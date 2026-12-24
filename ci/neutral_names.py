#!/usr/bin/env python3
"""Neutral-name gate: refuse any listed name in the tree, the branch's commit messages, or given text.

The list is ci/denylist.hmac: one entry per line, "<HMAC-SHA256 hex> word" (one word) or
"<HMAC-SHA256 hex> multi <letters-only length>" (two or more words). The key is NOT in this repository, so
the list can't be guessed from. The first entry, "<hex> check", is a keyed hash over all the other entries:
it proves that the key is the list's own (a wrong key would match nothing and pass everything) and that no
entry was removed, changed or added without the key.

The key: the variable NEUTRAL_NAMES_KEY (in CI, the Actions secret of that name), else the private file
~/.config/avd-stamp/neutral-names.key. 64 hex characters. No key, or another key, is a REFUSAL, never a
pass. GitHub gives no secret to a pull request from a fork, so this check fails there: a maintainer reads
the change and pushes it to a branch of this repository, where the check runs.

Normalisation: NFKC, lowercase, invisible formatting characters (Unicode category Cf) removed.
- "word" entries match whole tokens only (a token is a run of letters and digits), so an ordinary word
  that merely contains a short entry is not refused.
- "multi" entries also match letters-only: every letter run joined with separators removed, and every
  window of the entry's length hashed, so joined and hyphenated spellings are caught.

Usage:
  neutral_names.py --tree [--commits RANGE]     check tracked files (and commit messages in RANGE)
  neutral_names.py --text FILE                  check one text file (for example a PR body)
  neutral_names.py --make-list FILE             write the whole list from FILE, one name per line (a private
                                                file outside the repository); prints the count only
Exit 1 with one line per hit (file, line, entry kind); exit 0 when clean.
"""
import hashlib
import hmac
import os
import re
import subprocess
import sys
import unicodedata

LIST = "ci/denylist.hmac"
KEY_VARIABLE = "NEUTRAL_NAMES_KEY"
KEY_FILE = "~/.config/avd-stamp/neutral-names.key"
CHECK_TEXT = "neutral-names: the list belongs to this key"
SELF = {LIST}
# The one place a listed name may stand: the copyright line of the licence. By the file and the sha256 of the WHOLE line, so
# the name on another line, or this line in another file, is refused like anywhere else.
ALLOWED = {"LICENSE.md": "f8f6ee4ba64fe37e4d2f2ea772263f010e97ac81b268226fe76d51b872df4c16"}


def clean(text):
    """NFKC and invisible formatting (Cf) characters removed; case kept."""
    text = unicodedata.normalize("NFKC", text)
    return "".join(ch for ch in text if unicodedata.category(ch) != "Cf")


def norm(text):
    return clean(text).lower()


# Sub-token boundaries inside one token, found BEFORE lowercasing: lower-to-upper (fetchFoo), an
# upper run before an upper-lower pair (FOOBuddy), and letter-digit changes (foo2).
BOUNDARY = re.compile(r"(?<=[^\W\d_])(?=\d)|(?<=\d)(?=[^\W\d_])|(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])")


def word_tokens(text):
    """Whole tokens and their sub-tokens, lowercased."""
    out = []
    for token in re.findall(r"[^\W_]+", clean(text)):
        out.append(token.lower())
        parts = BOUNDARY.split(token)
        if len(parts) > 1:
            out.extend(part.lower() for part in parts if part)
    return out


def load_key():
    """The key, or a refusal. The value is never printed."""
    value = os.environ.get(KEY_VARIABLE, "").strip()
    path = os.path.expanduser(KEY_FILE)
    if not value and os.path.isfile(path):
        with open(path, encoding="utf-8") as handle:
            value = handle.read().strip()
    if not value:
        raise SystemExit(f"REFUSED neutral-names-key: no key in {KEY_VARIABLE} or {KEY_FILE}, so the names were NOT checked "
                         "(a pull request from a fork gets no key: a maintainer pushes it to a branch of this repository)")
    if not re.fullmatch(r"[0-9a-f]{64}", value):
        raise SystemExit("REFUSED neutral-names-key: the key is not 64 hex characters, so the names were NOT checked")
    return bytes.fromhex(value)


def h(text, key):
    return hmac.digest(key, text.encode("utf-8"), "sha256").hex()


def seal(entries, key):
    """The check entry's hash: over the check text and every entry, in the list's order."""
    return h("\n".join([CHECK_TEXT, *entries]), key)


def load(key, path=LIST):
    words, multi, checks, entries = set(), {}, [], []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        digest, kind, *length = line.split()
        if kind == "check":
            checks.append(digest)
            continue
        entries.append(line)
        if kind == "word":
            words.add(digest)
        elif kind == "multi":
            multi.setdefault(int(length[0]), set()).add(digest)
        else:
            raise SystemExit(f"{path}: unknown kind {kind!r}")
    if not entries:
        raise SystemExit("REFUSED neutral-names-list: the list has no entries, so the names were NOT checked")
    if len(checks) != 1 or not hmac.compare_digest(checks[0], seal(entries, key)):
        raise SystemExit("REFUSED neutral-names-key: the list was made with another key, or was changed without it, so the names "
                         "were NOT checked (--make-list writes it)")
    return words, multi


def allowed(path, line):
    return path in ALLOWED and hashlib.sha256(line.encode("utf-8")).hexdigest() == ALLOWED[path]


def hits_in(text, words, multi, key):
    found = []
    t = norm(text)
    if any(h(token, key) in words for token in word_tokens(text)):
        found.append("word")
    letters = "".join(ch for ch in t if ch.isalpha())
    for length, digests in multi.items():
        for i in range(0, max(0, len(letters) - length + 1)):
            if h(letters[i:i + length], key) in digests:
                found.append("multi")
                break
    return found


def entry_for(name, key):
    parts = re.findall(r"[^\W_]+", norm(name))
    if len(parts) == 1:
        return f"{h(parts[0], key)} word"
    letters = "".join(ch for ch in norm(name) if ch.isalpha())
    return f"{h(letters, key)} multi {len(letters)}"


def list_text(names, key):
    """The whole list. Sorted by hash, so the order says nothing about the names."""
    entries = sorted({entry_for(name, key) for name in names if name.strip()})
    if not entries:
        raise SystemExit("REFUSED neutral-names-list: the file has no names, so no list was written")
    return "\n".join(["# Neutral-name list for ci/neutral_names.py (keyed hashes; the key is not in this repository).",
                      f"{seal(entries, key)} check", *entries]) + "\n"


def main(argv):
    key = load_key()
    if len(argv) == 2 and argv[0] == "--make-list":
        text = list_text(open(argv[1], encoding="utf-8").read().splitlines(), key)
        with open(LIST, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(text)
        print(f"{LIST}: {len(text.splitlines()) - 2} entries")
        return 0
    words, multi = load(key)
    bad = []
    if argv[:1] == ["--text"]:
        for n, line in enumerate(open(argv[1], encoding="utf-8", errors="replace"), 1):
            bad += [f"{argv[1]}:{n}: {k}" for k in hits_in(line, words, multi, key)]
    elif argv[:1] == ["--tree"]:
        files = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
        for path in files:
            if path in SELF:
                continue
            bad += [f"{path}: (file name) {k}" for k in hits_in(path, words, multi, key)]
            try:
                content = open(path, encoding="utf-8").read()
            except (UnicodeDecodeError, IsADirectoryError):
                print(f"SKIPPED {path}: not UTF-8 text (only its file name was checked)")
                continue
            for n, line in enumerate(content.splitlines(), 1):
                if allowed(path, line):
                    continue
                bad += [f"{path}:{n}: {k}" for k in hits_in(line, words, multi, key)]
        if len(argv) == 3 and argv[1] == "--commits":
            log = subprocess.run(["git", "log", "--format=%H%n%an%n%ae%n%B%x00", argv[2]],
                                 capture_output=True, text=True, check=True).stdout
            for record in log.split("\x00"):
                if record.strip():
                    sha = record.strip().split("\n", 1)[0]
                    bad += [f"commit {sha[:12]}: {k}" for k in hits_in(record, words, multi, key)]
    else:
        print(__doc__)
        return 2
    for line in bad:
        print("REFUSED " + line)
    print(f"RESULT: {'FAIL' if bad else 'PASS'} ({len(bad)} hit(s))")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
