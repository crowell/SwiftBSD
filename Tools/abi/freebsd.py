"""Offline parser for the native FreeBSD syscall table and generated header."""
import hashlib
import json
import re
import subprocess
from itertools import zip_longest

MASTER = "sys/kern/syscalls.master"
HEADER = "sys/sys/syscall.h"
MAX_SLOTS = 65536
PLACEHOLDERS = {"OBSOL", "RESERVED", "UNIMPL", "NODEF"}


def category(row):
    kind = row[0].split("|")[0]
    if kind in PLACEHOLDERS:
        return "placeholder"
    return "legacy" if kind.startswith("COMPAT") else "native"


def exported(row):
    """Old COMPAT, COMPAT4 and COMPAT6 are not exported by syscall.h."""
    flags, name, _ = row
    kind = flags.split("|")[0]
    if category(row) == "placeholder" or kind in ("COMPAT", "COMPAT4", "COMPAT6"):
        return None
    if kind.startswith("COMPAT"):
        return f"freebsd{kind[6:]}_{name}"
    return name


def parse_master(text):
    rows = []
    lines = (line.strip() for line in text.splitlines())
    lines = (line for line in lines if line and not line.startswith(";"))
    for line in lines:
        if not rows and (line.startswith("#include ") or line == "%%ABI_HEADERS%%"):
            continue
        match = re.fullmatch(r"(\d+)(?:-(\d+))?\s+\w+\s+([A-Z0-9|]+)\s*(.*)", line)
        if not match:
            raise ValueError(f"unrecognized master line: {line}")
        first, last, flags, tail = match.groups()
        end = int(last or first)
        if int(first) != len(rows) or not len(rows) <= end < MAX_SLOTS:
            raise ValueError(f"discontinuous or invalid syscall number: {line}")
        kind = flags.split("|")[0]
        digest = ""
        if kind in PLACEHOLDERS:
            if "{" in tail or "}" in tail:
                raise ValueError(f"unexpected placeholder declaration: {line}")
            name = " ".join(tail.split())
        else:
            if last or not re.fullmatch(r"STD|NOSTD|SYSMUX|COMPAT\d*", kind):
                raise ValueError(f"unsupported master entry: {line}")
            while "}" not in tail:
                more = next(lines, "")
                if not more or more.startswith("#") or "{" in more:
                    raise ValueError(f"invalid declaration: {line}")
                tail += " " + more
            proto = re.fullmatch(r"\{\s*([^{}();]*?\b(\w+)\s*\([^{};]*\)\s*;)\s*\}", tail)
            if not proto:
                raise ValueError(f"unsupported declaration: {tail}")
            name = proto[2]
            tokens = " ".join(re.findall(r"\w+|[^\w\s]", proto[1]))
            digest = hashlib.sha256(tokens.encode()).hexdigest()[:32]
        rows.extend([[flags, name, digest] for _ in range(end + 1 - len(rows))])
    if not rows:
        raise ValueError("empty syscall master")
    return rows


def check_header(text, rows):
    actual, aliases = {}, {}
    for line in re.sub(r"/\*.*?\*/", "", text, flags=re.S).splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r"\s*#define\s+SYS_(\w+)\s+(\d+|SYS_\w+)\s*", line)
        if not match:
            raise ValueError(f"unsupported header line: {line}")
        name, value = match.groups()
        if name in actual or name in aliases:
            raise ValueError(f"duplicate SYS_{name}")
        if value.isdigit():
            actual[name] = int(value)
        else:
            aliases[name] = value[4:]
    expected = {"MAXSYSCALL": len(rows)}
    for number, row in enumerate(rows):
        name = exported(row)
        if name:
            if name in expected:
                raise ValueError(f"duplicate master name SYS_{name}")
            expected[name] = number
    for name in sorted(set(expected) | set(actual)):
        if expected.get(name) != actual.get(name):
            raise ValueError(f"SYS_{name}: master {expected.get(name)}, header {actual.get(name)}")
    for name, target in aliases.items():
        if target not in actual or target == "MAXSYSCALL":
            raise ValueError(f"unresolved SYS_{name} -> SYS_{target}")
    return aliases


def snapshot(root, ref=None):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(root), *args], text=True)

    if ref:
        commit = git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").strip()
        read = lambda path: git("show", commit + ":" + path)
    else:
        commit = None
        read = lambda path: (root / path).read_text(encoding="utf-8")
    rows = parse_master(read(MASTER))
    return dict(commit=commit, aliases=check_header(read(HEADER), rows), slots=rows)


def changes(before, after):
    result = []
    for n, (old, new) in enumerate(zip_longest(before["slots"], after["slots"])):
        if old == new:
            continue
        if not old or not new:
            fields = ["added" if new else "removed"]
        else:
            fields = [key for key, a, b in zip(("flags", "name", "declaration"), old, new) if a != b]
        result.append(dict(number=n, changed=fields, before=old, after=new))
    if before["aliases"] != after["aliases"]:
        result.append(dict(changed=["aliases"], before=before["aliases"], after=after["aliases"]))
    return result


def pin(release, current):
    """Store slot-indexed rows just once, plus the reviewed upstream delta."""
    delta = {str(d["number"]): d["after"] for d in changes(release, current)
             if "number" in d and d["after"]}
    latest = dict(commit=current["commit"], aliases=current["aliases"],
                  size=len(current["slots"]), delta=delta)
    # One row per slot keeps declaration changes legible in reviews.
    rows = ",\n".join(json.dumps(row, separators=(",", ":")) for row in release["slots"])
    return ('{"schema":1,"release":{"commit":' + json.dumps(release["commit"]) +
            ',"aliases":' + json.dumps(release["aliases"], sort_keys=True) +
            ',"slots":[\n' + rows + '\n]},\n"current":' + json.dumps(latest, indent=2) + '}\n')


def unpin(text):
    data = json.loads(text)
    if data["schema"] != 1:
        raise ValueError("unknown baseline schema")
    release, reviewed = data["release"], data["current"]
    rows = release["slots"][:reviewed["size"]]
    rows += [None] * (reviewed["size"] - len(rows))
    for number, row in reviewed["delta"].items():
        rows[int(number)] = row
    if not all(rows):
        raise ValueError("missing pinned slot")
    return release, dict(commit=reviewed["commit"], aliases=reviewed["aliases"], slots=rows)
