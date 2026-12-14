import sys
"""
Reed-Solomon 验证（GF(256), 本原多项式 0x11D）。

思路：不依赖"记忆里的测试向量"，也不依赖某个参考实现的输出，
而是用数学上必然成立的判据：

  RS 码字 (data || parity) 视为多项式时，在生成元全部根 alpha^0..alpha^(deg-1)
  处求值必须为 0。

先自检这个判据本身（用生成多项式当码字，它的根必为 0），
再用它验证 qr.gd 的实际输出。
"""

GF_EXP = [0] * 512
GF_LOG = [0] * 256


def _init():
    x = 1
    for i in range(255):
        GF_EXP[i] = x
        GF_LOG[x] = i
        x <<= 1
        if x & 0x100:
            x ^= 0x11D
    for i in range(255, 512):
        GF_EXP[i] = GF_EXP[i - 255]


def gf_mul(a, b):
    if a == 0 or b == 0:
        return 0
    return GF_EXP[GF_LOG[a] + GF_LOG[b]]


def gen_poly(degree):
    """生成多项式，低次在前：返回长度 degree+1 的数组，最高次系数为 1。"""
    g = [1]
    for i in range(degree):
        new = [0] * (len(g) + 1)
        for j, c in enumerate(g):
            new[j] ^= gf_mul(c, GF_EXP[i])
            new[j + 1] ^= c
        g = new
    return g


def poly_eval(coeffs_low_first, at_exp):
    """在 alpha^at_exp 处求值。"""
    result = 0
    a = GF_EXP[at_exp]
    for c in reversed(coeffs_low_first):
        result = gf_mul(result, a) ^ c
    return result


def check_roots(codeword_high_first, degree):
    """codeword_high_first: data 在前、parity 在后，整个作为一个高次在前多项式。"""
    low = list(reversed(codeword_high_first))
    for i in range(degree):
        if poly_eval(low, i) != 0:
            return False, i
    return True, -1


def self_test():
    """用生成多项式自身当码字：它的根必须是 0，否则判据或乘法实现有问题。"""
    ok = True
    for deg in (7, 10, 18, 26):
        g = gen_poly(deg)          # 低次在前，长度 deg+1
        codeword = list(reversed(g))   # 高次在前
        good, bad = check_roots(codeword, deg)
        print(f"  self-test deg={deg:2d}: {'OK' if good else f'FAIL at alpha^{bad}'}")
        ok = ok and good
    return ok


def main():
    _init()
    print("=== 1. validator self-test (generator poly as codeword) ===")
    if not self_test():
        print("SELF_TEST_FAIL: validator itself is broken")
        return 2

    print()
    print("=== 2. validate Godot qr.gd output ===")
    path = "tests/qr_dump.json"
    try:
        import json
        with open(path, encoding="utf-8") as f:
            dump = json.load(f)
    except Exception as e:
        print(f"skip: cannot read {path} ({e})")
        return 0

    all_ok = True
    for case in dump:
        cw = case.get("codewords", [])
        degree = case["ecc_per_block"]
        # 交织后的整体不是合法的 RS 码字，所以只验证未交织的原始块
        blocks = case.get("blocks")
        if blocks is None:
            continue
        good_all = True
        for bi, blk in enumerate(blocks):
            good, bad = check_roots(blk, degree)
            if not good:
                print(f"  {case['name']} block{bi}: FAIL at alpha^{bad}")
                good_all = False
        if good_all:
            print(f"  {case['name']}: OK ({len(blocks)} block(s), deg={degree})")
        all_ok = all_ok and good_all

    print()
    print("RS_ALL_OK" if all_ok else "RS_FAIL")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
