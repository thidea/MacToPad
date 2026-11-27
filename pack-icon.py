"""Package the PNG sizes used by modern macOS into an ICNS resource."""
import struct
import sys
from pathlib import Path

iconset, output = map(Path, sys.argv[1:])
entries = {
    "icp4": "icon_16x16.png",
    "ic11": "icon_16x16@2x.png",
    "icp5": "icon_32x32.png",
    "ic12": "icon_32x32@2x.png",
    "ic07": "icon_128x128.png",
    "ic13": "icon_128x128@2x.png",
    "ic08": "icon_256x256.png",
    "ic14": "icon_256x256@2x.png",
    "ic09": "icon_512x512.png",
    "ic10": "icon_512x512@2x.png",
}
chunks = []
for kind, filename in entries.items():
    png = (iconset / filename).read_bytes()
    chunks.append(struct.pack(">4sI", kind.encode(), len(png) + 8) + png)
body = b"".join(chunks)
output.write_bytes(struct.pack(">4sI", b"icns", len(body) + 8) + body)
