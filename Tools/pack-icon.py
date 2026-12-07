from pathlib import Path
from struct import pack
from sys import argv

source = Path(argv[1])
chunks = []
for code, size, retina in [
    (b"icp4", 16, False), (b"icp5", 32, False), (b"icp6", 32, True),
    (b"ic07", 128, False), (b"ic08", 256, False), (b"ic09", 512, False),
    (b"ic10", 512, True), (b"ic11", 16, True), (b"ic12", 32, True),
    (b"ic13", 128, True), (b"ic14", 256, True),
]:
    suffix = "@2x" if retina else ""
    image = (source / f"icon_{size}x{size}{suffix}.png").read_bytes()
    chunks.append(pack(">4sI", code, len(image) + 8) + image)
body = b"".join(chunks)
Path(argv[2]).write_bytes(pack(">4sI", b"icns", len(body) + 8) + body)
