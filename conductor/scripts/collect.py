#!/usr/bin/env python3
"""Collect a diff and the changed files at HEAD_REF as one JSON object.

Usage: collect.py REPO BASE HEAD. Reads git objects only, never the working tree.
"""
import json
import re
import subprocess
import sys

MAX_FILE = 60_000
MAX_TOTAL = 250_000
MAX_DIFF = 200_000
SENSITIVE = re.compile(r"(^|/)(\.env[^/]*|[^/]*\.(pem|key|p12|pfx)|id_(rsa|ed25519)[^/]*)$", re.I)


def git(repo, *args):
    run = subprocess.run(["git", "-C", repo, *args], capture_output=True)
    if run.returncode != 0:
        sys.exit(run.stderr.decode(errors="replace").strip() or f"git {args[0]} failed")
    return run.stdout.decode(errors="replace")


def main(repo, base, head):
    base = git(repo, "rev-parse", "--verify", "--end-of-options", base + "^{commit}").strip()
    head = git(repo, "rev-parse", "--verify", "--end-of-options", head + "^{commit}").strip()
    base = git(repo, "merge-base", base, head).strip()
    names = git(repo, "diff", "--name-only", "--no-renames", "-z", base, head).split("\0")
    names = [n for n in names if n]
    blocked = [n for n in names if SENSITIVE.search(n)]
    if blocked:
        sys.exit("refusing to send sensitive-looking files: " + ", ".join(blocked))
    diff = git(repo, "diff", "--no-ext-diff", "--no-textconv", "--no-color",
               "--no-renames", "-U10", base, head)
    if len(diff) > MAX_DIFF:
        sys.exit(f"diff is {len(diff)} characters; the limit is {MAX_DIFF}. Review a smaller range.")
    present = set(filter(None, git(repo, "diff", "--name-only", "--no-renames", "-z",
                                   "--diff-filter=d", base, head).split("\0")))
    files, omitted, total = [], [], 0
    for name in names:
        if name not in present:
            continue
        text = git(repo, "show", f"{head}:{name}")
        if "\0" in text or len(text) > MAX_FILE or total + len(text) > MAX_TOTAL:
            omitted.append(name)
            continue
        total += len(text)
        files.append({"path": name, "text": text})
    print(json.dumps({"base": base, "head": head, "empty": not diff.strip(),
                      "diff": diff, "files": files, "omitted": omitted}))


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
