"""Encode an offline pkg repository from already authenticated quarterly rows."""
import io
import json
import tarfile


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
