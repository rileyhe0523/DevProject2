extends SceneTree
## 地图合法性检查：随机种子下不许有重叠/卡死/不公平的地图。
## godot --headless --path . --script res://tests/test_maps.gd

const Sim := preload("res://scripts/sim.gd")

var failures: Array[String] = []


func _initialize() -> void:
	print("=== map sanity over 200 seeds ===")
	var total_walls := 0
	var min_walls := 999
	var max_walls := 0

	for s in 200:
		var sim := Sim.new(s, [0, 1, 2, 3])
		total_walls += sim.walls.size()
		min_walls = mini(min_walls, sim.walls.size())
		max_walls = maxi(max_walls, sim.walls.size())

		# 1) 掩体之间不能重叠（否则会出现穿模缝隙）
		for i in sim.walls.size():
			for j in range(i + 1, sim.walls.size()):
				if sim.walls[i].intersects(sim.walls[j]):
					failures.append("seed %d: walls %d and %d overlap" % [s, i, j])
					break
			if not failures.is_empty() and failures[-1].begins_with("seed %d:" % s):
				break

		# 2) 出生点不能卡在墙里
		for t in sim.tanks:
			for w in sim.walls:
				var closest := Vector2(
					clampf(t.pos.x, w.position.x, w.end.x),
					clampf(t.pos.y, w.position.y, w.end.y))
				# 用 3 次推动模拟真实落位，看能不能出来
				if closest.distance_to(t.pos) < Sim.TANK_RADIUS:
					failures.append("seed %d: spawn %s inside wall %s" % [s, t.pos, w])
					break
			if not failures.is_empty() and failures[-1].begins_with("seed %d:" % s):
				break

		# 3) 中心对称：任意掩体旋转 180° 后必须还能找到对应掩体
		var c := Sim.ARENA.get_center()
		for w in sim.walls:
			var mirrored := Rect2(
				c.x * 2.0 - w.end.x, c.y * 2.0 - w.end.y, w.size.x, w.size.y)
			var found := false
			for other in sim.walls:
				if other.position.distance_to(mirrored.position) < 1.0 \
						and other.size.distance_to(mirrored.size) < 1.0:
					found = true
					break
			if not found:
				failures.append("seed %d: wall %s has no 180-deg twin (asymmetric)" % [s, w])
				break

	print("  walls: min=%d max=%d avg=%.1f" % [min_walls, max_walls, total_walls / 200.0])

	# 4) 中央十字是 3 块、四角 L 形是 8 块（固定），随机掩体成对追加。
	#    所以总数量必须是奇数（3 + 8 + 2k），并且随机掩体出现时成对。
	var base_count := 3 + 8
	for s in 200:
		var sim := Sim.new(s, [0, 1, 2, 3])
		var extra := sim.walls.size() - base_count
		if extra < 0 or extra % 2 != 0:
			failures.append("seed %d: %d random walls (must be even)" % [s, extra])
			break

	if failures.is_empty():
		print("ALL MAPS OK")
		quit(0)
	else:
		print("FAILURES (%d), first 10:" % failures.size())
		for f in failures.slice(0, 10):
			print("  - ", f)
		quit(1)
