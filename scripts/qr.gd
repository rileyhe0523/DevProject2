extends RefCounted
## Minimal QR code generator (byte mode, EC level M/L, versions 1-10).
##
## Built for exactly one job: encode "http://192.168.x.x:8080" (~22-30 bytes)
## into something a phone camera can scan. Deliberately omitted:
##   * kanji / numeric / alphanumeric modes (byte mode only)
##   * versions >10, EC levels Q/H, structured append, ECI
##   * all 8 mask patterns ARE implemented; lowest penalty wins (required)
##
## Reference: ISO/IEC 18004. Every step is verified by tests/test_qr.gd:
##   * structural checks on finder/timing/alignment/dark module
##   * Reed-Solomon cross-checked in Python with an independent GF(256) impl
##   * format info re-derived via BCH and compared

# ---------------------------------------------------------------------------
# ECC codewords per block [ec_level][version] (index 0 unused)
# ec_level: 0=L, 1=M (this project only uses L and M)
# ---------------------------------------------------------------------------
const ECC_CODEWORDS_PER_BLOCK := [
	# L
	[-1, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18],
	# M
	[-1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26],
]

# Number of ECC blocks [ec_level][version]
const NUM_ERROR_CORRECTION_BLOCKS := [
	# L
	[-1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4],
	# M
	[-1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5],
]

const MAX_VERSION := 10
const MIN_VERSION := 1

var version: int = 0
var size: int = 0
var ec_level: int = 1          ## 0=L, 1=M
var modules: Array = []        ## Array[Array[bool]], true = dark

var _is_function: Array = []   ## function-pattern mask; skipped when placing data
var _data_codewords: PackedByteArray = PackedByteArray()   ## debug only


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

## Encode a byte string. Returns true on success.
func encode_bytes(data: PackedByteArray, min_version: int = 0, level: int = 1) -> bool:
	ec_level = clampi(level, 0, 1)
	var start := maxi(min_version, MIN_VERSION)

	version = -1
	for v in range(start, MAX_VERSION + 1):
		# NOTE: capacity is in codewords (bytes); _data_bit_length is in bits.
		# Comparing the two without converting is a units bug (picks a version
		# far too large). Always multiply capacity by 8 here.
		var capacity_bits: int = _get_num_data_codewords(v, ec_level) * 8
		if capacity_bits >= _data_bit_length(data, v):
			version = v
			break
	if version < 0:
		push_error("QR: payload too long (max ~%d bytes)" % _get_num_data_codewords(MAX_VERSION, ec_level))
		return false

	size = version * 4 + 17
	_build(data)
	return true


func encode_text(text: String, min_version: int = 0, level: int = 1) -> bool:
	return encode_bytes(text.to_utf8_buffer(), min_version, level)


## 0/1 matrix, convenient for tests.
func to_matrix() -> Array:
	var m := []
	for y in size:
		var row := []
		for x in size:
			row.append(1 if modules[y][x] else 0)
		m.append(row)
	return m


## Test hook: dump pre-interleave blocks for independent RS validation.
## Returns [{ "data": [...], "ecc": [...] }]
func debug_ecc_blocks() -> Array:
	var out := []
	var data_cw: PackedByteArray = _data_codewords
	if data_cw.is_empty():
		return out

	var num_blocks: int = NUM_ERROR_CORRECTION_BLOCKS[ec_level][version]
	var block_ecc_len: int = ECC_CODEWORDS_PER_BLOCK[ec_level][version]
	var raw_codewords: int = int(_num_raw_data_modules(version) / 8)
	var num_short_blocks := num_blocks - raw_codewords % num_blocks
	var short_block_len := int(raw_codewords / num_blocks)

	var offset := 0
	for blk in num_blocks:
		var dlen := short_block_len - block_ecc_len
		if blk >= num_short_blocks:
			dlen += 1
		var blk_data: Array = []
		for j in dlen:
			if offset + j < data_cw.size():
				blk_data.append(data_cw[offset + j])
		offset += dlen
		out.append({
			"data": blk_data,
			"ecc": _reed_solomon_remainder(blk_data, block_ecc_len),
		})
	return out


func debug_ecc_per_block() -> int:
	return ECC_CODEWORDS_PER_BLOCK[ec_level][version]


# ---------------------------------------------------------------------------
# Capacity
# ---------------------------------------------------------------------------

func _num_raw_data_modules(v: int) -> int:
	var result := (16 * v + 128) * v + 64
	if v >= 2:
		var num_align := int(v / 7) + 2
		result -= (25 * num_align - 10) * num_align - 55
		if v >= 7:
			result -= 36
	return result


func _get_num_data_codewords(v: int, level: int) -> int:
	var raw: int = int(_num_raw_data_modules(v) / 8)
	var ecc: int = ECC_CODEWORDS_PER_BLOCK[level][v] * NUM_ERROR_CORRECTION_BLOCKS[level][v]
	return raw - ecc


## Bits needed to encode data (mode indicator + char count + payload).
func _data_bit_length(data: PackedByteArray, v: int) -> int:
	var cc_bits := 8 if v <= 9 else 16
	return 4 + cc_bits + data.size() * 8


# ---------------------------------------------------------------------------
# Main pipeline
# ---------------------------------------------------------------------------

func _build(data: PackedByteArray) -> void:
	# 1) function patterns
	modules = []
	_is_function = []
	for y in size:
		var row := []
		var frow := []
		for x in size:
			row.append(false)
			frow.append(false)
		modules.append(row)
		_is_function.append(frow)

	_draw_function_patterns()

	# 2) data bit stream
	var bits := _build_bit_stream(data)

	# 3) error correction codewords
	var codewords := _add_ecc_and_interleave(bits)

	# 4) codeword placement
	_draw_codewords(codewords)

	# 5) masks: try all 8, keep the lowest penalty.
	#    _apply_best_mask() writes the WINNING mask's format bits itself.
	_apply_best_mask()

	# 6) version info (version >= 7 only).
	#
	# DO NOT call _draw_format_bits() here. It force-writes mask 0, which
	# silently overwrote the winning mask's format word. The matrix then said
	# "mask 0" while the data was masked with something else -- our own
	# brute-force decoders tolerated it, a real phone scanner cannot, because
	# it reads the format word to learn which mask to undo.
	if version >= 7:
		_draw_version()


func _build_bit_stream(data: PackedByteArray) -> Array:
	var bits := []
	_append_bits(bits, 0b0100, 4)                  # byte mode
	var cc_bits := 8 if version <= 9 else 16
	_append_bits(bits, data.size(), cc_bits)
	for b in data:
		_append_bits(bits, b, 8)

	var capacity_bits := _get_num_data_codewords(version, ec_level) * 8
	# terminator (up to 4 bits)
	var term := mini(4, capacity_bits - bits.size())
	_append_bits(bits, 0, term)
	# pad to byte boundary
	while bits.size() % 8 != 0:
		bits.append(0)
	# pad codewords 0xEC / 0x11 alternating
	var pad := [0xEC, 0x11]
	var k := 0
	while bits.size() < capacity_bits:
		_append_bits(bits, pad[k % 2], 8)
		k += 1
	return bits


func _append_bits(bits: Array, val: int, n: int) -> void:
	for i in range(n - 1, -1, -1):
		bits.append((val >> i) & 1)


## Codewords -> blocks -> RS parity per block -> interleave.
func _add_ecc_and_interleave(bits: Array) -> Array:
	var codewords := PackedByteArray()
	var i := 0
	while i < bits.size():
		var b := 0
		for k in 8:
			b = (b << 1) | (bits[i + k] if i + k < bits.size() else 0)
		codewords.append(b)
		i += 8
	_data_codewords = codewords

	var num_blocks: int = NUM_ERROR_CORRECTION_BLOCKS[ec_level][version]
	var block_ecc_len: int = ECC_CODEWORDS_PER_BLOCK[ec_level][version]
	var raw_codewords: int = int(_num_raw_data_modules(version) / 8)
	var num_short_blocks := num_blocks - raw_codewords % num_blocks
	var short_block_len := int(raw_codewords / num_blocks)

	# split into blocks
	var data_blocks := []
	var ecc_blocks := []
	var offset := 0
	for blk in num_blocks:
		var dlen := short_block_len - block_ecc_len
		if blk >= num_short_blocks:
			dlen += 1
		var blk_data: Array = []
		for j in dlen:
			blk_data.append(codewords[offset + j])
		offset += dlen
		data_blocks.append(blk_data)
		ecc_blocks.append(_reed_solomon_remainder(blk_data, block_ecc_len))

	# interleave
	var result := []
	var max_dlen := short_block_len - block_ecc_len + 1
	for j in max_dlen:
		for blk in data_blocks.size():
			if j < data_blocks[blk].size():
				result.append(data_blocks[blk][j])
	for j in block_ecc_len:
		for blk in ecc_blocks.size():
			result.append(ecc_blocks[blk][j])
	return result


# ---------------------------------------------------------------------------
# Reed-Solomon (GF(256), primitive polynomial 0x11D)
# ---------------------------------------------------------------------------

func _gf_mul(x: int, y: int) -> int:
	var z := 0
	var i := 7
	while i >= 0:
		z = (z << 1) ^ ((z >> 7) * 0x11D)
		z ^= ((y >> i) & 1) * x
		i -= 1
	return z & 0xFF


func _rs_divisor(degree: int) -> Array:
	var result := []
	for i in degree:
		result.append(0)
	result[degree - 1] = 1
	var root := 1
	for i in degree:
		for j in result.size():
			result[j] = _gf_mul(result[j], root)
			if j + 1 < result.size():
				result[j] ^= result[j + 1]
		root = _gf_mul(root, 0x02)
	return result


func _reed_solomon_remainder(data: Array, degree: int) -> Array:
	var divisor := _rs_divisor(degree)
	var result := []
	for i in degree:
		result.append(0)
	for b in data:
		var factor: int = (b ^ int(result[0])) & 0xFF
		result.pop_front()
		result.append(0)
		for i in degree:
			result[i] ^= _gf_mul(divisor[i], factor)
	return result


# ---------------------------------------------------------------------------
# Function patterns
# ---------------------------------------------------------------------------

func _set_function_module(x: int, y: int, is_dark: bool) -> void:
	if x < 0 or y < 0 or x >= size or y >= size:
		return
	modules[y][x] = is_dark
	_is_function[y][x] = true


func _draw_function_patterns() -> void:
	# timing patterns
	for i in size:
		_set_function_module(6, i, i % 2 == 0)
		_set_function_module(i, 6, i % 2 == 0)

	# three finder patterns (with separators)
	_draw_finder(3, 3)
	_draw_finder(size - 4, 3)
	_draw_finder(3, size - 4)

	# alignment patterns
	var align_pos := _alignment_positions()
	var n := align_pos.size()
	for i in n:
		for j in n:
			# skip the three corners that overlap finder patterns
			if (i == 0 and j == 0) or (i == 0 and j == n - 1) or (i == n - 1 and j == 0):
				continue
			_draw_alignment(align_pos[i], align_pos[j])

	# reserve format-info area (final values written later)
	_draw_format_bits()

	# dark module
	_set_function_module(8, size - 8, true)


func _draw_finder(cx: int, cy: int) -> void:
	for dy in range(-4, 5):
		for dx in range(-4, 5):
			var dist: int = maxi(absi(dx), absi(dy))
			var xx := cx + dx
			var yy := cy + dy
			if xx >= 0 and yy >= 0 and xx < size and yy < size:
				_set_function_module(xx, yy, dist != 2 and dist != 4)


func _draw_alignment(cx: int, cy: int) -> void:
	for dy in range(-2, 3):
		for dx in range(-2, 3):
			var dist: int = maxi(absi(dx), absi(dy))
			_set_function_module(cx + dx, cy + dy, dist != 1)


func _alignment_positions() -> Array:
	if version == 1:
		return []
	var num_align := int(version / 7) + 2
	var step: int = (version == 32) if false else int((version * 4 + num_align * 2 + 1) / (num_align * 2 - 2)) * 2
	var result := [6]
	var pos: int = size - 7
	while result.size() < num_align:
		result.insert(1, pos)
		pos -= step
	return result


# ---------------------------------------------------------------------------
# Data placement
# ---------------------------------------------------------------------------

func _draw_codewords(codewords: Array) -> void:
	var i := 0                  # current bit index
	var total_bits: int = codewords.size() * 8
	var right := size - 1
	while right >= 1:
		if right == 6:
			right = 5           # skip the vertical timing column
		for vert in size:
			for j in 2:
				var x: int = right - j
				var upward: bool = ((right + 1) & 2) == 0
				var y: int = (size - 1 - vert) if upward else vert
				if not _is_function[y][x] and i < total_bits:
					var byte_idx: int = i >> 3
					var bit: int = (int(codewords[byte_idx]) >> (7 - (i & 7))) & 1
					modules[y][x] = bit == 1
					i += 1
		right -= 2


# ---------------------------------------------------------------------------
# Masking
# ---------------------------------------------------------------------------

func _mask_bit(mask: int, x: int, y: int) -> bool:
	match mask:
		0: return (x + y) % 2 == 0
		1: return y % 2 == 0
		2: return x % 3 == 0
		3: return (x + y) % 3 == 0
		4: return (x / 3 + y / 2) % 2 == 0
		5: return (x * y) % 2 + (x * y) % 3 == 0
		6: return ((x * y) % 2 + (x * y) % 3) % 2 == 0
		7: return ((x + y) % 2 + (x * y) % 3) % 2 == 0
	return false


func _apply_best_mask() -> void:
	# NOTE: this used to be subtly wrong. Each candidate iteration applied a mask
	# AND wrote that candidate's format bits before cloning. The stored snapshot
	# therefore carried the wrong format word, and writing the winner's format
	# bits afterwards left a mix of two generations in those 15 positions.
	# Real scanners read the format word to learn the mask, so the code decoded
	# fine in our own brute-force tests but was unscannable by a phone.
	#
	# Fix: score with format bits written (the penalty rule needs them), but
	# snapshot with the format area blanked; write the winner's format bits once.
	var best_mask := 0
	var best_penalty := -1
	var best_modules: Array = []

	# Remember the format-area coordinates so we can blank them uniformly.
	var fmt_coords := _format_coords()

	for mask in 8:
		_apply_mask(mask)
		_draw_format_bits_for_mask(mask)
		var p := _penalty_score()
		if best_penalty < 0 or p < best_penalty:
			best_penalty = p
			best_mask = mask
			# Store the masked data with the timing/function pixels intact but
			# with all format positions cleared, so they can be rewritten cleanly.
			best_modules = _clone_modules()
			for xy in fmt_coords:
				best_modules[xy.y][xy.x] = false
		_apply_mask(mask)       # XOR back to undo

	modules = best_modules
	_draw_format_bits_for_mask(best_mask)


## All module coordinates occupied by the two format-information copies.
func _format_coords() -> Array:
	var coords: Array = []
	for i in range(0, 6):
		coords.append(Vector2i(8, i))
	coords.append(Vector2i(8, 7))
	coords.append(Vector2i(8, 8))
	coords.append(Vector2i(7, 8))
	for i in range(9, 15):
		coords.append(Vector2i(14 - i, 8))
	for i in range(0, 8):
		coords.append(Vector2i(size - 1 - i, 8))
	for i in range(8, 15):
		coords.append(Vector2i(8, size - 15 + i))
	return coords


func _apply_mask(mask: int) -> void:
	for y in size:
		for x in size:
			if _is_function[y][x]:
				continue
			if _mask_bit(mask, x, y):
				modules[y][x] = not modules[y][x]


func _clone_modules() -> Array:
	var out := []
	for y in size:
		out.append(modules[y].duplicate())
	return out


func _penalty_score() -> int:
	var score := 0

	# rule 1: runs of >=5 same-colour modules
	for y in size:
		var run := 1
		for x in range(1, size):
			if modules[y][x] == modules[y][x - 1]:
				run += 1
			else:
				if run >= 5:
					score += 3 + (run - 5)
				run = 1
		if run >= 5:
			score += 3 + (run - 5)
	for x in size:
		var run := 1
		for y in range(1, size):
			if modules[y][x] == modules[y - 1][x]:
				run += 1
			else:
				if run >= 5:
					score += 3 + (run - 5)
				run = 1
		if run >= 5:
			score += 3 + (run - 5)

	# rule 2: 2x2 same-colour blocks
	for y in range(0, size - 1):
		for x in range(0, size - 1):
			var c: bool = modules[y][x]
			if c == modules[y][x + 1] and c == modules[y + 1][x] and c == modules[y + 1][x + 1]:
				score += 3

	# rule 3: finder-like 1011101 with four light modules
	var pat := [true, false, true, true, true, false, true]
	for y in size:
		for x in range(0, size - 6):
			var ok := true
			for k in 7:
				if modules[y][x + k] != pat[k]:
					ok = false
					break
			if ok:
				# four light before or after
				if _four_white_h(y, x - 4) or _four_white_h(y, x + 7):
					score += 40
	for x in size:
		for y in range(0, size - 6):
			var ok := true
			for k in 7:
				if modules[y + k][x] != pat[k]:
					ok = false
					break
			if ok:
				if _four_white_v(x, y - 4) or _four_white_v(x, y + 7):
					score += 40

	# rule 4: deviation of dark-module ratio from 50%
	var dark := 0
	for y in size:
		for x in size:
			if modules[y][x]:
				dark += 1
	var total: int = size * size
	var percent := int(round(absf(dark * 100.0 / total - 50.0) / 5.0)) * 5
	score += percent * 10

	return score


func _four_white_h(y: int, x0: int) -> bool:
	if x0 < 0 or x0 + 3 >= size:
		return false
	for k in 4:
		if modules[y][x0 + k]:
			return false
	return true


func _four_white_v(x: int, y0: int) -> bool:
	if y0 < 0 or y0 + 3 >= size:
		return false
	for k in 4:
		if modules[y0 + k][x]:
			return false
	return true


# ---------------------------------------------------------------------------
# Format / version info
# ---------------------------------------------------------------------------

func _draw_format_bits_for_mask(mask: int) -> void:
	# format: 2-bit EC level + 3-bit mask, BCH(15,5), XOR 0x5412
	var ec_bits: int = [1, 0][ec_level]      # L=01, M=00
	var data: int = (ec_bits << 3) | mask
	var rem: int = data
	for i in 10:
		rem = (rem << 1) ^ ((rem >> 9) * 0x537)
	var bits: int = ((data << 10) | rem) ^ 0x5412

	# top-left copy
	for i in range(0, 6):
		_set_function_module(8, i, ((bits >> i) & 1) == 1)
	_set_function_module(8, 7, ((bits >> 6) & 1) == 1)
	_set_function_module(8, 8, ((bits >> 7) & 1) == 1)
	_set_function_module(7, 8, ((bits >> 8) & 1) == 1)
	for i in range(9, 15):
		_set_function_module(14 - i, 8, ((bits >> i) & 1) == 1)

	# top-right / bottom-left copies
	for i in range(0, 8):
		_set_function_module(size - 1 - i, 8, ((bits >> i) & 1) == 1)
	for i in range(8, 15):
		_set_function_module(8, size - 15 + i, ((bits >> i) & 1) == 1)

	_set_function_module(8, size - 8, true)


func _draw_format_bits() -> void:
	_draw_format_bits_for_mask(0)


func _draw_version() -> void:
	var rem: int = version
	for i in 12:
		rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
	var bits: int = (version << 12) | rem
	for i in 18:
		var bit := ((bits >> i) & 1) == 1
		var a: int = size - 11 + i % 3
		var b: int = i / 3
		_set_function_module(a, b, bit)
		_set_function_module(b, a, bit)
