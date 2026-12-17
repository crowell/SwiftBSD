"""On-demand, verified FreeBSD quarterly package subsets for one QEMU session."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
from pathlib import Path
import re
import secrets
import subprocess
import tarfile
import tempfile
import threading
import urllib.parse

import repository


def metadata(rows):
    def pack(member, data):
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w:gz") as package:
            info = tarfile.TarInfo(member)
            info.size = len(data)
            package.addfile(info, io.BytesIO(data))
        return archive.getvalue()

    def encode(value):
        return json.dumps(value, separators=(",", ":")).encode()

    return {
        "data.pkg": pack("data", encode(dict(groups=[], expired_packages=[], packages=rows))),
        "packagesite.pkg": pack("packagesite.yaml", b"".join(encode(r) + b"\n" for r in rows)),
        "meta.conf": b'version = 2; packing_format = "tgz";\n',
    }


class Quarterly:
    """Guest requests select package names only. All URLs come from a signed index."""
    def __init__(self, abi, directory):
        if abi not in repository.ABI.values() or directory.resolve() != directory:
            raise ValueError("unexpected ABI or package directory")
        self.directory = directory
        self.base = f"https://pkg.FreeBSD.org/FreeBSD:15:{abi}/quarterly/"
        # Keep the pinned desktop image independent of rolling quarterly updates.
        with tempfile.TemporaryDirectory(dir=directory) as scratch:
            index = Path(scratch) / "packagesite.pkg"
            with repository.cached(index, self.base + index.name, 32 << 20, False) as source:
                data, digest = repository.signed_index(source, directory)
        self.rows = repository.packages(data, abi)
        print(f"FreeBSD quarterly {abi}, {len(self.rows)} names, signed catalogue {digest}", flush=True)
        self.served = set()

    def request(self, query, path):
        if len(query) > 1024 or not re.fullmatch(r"[a-zA-Z0-9_+.,-]+", query):
            raise ValueError("expected comma-separated package names")
        names = query.split(",")
        selected = repository.closure(self.rows, names, False)
        if len(selected) > 320 or sum(row["pkgsize"] > 2 << 20 for row in selected.values()) > 6:
            raise ValueError("dependency set exceeds guest disk limits")
        files = {}
        for name, row in selected.items():
            repository.check_row(name, row)
            if row["pkgsize"] > 16 << 20:
                raise ValueError(f"{name} exceeds the guest disk limits")
            files[row["path"]] = name
        if path in ("meta.conf", "data.pkg", "packagesite.pkg"):
            return metadata(list(selected.values()))[path]
        if path not in files:
            raise FileNotFoundError(path)
        name = files[path]
        row = selected[name]
        # Content-addressed cache. The browser and guest cannot supply
        # host paths. Recheck cached archives before sending any bytes.
        cache = self.directory / ("quarterly-" + row["sum"][2:] + ".pkg")
        with repository.cached(cache, self.base + row["path"], row["pkgsize"], False) as stream:
            repository.verify(stream, row)
            stream.seek(0)
            payload = stream.read()
        print(f"Verified and served {name} {row['version']} ({len(payload)} bytes)", flush=True)
        self.served.add(name)
        return payload


def serve(stack, abi, directory):
    source = Quarterly(abi, directory)
    token = secrets.token_hex(16)

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            try:
                parts = urllib.parse.unquote(self.path).split("/", 3)
                if len(parts) != 4 or parts[:2] != ["", token]:
                    self.send_error(404)
                    return
                data = source.request(parts[2], parts[3])
            except FileNotFoundError:
                self.send_error(404)
                return
            except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as exc:
                print(f"Quarterly request rejected: {exc!a}", flush=True)
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

        do_HEAD = do_GET

        def log_message(self, *args):
            pass

    # Serial requests avoid concurrent cache replacement. The server is
    # reachable from QEMU's user network through its host alias only.
    class Server(HTTPServer):
        def get_request(self):
            sock, address = super().get_request()
            sock.settimeout(20)
            return sock, address
    http = stack.enter_context(Server(("127.0.0.1", 0), Handler))
    threading.Thread(target=http.serve_forever, daemon=True).start()
    stack.callback(http.shutdown)
    return source, f"http://10.0.2.2:{http.server_port}/{token}"
