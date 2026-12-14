extends Control
## 二维码显示控件：把 URL 渲染成可扫的 QR 码。
##
## 只负责画，编码交给 scripts/qr.gd。

const Qr := preload("res://scripts/qr.gd")

var _text: String = ""
var _matrix: Array = []
var _size: int = 0
var _module_px: float = 4.0

@export var quiet_zone: int = 4          ## 静区，标准要求 4 个模块
@export var fg: Color = Color.BLACK
@export var bg: Color = Color.WHITE
## 每个模块的目标像素数。屏幕对屏幕拍摄（手机拍电脑）时，
## 实测低于 8px 就很难识别 —— 5px 基本扫不出来。
@export var min_module_px: float = 8.0


## 设置要编码的内容。返回是否成功。
func set_text(text: String) -> bool:
	_text = text
	var q := Qr.new()
	if not q.encode_text(text, 1, 1):
		_matrix = []
		_size = 0
		update_minimum_size()
		queue_redraw()
		return false
	_matrix = q.to_matrix()
	_size = q.size
	update_minimum_size()
	queue_redraw()
	return true


func is_valid() -> bool:
	return _size > 0


## 最少可能需要多大（包含静区）。
## 用 min_module_px 反推，保证无论如何缩放，模块都不低于可识别阈值。
func _natural_px() -> float:
	if _size == 0:
		return 320.0
	return (_size + quiet_zone * 2) * min_module_px


func _get_minimum_size() -> Vector2:
	var d := _natural_px()
	return Vector2(d, d)


func _draw() -> void:
	if _size == 0:
		return

	var rect := get_rect().size
	# 每个模块的像素尺寸：取整，避免半像素导致扫描模糊
	var total_modules: int = _size + quiet_zone * 2
	var px: float = floor(minf(rect.x, rect.y) / float(total_modules))
	if px < 1.0:
		px = 1.0
	var draw_size := px * total_modules
	var origin := Vector2(
		floor((rect.x - draw_size) * 0.5),
		floor((rect.y - draw_size) * 0.5)
	)

	# 背景（含静区）
	draw_rect(Rect2(origin, Vector2(draw_size, draw_size)), bg)
	# 模块
	var qz := float(quiet_zone) * px
	for y in _size:
		for x in _size:
			if _matrix[y][x] == 1:
				draw_rect(Rect2(
					origin + Vector2(qz + x * px, qz + y * px),
					Vector2(px, px)
				), fg)
