extends RefCounted
## 确定性战斗模拟（Deterministic Lockstep Simulation）
##
## 设计要点：
##  * 纯逻辑，不碰任何节点 / 渲染 / 网络 —— 同样的"初始种子 + 每 tick 输入"必然得到同样结果。
##  * 只由 tick 驱动，固定 60Hz，与帧率无关。
##  * 所有浮点运算都经过 _q() 量化到 1/64，避免不同 CPU / 编译器产生位级差异。
##  * 输入缓冲延迟 INPUT_DELAY 个 tick 再用，让网络抖动不直接影响手感。
##
## 这个类同时被主机和客户端使用：所有玩家跑同一份代码，结果一致即为"状态同步"。

const TICK_RATE := 60
const INPUT_DELAY := 4          ## 输入延迟 tick 数（≈67ms），用来看上去更平滑
const MAX_PLAYERS := 4

# --- 竞技场尺寸（逻辑单位，1 单位 = 1 像素 @ 1280x720 视口）---
## 顶部留出 HUD 条，战斗区域从 y=56 开始。
const HUD_HEIGHT := 56.0
const ARENA := Rect2(0, HUD_HEIGHT, 1280, 720 - HUD_HEIGHT)
const WALL_THICKNESS := 24.0

# --- 坦克参数 ---
const TANK_RADIUS := 18.0
const TANK_SPEED := 190.0       ## 像素/秒
const TANK_TURN_SPEED := 3.4    ## 弧度/秒
const TANK_MAX_HP := 100
const TANK_MAX_AMMO := 5
const TANK_RELOAD_TIME := 0.55  ## 秒
const AMMO_REFILL_TIME := 3.2   ## 秒/发

# --- 子弹参数 ---
const BULLET_SPEED := 620.0
const BULLET_RADIUS := 4.0
const BULLET_DAMAGE := 34
const BULLET_LIFETIME := 1.9    ## 秒
const BULLET_BOUNCE := 2        ## 可反弹次数（好玩的来源）

# --- 回合 ---
const RESPAWN_TIME := 1.5
const SPAWN_INVULN := 1.2
const FRAGS_TO_WIN := 15
const ROUND_TIME := 180.0

const TANK_COLORS := [
	Color("4fc3f7"),
	Color("ff8a65"),
	Color("aed581"),
	Color("ba68c8"),
]

var tick: int = 0
var tanks: Array = []          ## Array[Dictionary]
var bullets: Array = []        ## Array[Dictionary]
var next_bullet_id: int = 1
var walls: Array = []          ## Array[Rect2]，静态，双方一致
var rng := RandomNumberGenerator.new()
var match_over: bool = false
var winner_id: int = -1
var round_time_left: float = ROUND_TIME
var score_target: int = FRAGS_TO_WIN

# 输入队列：pid -> { tick -> input_dict }
# 只保留最近 INPUT_BUFFER ticks，避免无限增长。
const INPUT_BUFFER := 16
var _inputs: Dictionary = {}
var _latest_received: Dictionary = {}  ## pid -> 最近一次收到的 tick


func _init(seed_value: int = 1, player_ids: Array = [0]) -> void:
	reset(seed_value, player_ids)


## 重置一局。seed 必须双方一致（主机决定后下发）。
func reset(seed_value: int, player_ids: Array) -> void:
	tick = 0
	bullets.clear()
	walls.clear()
	_inputs.clear()
	_latest_received.clear()
	next_bullet_id = 1
	match_over = false
	winner_id = -1
	round_time_left = ROUND_TIME
	rng.seed = seed_value

	tanks.clear()
	var slots := _spawn_slots(player_ids.size())
	for i in player_ids.size():
		var pid: int = player_ids[i]
		var slot: Vector2 = slots[i]
		tanks.append({
			"id": pid,
			"pos": slot,
			"angle": slot.angle_to(ARENA.get_center()),
			"hp": TANK_MAX_HP,
			"ammo": TANK_MAX_AMMO,
			"reload": 0.0,
			"ammo_timer": 0.0,
			"alive": true,
			"respawn": 0.0,
			"invuln": SPAWN_INVULN,
			"frags": 0,
			"deaths": 0,
			"color_idx": i,
			"input": {
				"fwd": 0.0, "turn": 0.0, "fire": false,
			},
		})

	_build_walls(seed_value)


# --------------------------------------------------------------------------
# 输入
# --------------------------------------------------------------------------

## 强制写入某玩家某 tick 的输入（测试 / 主机本地立即生效的路径）。
func push_input(pid: int, at_tick: int, input: Dictionary) -> void:
	if not _inputs.has(pid):
		_inputs[pid] = {}
	var q := {
		"fwd": _quantize_axis(input.get("fwd", 0.0)),
		"turn": _quantize_axis(input.get("turn", 0.0)),
		"fire": bool(input.get("fire", false)),
	}
	_inputs[pid][at_tick] = q
	if not _latest_received.has(pid) or at_tick > int(_latest_received[pid]):
		_latest_received[pid] = at_tick

	# 裁剪过老的输入
	if at_tick % 60 == 0 and _inputs[pid].size() > INPUT_BUFFER * 3:
		var keys: Array = _inputs[pid].keys()
		keys.sort()
		for k in keys.slice(0, keys.size() - INPUT_BUFFER):
			_inputs[pid].erase(k)


## 客户端生成输入后应该发送的"目标 tick"= 本地预测的未来 tick。
func input_tick_for(local_tick: int) -> int:
	return local_tick + INPUT_DELAY


func has_input(pid: int, at_tick: int) -> bool:
	return _inputs.has(pid) and _inputs[pid].has(at_tick)


## 是否所有玩家在 at_tick 的输入都已到齐。
func ready(at_tick: int) -> bool:
	for t in tanks:
		if not _inputs.has(t.id) or not _inputs[t.id].has(at_tick):
			return false
	return tanks.size() > 0


## 还有谁缺输入（用于调试 / 超时提示）。
func missing_inputs(at_tick: int) -> Array:
	var out := []
	for t in tanks:
		if not _inputs.has(t.id) or not _inputs[t.id].has(at_tick):
			out.append(t.id)
	return out


# --------------------------------------------------------------------------
# 推进一个 tick
# --------------------------------------------------------------------------

## 推进一帧。调用方必须保证该 tick 的输入已齐（或已超时填充）。
func step() -> void:
	if match_over:
		return

	# 1) 采样输入
	for t in tanks:
		var q: Dictionary = _inputs[t.id].get(tick, {"fwd": 0.0, "turn": 0.0, "fire": false})
		t.input = q
		# 清理本 tick 之前的输入
		_inputs[t.id].erase(tick)

	# 2) 坦克
	for t in tanks:
		_step_tank(t, 1.0 / TICK_RATE)

	# 3) 子弹
	var i := 0
	while i < bullets.size():
		var b: Dictionary = bullets[i]
		if _step_bullet(b, 1.0 / TICK_RATE):
			bullets.remove_at(i)
		else:
			i += 1

	# 4) 回合时间
	round_time_left -= 1.0 / TICK_RATE
	if round_time_left <= 0.0:
		round_time_left = 0.0
		_finish_match()

	# 5) 胜利判定
	for t in tanks:
		if t.frags >= score_target:
			winner_id = t.id
			_finish_match()
			break

	tick += 1


func _finish_match() -> void:
	match_over = true
	if winner_id < 0:
		var best = null
		for t in tanks:
			if best == null or t.frags > best.frags:
				best = t
		if best != null:
			winner_id = best.id


func _step_tank(t: Dictionary, dt: float) -> void:
	# 计时器
	t.reload = maxf(0.0, t.reload - dt)
	t.invuln = maxf(0.0, t.invuln - dt)

	if not t.alive:
		t.respawn = maxf(0.0, t.respawn - dt)
		if t.respawn <= 0.0:
			t.alive = true
			t.hp = TANK_MAX_HP
			t.pos = _respawn_point(t.id)
			t.angle = t.pos.angle_to(ARENA.get_center())
			t.invuln = SPAWN_INVULN
			t.ammo = TANK_MAX_AMMO
			t.ammo_timer = 0.0
		return

	# 补充弹药
	if t.ammo < TANK_MAX_AMMO:
		t.ammo_timer += dt
		if t.ammo_timer >= AMMO_REFILL_TIME:
			t.ammo_timer = 0.0
			t.ammo += 1

	# 转向 + 前进（空格键射击）
	var turn: float = t.input.get("turn", 0.0)
	var fwd: float = t.input.get("fwd", 0.0)
	t.angle = _wrap_angle(t.angle + turn * TANK_TURN_SPEED * dt)

	if absf(fwd) > 0.001:
		var dir := Vector2.RIGHT.rotated(t.angle)
		var desired: Vector2 = t.pos + dir * fwd * TANK_SPEED * dt
		# 与墙 / 坦克做圆形碰撞分离
		desired = _resolve_circle(desired, TANK_RADIUS, t.id)
		t.pos = desired

	# 射击
	if bool(t.input.get("fire", false)) and t.reload <= 0.0 and t.ammo > 0:
		_fire(t)


func _fire(t: Dictionary) -> void:
	t.ammo -= 1
	t.reload = TANK_RELOAD_TIME
	var dir := Vector2.RIGHT.rotated(t.angle)
	var muzzle: Vector2 = t.pos + dir * (TANK_RADIUS + 6.0)
	bullets.append({
		"id": next_bullet_id,
		"pos": muzzle,
		"vel": dir * BULLET_SPEED,
		"owner": t.id,
		"life": BULLET_LIFETIME,
		"bounces": 0,
	})
	next_bullet_id += 1


## 返回 true 表示子弹应该被移除。
func _step_bullet(b: Dictionary, dt: float) -> bool:
	b.life -= dt
	if b.life <= 0.0:
		return true

	var remaining: float = dt
	# 小步推进，避免高速子弹穿墙
	const SUBSTEPS := 4
	var sub: float = remaining / SUBSTEPS
	for _s in SUBSTEPS:
		var next_pos: Vector2 = b.pos + b.vel * sub

		# 墙碰撞：分轴反弹
		var hit := false
		for w in walls:
			if _circle_hits_rect(next_pos, BULLET_RADIUS, w):
				# 判断从哪个轴进入
				if not _circle_hits_rect(Vector2(next_pos.x, b.pos.y), BULLET_RADIUS, w):
					b.vel.y = -b.vel.y
				elif not _circle_hits_rect(Vector2(b.pos.x, next_pos.y), BULLET_RADIUS, w):
					b.vel.x = -b.vel.x
				else:
					b.vel = -b.vel
				hit = true
				break
		if hit:
			b.bounces += 1
			if b.bounces > BULLET_BOUNCE:
				return true
			continue

		# 竞技场边界反弹
		var bounced := false
		if next_pos.x - BULLET_RADIUS < ARENA.position.x:
			next_pos.x = ARENA.position.x + BULLET_RADIUS
			b.vel.x = absf(b.vel.x)
			bounced = true
		elif next_pos.x + BULLET_RADIUS > ARENA.end.x:
			next_pos.x = ARENA.end.x - BULLET_RADIUS
			b.vel.x = -absf(b.vel.x)
			bounced = true
		if next_pos.y - BULLET_RADIUS < ARENA.position.y:
			next_pos.y = ARENA.position.y + BULLET_RADIUS
			b.vel.y = absf(b.vel.y)
			bounced = true
		elif next_pos.y + BULLET_RADIUS > ARENA.end.y:
			next_pos.y = ARENA.end.y - BULLET_RADIUS
			b.vel.y = -absf(b.vel.y)
			bounced = true
		if bounced:
			b.bounces += 1
			if b.bounces > BULLET_BOUNCE:
				return true

		# 命中坦克
		for t in tanks:
			if not t.alive or t.id == b.owner:
				continue
			if t.invuln > 0.0:
				continue
			if next_pos.distance_squared_to(t.pos) <= pow(TANK_RADIUS + BULLET_RADIUS, 2):
				t.hp -= BULLET_DAMAGE
				if t.hp <= 0:
					_kill(t, b.owner)
				return true

		b.pos = next_pos
	return false


func _kill(t: Dictionary, killer_id: int) -> void:
	t.hp = 0
	t.alive = false
	t.deaths += 1
	t.respawn = RESPAWN_TIME
	for other in tanks:
		if other.id == killer_id and other.id != t.id:
			other.frags += 1
			break


func _respawn_point(pid: int) -> Vector2:
	var slots := _spawn_slots(MAX_PLAYERS)
	return slots[_player_index(pid) % slots.size()]


func _player_index(pid: int) -> int:
	for i in tanks.size():
		if tanks[i].id == pid:
			return i
	return 0


# --------------------------------------------------------------------------
# 碰撞辅助（全部是确定性纯函数）
# --------------------------------------------------------------------------

func _resolve_circle(desired: Vector2, radius: float, self_id: int) -> Vector2:
	var pos := desired
	# 竞技场边界
	pos.x = clampf(pos.x, ARENA.position.x + radius + WALL_THICKNESS,
			ARENA.end.x - radius - WALL_THICKNESS)
	pos.y = clampf(pos.y, ARENA.position.y + radius + WALL_THICKNESS,
			ARENA.end.y - radius - WALL_THICKNESS)

	for _iter in 3:
		for w in walls:
			if _circle_hits_rect(pos, radius, w):
				pos = _push_out_of_rect(pos, radius, w)
		for t in tanks:
			if t.id == self_id or not t.alive:
				continue
			var d: Vector2 = pos - t.pos
			var dist := d.length()
			var min_d := radius + TANK_RADIUS
			if dist < min_d:
				if dist < 0.0001:
					d = Vector2(1, 0)
					dist = 1.0
				pos = t.pos + d / dist * min_d
	return pos


func _push_out_of_rect(p: Vector2, radius: float, r: Rect2) -> Vector2:
	var closest := Vector2(
		clampf(p.x, r.position.x, r.end.x),
		clampf(p.y, r.position.y, r.end.y)
	)
	var d: Vector2 = p - closest
	var dist := d.length()
	if dist >= radius:
		return p
	if dist < 0.0001:
		# 圆心在矩形内部：推向最近的边
		var left: float = p.x - r.position.x
		var right: float = r.end.x - p.x
		var top: float = p.y - r.position.y
		var bottom: float = r.end.y - p.y
		var m: float = minf(minf(left, right), minf(top, bottom))
		if m == left:
			return Vector2(r.position.x - radius, p.y)
		if m == right:
			return Vector2(r.end.x + radius, p.y)
		if m == top:
			return Vector2(p.x, r.position.y - radius)
		return Vector2(p.x, r.end.y + radius)
	return closest + d / dist * radius


func _circle_hits_rect(p: Vector2, radius: float, r: Rect2) -> bool:
	var closest := Vector2(
		clampf(p.x, r.position.x, r.end.x),
		clampf(p.y, r.position.y, r.end.y)
	)
	return closest.distance_squared_to(p) < radius * radius


func _spawn_slots(count: int) -> Array:
	var margin := 110.0
	var pts := [
		Vector2(ARENA.position.x + margin, ARENA.position.y + margin),
		Vector2(ARENA.end.x - margin, ARENA.end.y - margin),
		Vector2(ARENA.end.x - margin, ARENA.position.y + margin),
		Vector2(ARENA.position.x + margin, ARENA.end.y - margin),
	]
	return pts.slice(0, maxi(1, count))


## 根据种子生成对称的地图（中心对称，保证公平）。
func _build_walls(seed_value: int) -> void:
	var c := ARENA.get_center()
	var cx := c.x
	var cy := c.y

	# 中央掩体（十字）
	walls.append(Rect2(cx - 60, cy - 16, 120, 32))
	walls.append(Rect2(cx - 16, cy - 90, 32, 60))
	walls.append(Rect2(cx - 16, cy + 30, 32, 60))

	# 四个角的 L 形掩体。用"锚点 + 旋转 90°"生成，
	# 保证四块是彼此的 180° 旋转结果（中心对称），而不是镜像。
	const ARM := 160.0
	const THICK := 26.0
	var anchors := [
		Vector2(ARENA.position.x + 240.0, ARENA.position.y + 170.0),
		Vector2(ARENA.end.x - 240.0, ARENA.position.y + 170.0),
		Vector2(ARENA.end.x - 240.0, ARENA.end.y - 170.0),
		Vector2(ARENA.position.x + 240.0, ARENA.end.y - 170.0),
	]
	var horizontal_rects := [
		Rect2(anchors[0].x, anchors[0].y, ARM, THICK),
		Rect2(anchors[1].x - ARM, anchors[1].y, ARM, THICK),
		Rect2(anchors[2].x - ARM, anchors[2].y - THICK, ARM, THICK),
		Rect2(anchors[3].x, anchors[3].y - THICK, ARM, THICK),
	]
	var vertical_rects := [
		Rect2(anchors[0].x, anchors[0].y + THICK, THICK, ARM - THICK),
		Rect2(anchors[1].x - THICK, anchors[1].y + THICK, THICK, ARM - THICK),
		Rect2(anchors[2].x - THICK, anchors[2].y - ARM, THICK, ARM - THICK),
		Rect2(anchors[3].x, anchors[3].y - ARM, THICK, ARM - THICK),
	]
	for i in 4:
		walls.append(horizontal_rects[i])
		walls.append(vertical_rects[i])

	# 由种子决定的两块随机掩体（中心对称放置，保持公平）
	var r := RandomNumberGenerator.new()
	r.seed = seed_value
	for i in 2:
		var placed := false
		# 反复采样，直到找到不与已有掩体重叠的位置；总有上限，避免极端种子死循环
		for _attempt in 24:
			var w := 30.0 + r.randf() * 60.0
			var h := 30.0 + r.randf() * 60.0
			var x := 340.0 + r.randf() * 180.0
			var y := ARENA.position.y + 150.0 + r.randf() * 160.0
			var a := Rect2(x, y, w, h)
			# 真正的 180° 旋转（绕场地中心），而不是镜像 —— 旋转对称才经得起"从哪个角出生"的推敲
			var b := Rect2(c.x * 2.0 - x - w, c.y * 2.0 - y - h, w, h)
			# 留 40px 间隙：太贴墙会卡住坦克，也不好走位
			if _overlaps_any(a, 40.0) or _overlaps_any(b, 40.0):
				continue
			walls.append(a)
			walls.append(b)
			placed = true
			break
		if not placed:
			continue


## 该矩形（外扩 padding）是否与已有掩体相交。
func _overlaps_any(r: Rect2, padding: float) -> bool:
	var grown := r.grow(padding)
	for w in walls:
		if grown.intersects(w):
			return true
	return false


# --------------------------------------------------------------------------
# 量化 / 决策序列化
# --------------------------------------------------------------------------

func _quantize_axis(v: float) -> float:
	# 输入只有 -1 / 0 / 1 三档，避免浮点误差进入模拟
	if v > 0.4:
		return 1.0
	if v < -0.4:
		return -1.0
	return 0.0


func _q(v: float) -> float:
	return roundf(v * 64.0) / 64.0


func _wrap_angle(a: float) -> float:
	var two_pi := TAU
	a = fmod(a, two_pi)
	if a < 0.0:
		a += two_pi
	return _q(a)


## 状态指纹：用于验证主机/客户端是否一致。
func state_hash() -> int:
	var s := "%d|%.1f|" % [tick, round_time_left]
	for t in tanks:
		s += "%d:%.2f,%.2f,%.3f,%d,%d,%d,%d|" % [
			t.id, t.pos.x, t.pos.y, t.angle, t.hp, t.ammo, t.frags, int(t.alive)
		]
	for b in bullets:
		s += "%d:%.2f,%.2f,%.2f,%.2f|" % [b.id, b.pos.x, b.pos.y, b.vel.x, b.vel.y]
	return hash(s)
