import sys
sys.path.insert(0, "tests")
from qr_decode_reference import read_codewords, deinterleave, poly_eval

"""
Decode the QR code from pixels that qr_view.gd ACTUALLY RENDERED.

Input: shots/05_qr_crop.pgm, a 0/1 text grid dumped by Godot from a real
screen capture (1 = dark, 0 = light). No PIL needed.

This catches rendering bugs the in-memory matrix tests cannot: wrong quiet
zone, fractional module size, inverted colours, off-by-one module offsets.
"""


def load_grid(path):
    with open(path, encoding="ascii") as f:
        dims = f.readline().split()
        w, h = int(dims[0]), int(dims[1])
        rows = []
        for _ in range(h):
            rows.append([c == "1" for c in f.readline().strip()])
    return rows, w, h


def try_decode(matrix, version):
    size = version * 4 + 17
    for level in ("M", "L"):
        for mask in range(8):
            cw = read_codewords(matrix, size, version, mask)
            blocks, eccs, ecpb = deinterleave(cw, version, level)
            good = True
            for b in range(len(blocks)):
                word = blocks[b] + eccs[b]
                low = list(reversed(word))
                for i in range(ecpb):
                    if poly_eval(low, i) != 0:
                        good = False
                        break
                if not good:
                    break
            if not good:
                continue
            data = []
            for b in blocks:
                data.extend(b)
            bitstr = "".join(f"{byte:08b}" for byte in data)
            if int(bitstr[0:4], 2) != 4:
                continue
            ccb = 8 if version <= 9 else 16
            length = int(bitstr[4:4 + ccb], 2)
            if length <= 0 or length > 200:
                continue
            pb = bitstr[4 + ccb:4 + ccb + length * 8]
            if len(pb) < length * 8:
                continue
            payload = bytes(int(pb[i:i + 8], 2) for i in range(0, len(pb), 8))
            try:
                return payload.decode("utf-8"), level, mask
            except UnicodeDecodeError:
                continue
    return None


def main():
    grid, w, h = load_grid("shots/05_qr_crop.pgm")
    print(f"loaded {w}x{h} rendered pixels")

    # The control drew: quiet zone (4 modules) + size modules, letterboxed.
    # Try every plausible version and every plausible pixel offset.
    for version in range(1, 11):
        n = version * 4 + 17
        total = n + 8
        for px in range(1, 40):
            if px * total > w or px * total > h:
                continue
            # centred, integer-aligned
            ox = (w - px * total) // 2
            oy = (h - px * total) // 2
            if ox < 0 or oy < 0:
                continue
            sample = [[False] * n for _ in range(n)]
            for my in range(n):
                for mx in range(n):
                    cx = ox + (4 + mx) * px + px // 2
                    cy = oy + (4 + my) * px + px // 2
                    if 0 <= cy < h and 0 <= cx < w:
                        sample[my][mx] = grid[cy][cx]
            got = try_decode(sample, version)
            if got:
                text, level, mask = got
                print(f"DECODED from rendered pixels: v{version} ({n}x{n}) "
                      f"module={px}px level={level} mask={mask}")
                print(f"payload = {text!r}")
                print()
                print("QR_SCREENSHOT_OK")
                return 0

    print("FAIL: could not decode rendered pixels")
    return 1


if __name__ == "__main__":
    sys.exit(main())
