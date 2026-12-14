import json, sys

"""
严格解码器：完全按扫描器的真实流程解码。

与之前 qr_decode_reference.py 的关键区别：
  旧版「暴力试 8 种掩码，谁通过 RS 校验就选谁」—— 这掩盖了格式信息写错的问题，
       因为即使格式位是错的，暴力找也能找回正确答案。
  新版「先读格式信息位 -> 得到 EC 等级和掩码 -> 再解码」—— 真实扫描器只有这条路。

如果这个解码器失败，说明手机上一定扫不出来。
"""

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
    size = version * 4 + 17
    fn = [[False] * size for _ in range(size)]

    def mark(x, y):
        if 0 <= x < size and 0 <= y < size:
            fn[y][x] = True

    for (cx, cy) in [(3, 3), (size - 4, 3), (3, size - 4)]:
        for dy in range(-4, 5):
            for dx in range(-4, 5):
                mark(cx + dx, cy + dy)
    for i in range(size):
        mark(6, i)
        mark(i, 6)
    ap = alignment_positions(version, size)
    n = len(ap)
    for i in range(n):
        for j in range(n):
            if (i == 0 and j == 0) or (i == 0 and j == n - 1) or (i == n - 1 and j == 0):
                continue
            for dy in range(-2, 3):
                for dx in range(-2, 3):
                    mark(ap[i] + dx, ap[j] + dy)
    for i in range(9):
        mark(8, i)
        mark(i, 8)
    for i in range(8):
        mark(size - 1 - i, 8)
    for i in range(7):
        mark(8, size - 1 - i)
    mark(8, size - 8)
    if version >= 7:
        for a in range(6):
            for b in range(3):
                mark(size - 11 + b, a)
                mark(a, size - 11 + b)
    return fn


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

FORMAT_EC = {0b01: "L", 0b00: "M", 0b11: "Q", 0b10: "H"}


def read_format_copy1(m):
    """Top-left format copy. Bit i at the positions from ISO 18004."""
    bits = []
    for i in range(0, 6):
        bits.append(1 if m[i][8] else 0)          # (x=8, y=0..5)
    bits.append(1 if m[7][8] else 0)              # (8,7)
    bits.append(1 if m[8][8] else 0)              # (8,8)
    bits.append(1 if m[8][7] else 0)              # (7,8)
    for i in range(9, 15):
        bits.append(1 if m[8][14 - i] else 0)     # (5..0, 8)
    val = 0
    for i, b in enumerate(bits):
        val |= b << i
    return val


def read_format_copy2(m, size):
    """Second format copy: bits 0-7 in the top-right, 8-14 in the bottom-left."""
    bits = []
    for i in range(0, 8):
        bits.append(1 if m[8][size - 1 - i] else 0)
    for i in range(8, 15):
        bits.append(1 if m[size - 15 + i][8] else 0)
    val = 0
    for i, b in enumerate(bits):
        val |= b << i
    return val


def decode_format(raw):
    """BCH-correct the 15-bit format word and return (ec_level, mask)."""
    raw ^= 0x5412
    best, bestd = None, 99
    for cand in range(32):
        rem = cand
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        full = (cand << 10) | rem
        d = bin(full ^ raw).count("1")
        if d < bestd:
            bestd, best = d, cand
    ec_bits = (best >> 3) & 0b11
    mask = best & 0b111
    return FORMAT_EC.get(ec_bits, "?"), mask, bestd


def read_codewords(m, size, version, mask):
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
                bit = 1 if m[y][x] else 0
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


def strict_decode(m, version):
    """真实扫描器流程：只从格式信息得到掩码，不许暴力试。"""
    size = version * 4 + 17
    f1 = read_format_copy1(m)
    f2 = read_format_copy2(m, size)
    if f1 != f2:
        return None, f"format copies disagree: 0x{f1:04X} vs 0x{f2:04X}"
    level, mask, dist = decode_format(f1)
    if dist > 3:
        return None, f"format word too damaged (dist={dist})"
    if level == "?":
        return None, "invalid EC level bits"

    cw = read_codewords(m, size, version, mask)
    blocks, eccs, ecpb = deinterleave(cw, version, level)
    for b in range(len(blocks)):
        word = blocks[b] + eccs[b]
        low = list(reversed(word))
        for i in range(ecpb):
            if poly_eval(low, i) != 0:
                return None, f"RS syndrome alpha^{i} != 0 in block {b} (level={level} mask={mask})"

    data = []
    for b in blocks:
        data.extend(b)
    bitstr = "".join(f"{byte:08b}" for byte in data)
    if int(bitstr[0:4], 2) != 4:
        return None, f"mode != byte ({int(bitstr[0:4],2)})"
    ccb = 8 if version <= 9 else 16
    length = int(bitstr[4:4 + ccb], 2)
    if length <= 0 or length > 300:
        return None, f"bad length {length}"
    pb = bitstr[4 + ccb:4 + ccb + length * 8]
    if len(pb) < length * 8:
        return None, "payload truncated"
    payload = bytes(int(pb[i:i + 8], 2) for i in range(0, len(pb), 8))
    try:
        return payload.decode("utf-8"), f"v{version} level={level} mask={mask}"
    except UnicodeDecodeError:
        return None, "payload not utf-8"


def main():
    with open("tests/qr_dump.json", encoding="utf-8") as f:
        cases = json.load(f)

    ok = True
    for c in cases:
        payload, info = strict_decode(c["matrix"], c["version"])
        if payload is None:
            print(f"  FAIL {c['name']!r}: {info}")
            ok = False
        elif payload == c["name"]:
            print(f"  OK   {c['name']!r} -> {info}")
        else:
            print(f"  FAIL {c['name']!r}: decoded {payload!r}")
            ok = False

    print()
    print("STRICT_DECODE_OK" if ok else "STRICT_DECODE_FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
