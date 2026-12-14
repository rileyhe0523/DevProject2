extends Node2D
## 竞技场渲染：只读取 sim 的状态来画，绝不修改它。
## 这样"联机一致性"只需要保证 sim 一致，渲染层随便改都不会破坏同步。

const Sim := preload("res://scripts/sim.gd")

var sim: Sim = null
var local_id: int = 0
var show_debug: bool = true

# 平滑显示：渲染位置向逻辑位置插值，60 逻辑 Hz 在 144Hz 屏幕上也不会抖
var _visual_pos: Dictionary = {}   ## pid -> Vector2
var _visual_angle: Dictionary = {}
var _shake: float = 0.0
var _flash: Dictionary = {}        ## pid -> 剩余命中闪烁时间
var _font: Font
var _last_hp: Dictionary = {}


func _ready() -> void:
	_font = ThemeDB.fallback_font


func bind(s: Sim, lid: int) -> void:
	sim = s
	local_id = lid
	_visual_pos.clear()
	_visual_angle.clear()
	_last_hp.clear()
	_flash.clear()


func _process(delta: float) -> void:
	if sim == null:
		return
	# 视觉插值
	for t in sim.tanks:
		var pid: int = t.id
		if not _visual_pos.has(pid):
			_visual_pos[pid] = t.pos
			_visual_angle[pid] = t.angle
		var k: float = 1.0 - exp(-18.0 * delta)
		_visual_pos[pid] = (_visual_pos[pid] as Vector2).lerp(t.pos, k)
		_visual_angle[pid] = lerp_angle(_visual_angle[pid], t.angle, k)

		# 掉血闪烁
		var prev: int = _last_hp.get(pid, t.hp)
		if t.hp < prev:
			_flash[pid] = 0.25
		_last_hp[pid] = t.hp

	for pid in _flash.keys():
		_flash[pid] = maxf(0.0, _flash[pid] - delta)

	_shake = maxf(0.0, _shake - delta * 3.0)
	queue_redraw()


func _draw() -> void:
	if sim == null:
		return
	var offset := Vector2.ZERO
	if _shake > 0.0:
		offset = Vector2(randf_range(-1, 1), randf_range(-1, 1)) * _shake * 8.0
	draw_set_transform(offset)

	var arena: Rect2 = Sim.ARENA
	var c := Sim.ARENA.get_center()

	# 顶部 HUD 底条
	draw_rect(Rect2(0, 0, arena.size.x, Sim.HUD_HEIGHT), Color("0b0e14"))
	draw_line(Vector2(0, Sim.HUD_HEIGHT), Vector2(arena.size.x, Sim.HUD_HEIGHT),
			Color(1, 1, 1, 0.08), 1.0)

	# 地板
	draw_rect(arena, Color("141820"))
	# 网格
	var grid := Color(1, 1, 1, 0.035)
	var gx := arena.position.x
	while gx < arena.end.x:
		draw_line(Vector2(gx, arena.position.y), Vector2(gx, arena.end.y), grid, 1.0)
		gx += 64
	var gy := arena.position.y
	while gy < arena.end.y:
		draw_line(Vector2(arena.position.x, gy), Vector2(arena.end.x, gy), grid, 1.0)
		gy += 64

	# 中心圈
	draw_arc(c, 90.0, 0, TAU, 64, Color(1, 1, 1, 0.06), 2.0)

	# 场地边框
	draw_rect(arena, Color(1, 1, 1, 0.1), false, 2.0)

	# 墙
	for w in sim.walls:
		var r: Rect2 = w
		draw_rect(r, Color("2b3342"))
		draw_rect(r, Color("46536b"), false, 2.0)

	# 子弹（带拖尾）
	for b in sim.bullets:
		var bp: Vector2 = b.pos
		var vel: Vector2 = b.vel
		var dir: Vector2 = vel.normalized()
		var owner_color: Color = Sim.TANK_COLORS[_color_idx(sim, b.owner)]
		draw_line(bp - dir * 16.0, bp, Color(owner_color, 0.35), 3.0)
		draw_circle(bp, Sim.BULLET_RADIUS + 1.5, Color(owner_color, 0.4))
		draw_circle(bp, Sim.BULLET_RADIUS, Color("fff8e1"))

	# 坦克
	for t in sim.tanks:
		_draw_tank(t, offset)

	# 顶部信息
	_draw_hud()
	draw_set_transform(Vector2.ZERO)


func _color_idx(s: Sim, pid: int) -> int:
	for t in s.tanks:
		if t.id == pid:
			return t.color_idx
	return 0


func _draw_tank(t: Dictionary, offset: Vector2) -> void:
	var pid: int = t.id
	var color: Color = Sim.TANK_COLORS[t.color_idx % Sim.TANK_COLORS.size()]
	var pos: Vector2 = _visual_pos.get(pid, t.pos) + offset
	var ang: float = _visual_angle.get(pid, t.angle)

	if not t.alive:
		# 残骸
		draw_circle(pos, Sim.TANK_RADIUS * 0.8, Color(0, 0, 0, 0.35))
		draw_string(_font, pos + Vector2(-20, -28), "%.1fs" % t.respawn,
				HORIZONTAL_ALIGNMENT_CENTER, 40, 14, Color(1, 1, 1, 0.5))
		return

	# 炮管
	var dir := Vector2.RIGHT.rotated(ang)
	draw_line(pos, pos + dir * (Sim.TANK_RADIUS + 14.0), color.darkened(0.25), 7.0)
	draw_circle(pos + dir * (Sim.TANK_RADIUS + 14.0), 3.0, color.darkened(0.25))

	# 车体
	draw_circle(pos + Vector2(0, 3), Sim.TANK_RADIUS + 1.0, Color(0, 0, 0, 0.45))
	var body_col := color
	if _flash.get(pid, 0.0) > 0.0:
		body_col = body_col.lerp(Color.WHITE, 0.75)
	draw_circle(pos, Sim.TANK_RADIUS, body_col)
	draw_arc(pos, Sim.TANK_RADIUS, 0, TAU, 32, color.darkened(0.4), 2.5)
	# 炮塔
	draw_circle(pos, Sim.TANK_RADIUS * 0.55, color.darkened(0.15))

	# 无敌护盾
	if t.invuln > 0.0:
		draw_arc(pos, Sim.TANK_RADIUS + 6.0, 0, TAU, 32,
				Color(1, 1, 1, 0.35 + 0.25 * sin(Time.get_ticks_msec() * 0.02)), 2.0)

	# 本地玩家指示
	if pid == local_id:
		var a := Time.get_ticks_msec() * 0.004
		for i in 3:
			var p := pos + Vector2.RIGHT.rotated(a + i * TAU / 3.0) * (Sim.TANK_RADIUS + 12.0)
			draw_circle(p, 3.0, Color(1, 1, 1, 0.85))

	# 血条 + 弹药
	var bar_w := 40.0
	var hp_ratio: float = clampf(float(t.hp) / float(Sim.TANK_MAX_HP), 0.0, 1.0)
	var bar_pos := pos + Vector2(-bar_w * 0.5, -Sim.TANK_RADIUS - 14.0)
	draw_rect(Rect2(bar_pos, Vector2(bar_w, 5)), Color(0, 0, 0, 0.6))
	draw_rect(Rect2(bar_pos, Vector2(bar_w * hp_ratio, 5)),
			Color("66bb6a").lerp(Color("ef5350"), 1.0 - hp_ratio))
	for i in Sim.TANK_MAX_AMMO:
		var filled: bool = i < t.ammo
		var px := bar_pos.x + i * 8.0
		draw_rect(Rect2(Vector2(px, bar_pos.y + 8), Vector2(6, 3)),
				Color(1, 0.85, 0.3, 1.0 if filled else 0.18))


func _draw_hud() -> void:
	var arena: Rect2 = Sim.ARENA
	var entries := sim.tanks.duplicate()
	entries.sort_custom(func(a, b): return a.frags > b.frags)

	# 每个玩家一个小卡片，横排
	var x := 12.0
	var y := 8.0
	for e in entries:
		var color: Color = Sim.TANK_COLORS[e.color_idx % Sim.TANK_COLORS.size()]
		var w := 150.0
		draw_rect(Rect2(x, y, w, 40), Color(1, 1, 1, 0.05))
		draw_rect(Rect2(x, y, 4, 40), color)
		var label := "P%d" % e.id
		if e.id == local_id:
			label += " 你"
		draw_string(_font, Vector2(x + 12, y + 16), label,
				HORIZONTAL_ALIGNMENT_LEFT, -1, 13, color)
		draw_string(_font, Vector2(x + 12, y + 32), "击杀", HORIZONTAL_ALIGNMENT_LEFT,
				-1, 11, Color(1, 1, 1, 0.45))
		draw_string(_font, Vector2(x + w - 44, y + 32), "%d" % e.frags,
				HORIZONTAL_ALIGNMENT_RIGHT, 32, 22, Color.WHITE)
		x += w + 8.0

	# 剩余时间（居中）
	var t_left: float = maxf(0.0, sim.round_time_left)
	var time_str := "%d:%02d" % [int(t_left) / 60, int(t_left) % 60]
	draw_string(_font, Vector2(arena.size.x * 0.5 - 60, 36), time_str,
			HORIZONTAL_ALIGNMENT_CENTER, 120, 26, Color(1, 1, 1, 0.9))

	# 目标提示（右侧）
	draw_string(_font, Vector2(arena.size.x - 220, 30), "先到 %d 杀获胜" % sim.score_target,
			HORIZONTAL_ALIGNMENT_RIGHT, 200, 14, Color(1, 1, 1, 0.45))
	if local_id >= 0:
		for t in sim.tanks:
			if t.id == local_id:
				draw_string(_font, Vector2(arena.size.x - 220, 46),
						"弹药 %d/%d   HP %d" % [t.ammo, Sim.TANK_MAX_AMMO, t.hp],
						HORIZONTAL_ALIGNMENT_RIGHT, 200, 12, Color(1, 1, 1, 0.35))
				break


func add_shake(amount: float) -> void:
	_shake = maxf(_shake, amount)
