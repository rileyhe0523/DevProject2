extends SceneTree
## 无头自测：确定性 + 基础物理正确性。
## 运行：godot --headless --path . --script res://tests/test_sim.gd

const Sim := preload("res://scripts/sim.gd")

var failures: Array[String] = []


func _initialize() -> void:
	print("=== sim determinism tests ===")
	test_same_inputs_same_hash()
	test_two_instances_lockstep()
	test_bullet_bounces_inside_arena()
	test_kill_awards_frag()
	test_spawn_positions_symmetric()

	if failures.is_empty():
		print("ALL TESTS PASSED")
		quit(0)
	else:
		print("FAILURES (%d):" % failures.size())
		for f in failures:
			print("  - ", f)
		quit(1)


func _expect(cond: bool, msg: String) -> void:
	if not cond:
		failures.append(msg)
		print("  FAIL: ", msg)


## 用同一份脚本化输入跑两条模拟，必须得到完全相同的哈希序列。
func _scripted_inputs(total_ticks: int) -> Dictionary:
	# pid -> tick -> input
	var plan := {}
	for pid in [0, 1]:
		plan[pid] = {}
		for t in total_ticks:
			var fwd := 1.0
			var turn := 0.0
			if (t / 37 + pid) % 3 == 0:
				turn = 1.0
			elif (t / 53 + pid) % 4 == 0:
				turn = -1.0
			if t % 45 == 0:
				fwd = -1.0
			plan[pid][t] = {
				"fwd": fwd, "turn": turn, "fire": (t + pid * 7) % 23 == 0
			}
	return plan


func test_same_inputs_same_hash() -> void:
	var plan := _scripted_inputs(400)
	var a := Sim.new(12345, [0, 1])
	var b := Sim.new(12345, [0, 1])
	var hashes_a := []
	var hashes_b := []
	for t in 400:
		for pid in [0, 1]:
			a.push_input(pid, t, plan[pid][t])
			b.push_input(pid, t, plan[pid][t])
		_expect(a.ready(t) and b.ready(t), "inputs ready at tick %d" % t)
		a.step()
		b.step()
		if t % 20 == 0:
			hashes_a.append(a.state_hash())
			hashes_b.append(b.state_hash())
	_expect(hashes_a == hashes_b, "same inputs -> same hashes (%d samples)" % hashes_a.size())
	print("  hashes sampled: ", hashes_a.size(), " final=", a.state_hash())


## 模拟真实联机：两个实例互相"发"输入，用不同顺序 push，结果仍一致。
func test_two_instances_lockstep() -> void:
	var plan := _scripted_inputs(300)
	var host := Sim.new(777, [0, 1, 2])
	var client := Sim.new(777, [0, 1, 2])
	var ok := true
	for t in 300:
		# 主机先收到自己的，再收到客户端的；客户端反过来 —— 顺序不应影响结果
		for pid in [0, 1, 2]:
			host.push_input(pid, t, plan[pid] if plan.has(pid) else {"fwd": 0.0, "turn": 0.0, "fire": false})
		for pid in [2, 1, 0]:
			client.push_input(pid, t, plan[pid] if plan.has(pid) else {"fwd": 0.0, "turn": 0.0, "fire": false})
		host.step()
		client.step()
		if host.state_hash() != client.state_hash():
			ok = false
			failures.append("lockstep diverged at tick %d" % t)
			break
	_expect(ok, "three-player lockstep stays identical for 300 ticks")
	print("  final hash=", host.state_hash(), " bullets=", host.bullets.size())


func test_bullet_bounces_inside_arena() -> void:
	var s := Sim.new(5, [0])
	# 只留一个坦克，长时间朝墙开火，子弹必须始终留在场地内
	for t in 900:
		s.push_input(0, t, {"fwd": 0.0, "turn": 0.35, "fire": true})
		s.step()
		for b in s.bullets:
			var p: Vector2 = b.pos
			if p.x < -1 or p.y < -1 or p.x > Sim.ARENA.size.x + 1 or p.y > Sim.ARENA.size.y + 1:
				failures.append("bullet escaped arena at %s" % p)
				return
	print("  bullets still tracked=", s.bullets.size(), " arena OK")


func test_kill_awards_frag() -> void:
	var s := Sim.new(9, [0, 1])
	s.walls.clear()   # 只验证击杀逻辑，排除掩体挡枪的干扰
	# 把 1 号挪到 0 号正前方，让 0 号直接命中
	var t0: Dictionary = s.tanks[0]
	var t1: Dictionary = s.tanks[1]
	t0.pos = Vector2(400, 360)
	t0.angle = 0.0
	t1.pos = Vector2(520, 360)
	t1.invuln = 0.0
	var before: int = t0.frags
	for t in 400:
		# 持续按住开火，直到目标被击毁（有 0.55s 装填间隔）
		s.push_input(0, t, {"fwd": 0.0, "turn": 0.0, "fire": true})
		s.push_input(1, t, {"fwd": 0.0, "turn": 0.0, "fire": false})
		s.step()
		if not s.tanks[1].alive:
			break
	_expect(not s.tanks[1].alive, "target died from 3 hits")
	_expect(s.tanks[0].frags > before, "killer got a frag (was %d, now %d)" % [before, s.tanks[0].frags])
	print("  hp after=", s.tanks[1].hp, " frags=", s.tanks[0].frags)


func test_spawn_positions_symmetric() -> void:
	var s := Sim.new(1, [0, 1, 2, 3])
	var c: Vector2 = Sim.ARENA.get_center()
	_expect(is_equal_approx(s.tanks[0].pos.x + s.tanks[1].pos.x, c.x * 2.0),
			"spawns 0/1 mirror in x")
	_expect(is_equal_approx(s.tanks[0].pos.y + s.tanks[1].pos.y, c.y * 2.0),
			"spawns 0/1 mirror in y")
	print("  spawns=", s.tanks.map(func(t): return t.pos))
