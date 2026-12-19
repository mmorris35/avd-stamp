#!/usr/bin/env python3
"""Repository gate for a public stamp repo: refuse content that belongs only in the operator's private files.

Refuses, among tracked files:
- Terraform state or plan files (*.tfstate, *.tfstate.backup, *.tfplan, crash.log);
- any *.tfvars or *.tfvars.json except the shipped example.tfvars.json;
- compliance practice identifiers (the mapping is private), e.g. "AC.L2-3.1.1", "IA.L1-3.5.1", "SC.L2-3.13.11",
  and bare "3.x.y" control numbers next to the words control, practice or requirement.
Usage: repo_gate.py --tree    (exit 1 with one line per hit; 0 when clean)
"""
import re
import subprocess
import sys

PRACTICE = re.compile(r"\b[A-Z]{2}\.L[12]-3\.\d{1,2}\.\d{1,2}\b")
BARE = re.compile(r"\b(?:control|practice|requirement)s?\s+3\.\d{1,2}\.\d{1,2}\b", re.I)
STATE = re.compile(r"(^|/)(crash\.log|[^/]*\.tfstate(\.backup)?|[^/]*\.tfplan)$")
TFVARS = re.compile(r"(^|/)[^/]*\.tfvars(\.json)?$")
ALLOWED_TFVARS = {"example.tfvars.json"}
SELF = {"ci/repo_gate.py", "ci/test_repo_gate.py"}


def file_hits(path):
    name = path.rsplit("/", 1)[-1]
    out = []
    if STATE.search(path):
        out.append(f"{path}: state or plan file")
    if TFVARS.search(path) and name not in ALLOWED_TFVARS:
        out.append(f"{path}: tfvars file other than example.tfvars.json")
    return out


def text_hits(path, text):
    out = []
    for n, line in enumerate(text.splitlines(), 1):
        if PRACTICE.search(line) or BARE.search(line):
            out.append(f"{path}:{n}: practice identifier")
    return out


def main(argv):
    if argv != ["--tree"]:
        print(__doc__)
        return 2
    files = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
    bad = []
    for path in files:
        bad += file_hits(path)
        if path in SELF:
            continue
        try:
            bad += text_hits(path, open(path, encoding="utf-8").read())
        except (UnicodeDecodeError, IsADirectoryError):
            continue
    for line in bad:
        print("REFUSED " + line)
    print(f"RESULT: {'FAIL' if bad else 'PASS'} ({len(bad)} hit(s))")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
