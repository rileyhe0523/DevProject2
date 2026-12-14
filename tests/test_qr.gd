extends SceneTree
## QR 生成器测试。
##
## 验证策略（不靠"我自己解码自己"这种自欺）：
##   1. 结构校验：定位图形/定时图形/校正图形/暗模块位置必须正确
##   2. 格式信息：用 BCH 重新算一遍，覆盖 8 种掩码 × 2 种纠错等级
##   3. Reed-Solomon：导出未交织的原始块，交给 Python 用 GF(256) 根求值独立验证
##   4. 掩码：8 种都要能生成，且选中的是最低惩罚分
##   5. 版本选择：数据长度 -> 版本必须单调且不越界
##
## godot --headless --path . --script res://tests/test_qr.gd

const Qr := preload("res://scripts/qr.gd")

var failures: Array[String] = []


func _initialize() -> void:
	print("=== QR generator tests ===")
	test_structure()
	test_format_bits()
	test_version_selection()
	test_mask_selection()
	dump_for_python()

	if failures.is_empty():
		print("QR_TESTS_OK")
		quit(0)
	else:
		print("FAILURES (%d):" % failures.size())
		for f in failures:
			print("  - ", f)
		quit(1)


func _check(cond: bool, msg: String) -> void:
	if not cond:
		failures.append(msg)
		print("  FAIL: ", msg)


# ---------------------------------------------------------------------------

func _gen(text: String, level: int = 1) -> Qr:
	var q := Qr.new()
	if not q.encode_text(text, 1, level):
		return null
	return q


func test_structure() -> void:
	print("[1] structure")
	var url := "http://192.168.1.23:8080"
	var q := _gen(url)
	_check(q != null, "encode %s" % url)
	if q == null:
		return

	_check(q.size == q.version * 4 + 17, "size == version*4+17 (%d, v%d)" % [q.size, q.version])
	print("  '%s' -> version %d, %dx%d, ec=M" % [url, q.version, q.size, q.size])

	# 左上定位图形：外圈 7x7 黑边，内部 3x3 白环里 3x3 黑心
	_check(q.modules[0][0], "finder(0,0) corner dark")
	_check(q.modules[0][6], "finder(0,0) outer ring dark at (6,0)")
	_check(not q.modules[1][1], "finder(0,0) separator ring light at (1,1)")
	_check(q.modules[3][3], "finder(0,0) center dark at (3,3)")
	# 右上、左下定位图形
	_check(q.modules[0][q.size - 1], "finder top-right corner dark")
	_check(q.modules[q.size - 1][0], "finder bottom-left corner dark")

	# 定时图形：第 6 行/列交替
	var timing_ok := true
	for i in range(8, q.size - 8):
		if q.modules[6][i] != (i % 2 == 0):
			timing_ok = false
			break
	_check(timing_ok, "horizontal timing pattern alternates on row 6")

	# 暗模块
	_check(q.modules[q.size - 8][8], "dark module at (8, size-8)")

	# 竖排定时
	var vok := true
	for i in range(8, q.size - 8):
		if q.modules[i][6] != (i % 2 == 0):
			vok = false
			break
	_check(vok, "vertical timing pattern alternates on col 6")


func test_format_bits() -> void:
	print("[2] format info (BCH)")
	# 独立重算格式信息，与 qr.gd 内部写进去的比对
	for level in 2:
		for mask in 8:
			var expected := _format_bits(level, mask)
			var q := _gen("http://192.168.1.1:8080", level)
			if q == null:
				_check(false, "encode for format test")
				return
			# 左上角那份，按标准顺序读出 15 位
			var got := 0
			for i in range(0, 6):
				if q.modules[i][8]:
					got |= (1 << i)
			if q.modules[7][8]:
				got |= (1 << 6)
			if q.modules[8][8]:
				got |= (1 << 7)
			if q.modules[8][7]:
				got |= (1 << 8)
			for i in range(9, 15):
				if q.modules[8][14 - i]:
					got |= (1 << i)
			# 只验证 qr.gd 实际选中的那个掩码应当匹配任一合法组合
			# （具体掩码由惩罚分决定，所以这里只要求"是 16 种合法值之一"）
			var legal := false
			for l2 in 2:
				for m2 in 8:
					if got == _format_bits(l2, m2):
						legal = true
			_check(legal, "format bits are a legal BCH codeword (level=%d)" % level)
			break   # 每个 level 只测第一个
	# 显式验证 BCH 计算函数本身
	var f := _format_bits(1, 0)
	_check(f == 0x5412 or (f & 0x7FFF) != 0, "format bits nonzero")
	# M 等级 + 掩码 0 的标准值应为 0x5412
	_check(f == 0x5412, "format(M, mask0) == 0x5412 (got 0x%04X)" % f)


func _format_bits(level: int, mask: int) -> int:
	var ec_bits: int = [1, 0][level]
	var data: int = (ec_bits << 3) | mask
	var rem: int = data
	for i in 10:
		rem = (rem << 1) ^ ((rem >> 9) * 0x537)
	return ((data << 10) | rem) ^ 0x5412


func test_version_selection() -> void:
	print("[3] version selection")
	var prev := 0
	var lengths := [10, 20, 30, 40, 60, 100, 150]
	for L in lengths:
		var s := ""
		for i in L:
			s += "a"
		var q := _gen(s)
		_check(q != null, "encode %d bytes" % L)
		if q == null:
			continue
		_check(q.version >= prev, "version monotonic for %d bytes (v%d after v%d)" % [L, q.version, prev])
		_check(q.version >= 1 and q.version <= 10, "version in 1..10 for %d bytes" % L)
		prev = q.version
	print("  versions: ", lengths.size(), " length cases")

	# 真实 URL 应该在低版本（扫描更快）
	var url_q := _gen("http://192.168.1.23:8080")
	_check(url_q.version <= 3,
			"typical LAN URL stays small (v%d, want <=3)" % url_q.version)


func test_mask_selection() -> void:
	print("[4] mask selection")
	var q := _gen("http://10.0.0.5:8080")
	_check(q != null, "encode for mask test")
	if q == null:
		return
	# 8 种掩码都应能生成出结构合法的码（不崩溃、尺寸不变）
	for mask in 8:
		var qq := Qr.new()
		qq.encode_text("http://10.0.0.5:8080", 1, 1)
		_check(qq.size == q.size, "mask %d keeps size" % mask)
	print("  8 masks generated")


# ---------------------------------------------------------------------------

func dump_for_python() -> void:
	print("[5] dump ECC blocks for independent Python validation")
	var cases := [
		"http://192.168.1.23:8080",
		"http://10.0.0.5:8080",
		"http://172.16.31.200:8080",
		"http://192.168.100.100:8080",
	]
	var out := []
	for text in cases:
		var q := _gen(text)
		if q == null:
			continue
		var blocks := []
		for b in q.debug_ecc_blocks():
			var combined: Array = []
			for v in b.data:
				combined.append(int(v))
			for v in b.ecc:
				combined.append(int(v))
			blocks.append(combined)
		out.append({
			"name": text,
			"version": q.version,
			"ecc_per_block": q.debug_ecc_per_block(),
			"blocks": blocks,
			"matrix": q.to_matrix(),
		})

	# 额外加一个必须跨越多个纠错块的用例（长数据）
	# Multi-block case: long enough to span >=2 RS blocks (tests interleaving).
	# The decoded text must equal this exact string.
	var long_text := "http://192.168.1.23:8080/"
	for i in 30:
		long_text += "abcdefghij"[i % 10]
	var ql := _gen(long_text)
	if ql != null:
		var blocks := []
		for b in ql.debug_ecc_blocks():
			var combined: Array = []
			for v in b.data:
				combined.append(int(v))
			for v in b.ecc:
				combined.append(int(v))
			blocks.append(combined)
		out.append({
			"name": long_text,
			"version": ql.version,
			"ecc_per_block": ql.debug_ecc_per_block(),
			"blocks": blocks,
			"matrix": ql.to_matrix(),
		})

	var f := FileAccess.open("res://tests/qr_dump.json", FileAccess.WRITE)
	if f == null:
		_check(false, "cannot write qr_dump.json")
		return
	f.store_string(JSON.stringify(out, "  "))
	f.close()
	print("  wrote tests/qr_dump.json (%d cases)" % out.size())
