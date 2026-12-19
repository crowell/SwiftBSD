"""Verify upstream source bytes before selecting driver code and declarations.

No local source file is patched. Keep upstream notices and #line locations in
the generated input. A new upstream file hash requires reviewing its ranges.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[2]
LOCK = Path(__file__).with_name("sources.json")
CACHE = ROOT / ".build/drivers/sources"


def source(project, relative, digest, repo, args):
    checkout = args.freebsd if project == "freebsd-src" else args.drm
    path = (checkout or CACHE / project) / relative
    if path.is_file():
        data = path.read_bytes()
    elif args.fetch and checkout is None:
        url = f"https://raw.githubusercontent.com/freebsd/{project}/{repo['revision']}/{relative}"
        with urlopen(url, timeout=45) as response:
            data = response.read(2 << 20)
    else:
        raise ValueError(f"Missing {path}. Set FREEBSD_SRC / DRM_KMOD or run make fetch-driver-sources.")
    actual = hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise ValueError(f"Unexpected {path} SHA256 {actual}. Expected {project} at {repo['revision']}.")
    if args.fetch and checkout is None and not path.exists():
        write(path, data)
    return data.decode("utf-8").splitlines(keepends=True)


def write(path, data):
    if path.is_file() and path.read_bytes() == data:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    os.replace(tmp.name, path)


def generate(args):
    files = {}
    for project, repo in json.loads(LOCK.read_text()).items():
        for relative, item in repo["files"].items():
            lines = source(project, relative, item["sha256"], repo, args)
            for name, ranges in item["extract"].items():
                out = files.setdefault(name, [])
                for first, last in ranges or [(1, len(lines))]:
                    if not 1 <= first <= last <= len(lines):
                        raise ValueError(f"Invalid selection {relative}:{first}-{last}")
                    out.append(f'#line {first} "{project}/{relative}"\n')
                    out.extend(lines[first - 1:last])
                    out.append("\n")
    # Only the matching fields are consumed. Preserve the original PCI
    # table expressions, but give driver_data the name of its profile,
    # never an address masquerading as an initialized driver structure.
    infos = sorted(set(re.findall(r"&([a-z0-9_]+_info)\b", "".join(files["i915_ids.inc"]))))
    files["i915_names.inc"] = [f'static const char {k}[] = "{k}";\n' for k in infos]
    configs = dict(re.findall(r"-D(CONFIG_IWL\w+)=(\d+)\s", "".join(files.pop("iwl.mk"))))
    files["iwl_config.inc"] = [f"#define {k} {configs[k]}\n"
                                for k in ("CONFIG_IWLDVM", "CONFIG_IWLMVM", "CONFIG_IWLMLD")]
    for name, content in files.items():
        write(args.output / name, "".join(content).encode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--freebsd", type=Path)
    parser.add_argument("--drm", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--fetch", action="store_true", help="populate only the private .build source cache")
    try:
        generate(parser.parse_args())
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
