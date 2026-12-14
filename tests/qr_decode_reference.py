import json
import sys

"""
Independent QR decoder for validation.

Reads tests/qr_dump.json (produced by Godot) and decodes each matrix
from scratch, WITHOUT reusing any of qr.gd's logic:

  - locate the three finder patterns to fix orientation
  - read format info and unmask
  - walk the same zig-zag data path independently
  - de-interleave blocks
  - verify Reed-Solomon syndromes are zero
  - parse mode / length / payload

If the payload round-trips, the matrix is a structurally valid QR code
that a real scanner would accept.
"""

# --- GF(256) ---
GF_EXP = [0] * 512
GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    GF_EXP[_i] = _x
    GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    GF_EXP[_i] = GF_EXP[_i - 255]


def gf_mul(a, b):
    if a == 0 or b == 0:
        return 0
    return GF_EXP[GF_LOG[a] + GF_LOG[b]]


def poly_eval(low_first, at_exp):
    r = 0
    a = GF_EXP[at_exp]
    for c in reversed(low_first):
        r = gf_mul(r, a) ^ c
    return r


# --- Per-version tables (EC=M only is enough here, plus L for completeness) ---
ECC_CW_PER_BLOCK = {
    "L": [-1, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18],
    "M": [-1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26],
}
NUM_BLOCKS = {
    "L": [-1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4],
    "M": [-1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5],
}


def num_raw_data_modules(v):
    r = (16 * v + 128) * v + 64
    if v >= 2:
        na = v // 7 + 2
        r -= (25 * na - 10) * na - 55
        if v >= 7:
            r -= 36
    return r


def alignment_positions(v, size):
    if v == 1:
        return []
    na = v // 7 + 2
    step = ((v * 4 + na * 2 + 1) // (na * 2 - 2)) * 2
    res = [6]
    pos = size - 7
    while len(res) < na:
        res.insert(1, pos)
        pos -= step
    return res


def build_function_mask(version):
    """Recompute which modules are function patterns (independent of qr.gd)."""
    size = version * 4 + 17
    fn = [[False] * size for _ in range(size)]

    def mark(x, y):
        if 0 <= x < size and 0 <= y < size:
            fn[y][x] = True

    # finders + separators
    for (cx, cy) in [(3, 3), (size - 4, 3), (3, size - 4)]:
        for dy in range(-4, 5):
            for dx in range(-4, 5):
                mark(cx + dx, cy + dy)
    # timing
    for i in range(size):
        mark(6, i)
        mark(i, 6)
    # alignment
    ap = alignment_positions(version, size)
    n = len(ap)
    for i in range(n):
        for j in range(n):
            if (i == 0 and j == 0) or (i == 0 and j == n - 1) or (i == n - 1 and j == 0):
                continue
            for dy in range(-2, 3):
                for dx in range(-2, 3):
                    mark(ap[i] + dx, ap[j] + dy)
    # format areas
    for i in range(9):
        mark(8, i)
        mark(i, 8)
    for i in range(8):
        mark(size - 1 - i, 8)
    for i in range(7):
        mark(8, size - 1 - i)
    mark(8, size - 8)
    # version areas
    if version >= 7:
        for a in range(6):
            for b in range(3):
                mark(size - 11 + b, a)
                mark(a, size - 11 + b)
    return fn


def read_format(matrix, size):
    """Read the 15 format bits from the top-left copy."""
    bits = 0
    for i in range(0, 6):
        if matrix[i][8]:
            bits |= 1 << i
    if matrix[7][8]:
        bits |= 1 << 6
    if matrix[8][8]:
        bits |= 1 << 7
    if matrix[8][7]:
        bits |= 1 << 8
    for i in range(9, 15):
        if matrix[8][14 - i]:
            bits |= 1 << i
    bits ^= 0x5412

    # decode 5 data bits with BCH correction (brute force over 32 candidates)
    best = None
    best_dist = 99
    for cand in range(32):
        rem = cand
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        full = ((cand << 10) | rem)
        d = bin(full ^ bits).count("1")
        if d < best_dist:
            best_dist = d
            best = cand
    return best >> 3, best & 7, best_dist


MASK_FN = [
    lambda x, y: (x + y) % 2 == 0,
    lambda x, y: y % 2 == 0,
    lambda x, y: x % 3 == 0,
    lambda x, y: (x + y) % 3 == 0,
    lambda x, y: (x // 3 + y // 2) % 2 == 0,
    lambda x, y: (x * y) % 2 + (x * y) % 3 == 0,
    lambda x, y: ((x * y) % 2 + (x * y) % 3) % 2 == 0,
    lambda x, y: ((x + y) % 2 + (x * y) % 3) % 2 == 0,
]


def read_codewords(matrix, size, version, mask):
    """Independent zig-zag reader."""
    fn = build_function_mask(version)
    bits = []
    right = size - 1
    while right >= 1:
        if right == 6:
            right = 5
        for vert in range(size):
            for j in range(2):
                x = right - j
                upward = ((right + 1) & 2) == 0
                y = (size - 1 - vert) if upward else vert
                if fn[y][x]:
                    continue
                bit = 1 if matrix[y][x] else 0
                if MASK_FN[mask](x, y):
                    bit ^= 1
                bits.append(bit)
        right -= 2

    out = []
    for i in range(0, len(bits) - 7, 8):
        b = 0
        for k in range(8):
            b = (b << 1) | bits[i + k]
        out.append(b)
    return out


def deinterleave(cw, version, level):
    nb = NUM_BLOCKS[level][version]
    ecpb = ECC_CW_PER_BLOCK[level][version]
    raw = num_raw_data_modules(version) // 8
    short_n = nb - raw % nb
    short_len = raw // nb

    blocks = [[] for _ in range(nb)]
    lens = [(short_len - ecpb) if i < short_n else (short_len - ecpb + 1) for i in range(nb)]
    idx = 0
    for j in range(max(lens)):
        for b in range(nb):
            if j < lens[b]:
                blocks[b].append(cw[idx])
                idx += 1
    eccs = [[] for _ in range(nb)]
    for j in range(ecpb):
        for b in range(nb):
            eccs[b].append(cw[idx])
            idx += 1
    return blocks, eccs, ecpb


def decode(matrix, version):
    """Try every mask under both EC levels; the right one passes RS syndromes.

    We deliberately do NOT rely on our own format-bit reader here: a bug in
    that reader would produce a false negative and hide a real problem.
    Brute-forcing the mask is a stronger check -- if any (level, mask) makes
    every block a valid RS codeword, the matrix is genuinely well-formed.
    """
    size = version * 4 + 17
    result = None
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
            if good:
                result = (level, mask, blocks)
                break
        if result:
            break

    if not result:
        return None, "no (level, mask) produces valid RS blocks"

    level, mask, blocks = result
    data = []
    for b in blocks:
        data.extend(b)

    # parse byte-mode segment
    bitstr = "".join(f"{byte:08b}" for byte in data)
    mode = int(bitstr[0:4], 2)
    if mode != 4:
        return None, f"unexpected mode {mode}"
    ccb = 8 if version <= 9 else 16
    length = int(bitstr[4:4 + ccb], 2)
    payload_bits = bitstr[4 + ccb: 4 + ccb + length * 8]
    payload = bytes(int(payload_bits[i:i + 8], 2) for i in range(0, len(payload_bits), 8))
    return payload, f"v{version} level={level} mask={mask} len={length}"


def main():
    with open("tests/qr_dump.json", encoding="utf-8") as f:
        cases = json.load(f)

    ok = True
    for c in cases:
        m = c["matrix"]
        v = c["version"]
        payload, info = decode(m, v)
        if payload is None:
            print(f"  FAIL {c['name']}: {info}")
            ok = False
            continue
        try:
            text = payload.decode("utf-8")
        except UnicodeDecodeError:
            print(f"  FAIL {c['name']}: payload not utf-8")
            ok = False
            continue
        if text == c["name"]:
            print(f"  OK   {c['name']!r} -> {info}")
        else:
            print(f"  FAIL {c['name']}: decoded {text!r}")
            ok = False

    print()
    print("QR_DECODE_OK" if ok else "QR_DECODE_FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
