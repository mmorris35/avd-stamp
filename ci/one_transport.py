#!/usr/bin/env python3
"""One REST transport (J9; J8a owner review point 4): refuse a second Graph/ARM path through the Azure CLI.

Every Graph, ARM and blob request in this repository goes through lib/clients/Http.ps1 Send-LiveRequest. A request
through `az rest` is a second code path (its own paging, throttling, refusals and token handling) that drifts from the
first, so it is refused wherever it appears in tracked files outside tests/: code, data and docs alike.

Patterns (each hit is named):
- "az rest": the CLI verb in prose, a comment, a command or a data file;
- "'rest', '--method'": the verb as the first element of an argument list built for the az process.

Allowed, by name and with a reason, in ALLOW below only. tests/ is out of scope (a test may name the pattern it refuses).
Usage: one_transport.py --tree    (exit 1 with one line per hit; 0 when clean; the hit count is printed)
"""
import re
import subprocess
import sys

PATTERNS = (
    ("az rest", re.compile(r"\baz\s+rest\b", re.I)),
    ("az argument list 'rest', '--method'", re.compile(r"['\"]rest['\"]\s*,\s*['\"]--method['\"]")),
)
SELF = {"ci/one_transport.py", "ci/test_one_transport.py"}
# path -> reason. The J5 rehearsal root is a separate Terraform root with its own AVD-only live client, out of J9's scope
# (brief: "Don't touch rehearsal/"); folding it onto lib/clients is a follow-up. Nothing else is allowed.
ALLOW = {
    "rehearsal/avd-only/lib/Rehearsal.ps1": "J5 rehearsal root, out of J9 scope; follow-up: move onto lib/clients",
}


def in_scope(path):
    if path in SELF or path in ALLOW:
        return False
    return not path.startswith("tests/")


def text_hits(path, text):
    """One line per hit: path, line number and the pattern's name."""
    out = []
    for n, line in enumerate(text.splitlines(), 1):
        for name, rx in PATTERNS:
            if rx.search(line):
                out.append(f"{path}:{n}: {name}")
    return out


def tree_hits(files):
    bad = []
    for path in files:
        if not in_scope(path):
            continue
        try:
            text = open(path, encoding="utf-8").read()
        except (UnicodeDecodeError, IsADirectoryError, FileNotFoundError):
            continue
        bad += text_hits(path, text)
    return bad


def main(argv):
    if argv != ["--tree"]:
        print(__doc__)
        return 2
    files = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
    bad = tree_hits(files)
    for line in bad:
        print("REFUSED " + line)
    for path, reason in sorted(ALLOW.items()):
        print(f"ALLOWED {path}: {reason}")
    print(f"RESULT: {'FAIL' if bad else 'PASS'} ({len(bad)} hit(s) outside tests/)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
