#!/usr/bin/env python3
"""Deterministic steps around the model calls. Reads JSON on stdin.

anchor: number the findings and drop any whose quote is not in the reviewed code.
report: join verdicts to findings. Fails if a finding has no single verdict.
"""
import json
import sys


def squash(text):
    return " ".join(text.split())


def anchor(data):
    code = {f["path"]: squash(f["text"]) for f in data["files"]}
    # Diff lines without their +/-/space marker, so quotes of removed code and
    # of files too large to send in full still match.
    diff, path = {}, None
    for line in data["diff"].splitlines():
        if line.startswith("diff --git "):
            path = line.split(" b/", 1)[-1]
            diff[path] = []
        elif path is not None:
            diff[path].append(line[1:])
    diff = {p: squash("\n".join(lines)) for p, lines in diff.items()}
    kept, dropped = [], []
    for source, findings in data["reviews"].items():
        for item in findings:
            item = {**item, "source": source}
            quote = squash(item["quote"])
            where = item["file"]
            if quote and (quote in code.get(where, "") or quote in diff.get(where, "")):
                kept.append({"id": len(kept) + 1, **item})
            else:
                dropped.append(item)
    return {"count": len(kept), "candidates": kept, "dropped": dropped}


def report(data):
    verdicts = {}
    for item in data["verdicts"]:
        if item["id"] in verdicts:
            sys.exit(f"finding {item['id']} has more than one verdict")
        verdicts[item["id"]] = item
    missing = [c["id"] for c in data["candidates"] if c["id"] not in verdicts]
    if missing:
        sys.exit(f"no verdict for findings {missing}")
    final = [{**c, "verdict": verdicts[c["id"]]["verdict"], "reason": verdicts[c["id"]]["reason"]}
             for c in data["candidates"]]
    confirmed = [f for f in final if f["verdict"] == "confirmed"]
    return {"blocking": sum(f["severity"] == "bug" for f in confirmed),
            "confirmed": confirmed,
            "uncertain": [f for f in final if f["verdict"] == "uncertain"],
            "rejected": [f for f in final if f["verdict"] in ("rejected", "duplicate")],
            "unanchored": data["dropped"], "omitted_files": data["omitted"]}


if __name__ == "__main__":
    steps = {"anchor": anchor, "report": report}
    if len(sys.argv) != 2 or sys.argv[1] not in steps:
        sys.exit(__doc__)
    print(json.dumps(steps[sys.argv[1]](json.load(sys.stdin))))
