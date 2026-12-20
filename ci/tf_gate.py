#!/usr/bin/env python3
"""Terraform gate for a public stamp repo: the OIDC token path is ephemeral, and no client secret exists.

Refuses, among tracked *.tf files:
- a variable whose name contains "oidc_request_token" or "oidc_request_url" without both `ephemeral = true`
  and `sensitive = true` (a plain variable would be written to the saved plan);
- any variable whose name contains "client_secret" (the stamp identity signs a certificate assertion; a
  secret variable has no place here);
- a `client_secret` or `client_secret_file_path` argument inside any provider block.
Usage: tf_gate.py --tree    (exit 1 with one line per hit; 0 when clean)
"""
import re
import subprocess
import sys

TOKEN_VAR = re.compile(r"oidc_request_(token|url)")
SECRET_VAR = re.compile(r"client_secret")
BLOCK_OPEN = re.compile(r'^\s*(variable|provider)\s+"([^"]+)"\s*\{')
PROVIDER_SECRET = re.compile(r"^\s*client_secret(_file_path)?\s*=")


def blocks(text):
    """Yield (kind, name, first_line_no, body) for each top-level variable or provider block."""
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        m = BLOCK_OPEN.match(lines[i])
        if not m:
            i += 1
            continue
        depth = lines[i].count("{") - lines[i].count("}")
        body = []
        j = i + 1
        while j < len(lines) and depth > 0:
            depth += lines[j].count("{") - lines[j].count("}")
            body.append(lines[j])
            j += 1
        yield m.group(1), m.group(2), i + 1, "\n".join(body)
        i = j


def flag_true(body, name):
    return re.search(r"^\s*%s\s*=\s*true\s*(#.*)?$" % name, body, re.M) is not None


def text_hits(path, text):
    out = []
    for kind, name, line, body in blocks(text):
        if kind == "variable":
            if SECRET_VAR.search(name):
                out.append(f"{path}:{line}: variable {name!r} names a client secret")
            if TOKEN_VAR.search(name):
                missing = [f for f in ("ephemeral", "sensitive") if not flag_true(body, f)]
                if missing:
                    out.append(f"{path}:{line}: variable {name!r} lacks {' and '.join(m + ' = true' for m in missing)}")
        elif kind == "provider":
            for n, bl in enumerate(body.splitlines(), line + 1):
                if PROVIDER_SECRET.match(bl):
                    out.append(f"{path}:{n}: provider {name!r} sets a client secret")
    return out


def main(argv):
    if argv != ["--tree"]:
        print(__doc__)
        return 2
    files = subprocess.run(["git", "ls-files", "*.tf", "**/*.tf"], capture_output=True, text=True, check=True).stdout.split()
    bad = []
    for path in files:
        bad += text_hits(path, open(path, encoding="utf-8").read())
    for line in bad:
        print("REFUSED " + line)
    print(f"RESULT: {'FAIL' if bad else 'PASS'} ({len(bad)} hit(s))")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
