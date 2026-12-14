extends Node
## 端到端：真实 Main.tscn + 模拟手机接入，验证手机真的能驱动坦克。
##
## godot --headless --path . --script res://tests/phone_e2e_main.gd


var main: Node
var test_ws: WebSocketPeer
var _started := false
var _elapsed := 0.0
var _failures: Array[String] = []
var _send_acc := 0.0
var _seq := 0
var _tank_start := Vector2.ZERO
var _tank_pid := 1001
var _checked_move := false


func _ready() -> void:
	print("=== phone e2e: real Main.tscn + simulated phone ===")

	main = load("res://scenes/Main.tscn").instantiate()
	add_child(main)
	await get_tree().process_frame

	main.name_edit.text = "Host"
	main.port_edit.value = 19010
	main._on_host_pressed()
	await get_tree().create_timer(0.3).timeout

	_check(main.phone_hub != null, "phone hub created")
	_check(main.phone_hub.is_running(), "phone hub running after host")

	# 大厅里开服后应能看到手机入口提示
	var hint: String = main.ip_hint.text
	_check(hint.contains("8080"), "lobby hints phone URL (got: %s)" % hint)

	# 模拟一台手机连上来
	test_ws = WebSocketPeer.new()
	test_ws.connect_to_url("ws://127.0.0.1:8081")
	var end := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < end:
		test_ws.poll()
		if test_ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
			break
		await get_tree().create_timer(0.01).timeout
	_check(test_ws.get_ready_state() == WebSocketPeer.STATE_OPEN, "phone ws open")

	test_ws.send_text(JSON.stringify({"t": "hello", "token": "e2e", "ver": 1}))
	await get_tree().create_timer(0.4).timeout

	_check(main.phone_hub.pad_count() == 1, "hub sees 1 phone")
	_check(main.phone_hub.active_pids() == [_tank_pid],
			"phone pid is 1001 (got %s)" % [main.phone_hub.active_pids()])

	# 大厅应显示手机玩家
	var joined := false
	for c in main.players_box.get_children():
		if c is Label and c.text.contains("手机"):
			joined = true
	_check(joined, "lobby lists the phone player")


func _check(cond: bool, msg: String) -> void:
	if not cond:
		_failures.append(msg)
		print("  FAIL: ", msg)


func _process(delta: float) -> void:
	if main == null:
		return
	_elapsed += delta

	if not _started:
		if main.phone_hub.pad_count() >= 1 and main.sim == null:
			print("  starting match with phone player")
			main._on_start_pressed()
			_started = true
			await get_tree().create_timer(0.2).timeout
			# 记录初始位置
			for t in main.sim.tanks:
				if t.id == _tank_pid:
					_tank_start = t.pos
			_check(main.sim.tanks.size() == 2,
					"sim has 2 tanks (host + phone), got %d" % main.sim.tanks.size())
			print("  phone tank start pos = ", _tank_start)
		return

	if main.sim == null:
		return

	# 持续推摇杆"前进"
	_send_acc += delta
	if _send_acc >= 1.0 / 30.0 and test_ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_send_acc = 0.0
		var pkt := {"t": "s", "n": _seq, "ax": 0, "ay": -100, "b": 0, "c": 0}
		_seq += 1
		test_ws.send_text(JSON.stringify(pkt))
	test_ws.poll()

	# 跑 1.5 秒后检查坦克是否真的动了
	if not _checked_move and main.sim.tick >= 90:
		_checked_move = true
		var moved := 0.0
		for t in main.sim.tanks:
			if t.id == _tank_pid:
				moved = t.pos.distance_to(_tank_start)
		print("  phone tank moved %.1f px after %d ticks" % [moved, main.sim.tick])
		_check(moved > 40.0, "phone input actually drove the tank (moved %.1f px)" % moved)
		_finish()
		return

	if not _checked_move and main.sim.tick > 400:
		# 兜底：没等到该 tick 就失败
		_checked_move = true
		_check(false, "tank did not reach 90 ticks (tick=%d)" % main.sim.tick)
		_finish()


func _finish() -> void:
	if test_ws:
		test_ws.close()
	if main and main.phone_hub:
		main.phone_hub.stop()
	await get_tree().create_timer(0.2).timeout

	if _failures.is_empty():
		print("PHONE E2E PASSED")
		get_tree().quit(0)
	else:
		print("PHONE E2E FAILURES (%d):" % _failures.size())
		for f in _failures:
			print("  - ", f)
		get_tree().quit(1)
