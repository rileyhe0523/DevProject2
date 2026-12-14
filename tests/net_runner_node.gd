extends Node
## 联机压测的 Bot 节点（由 net_test_main.gd 挂到 root 下）。
## 主机 + N 个客户端跑同一局，结束打印 tick 与 state_hash。
##
## godot --headless --path . --script res://tests/net_test_main.gd -- host    <port> <ticks> <players>
## godot --headless --path . --script res://tests/net_test_main.gd -- client  <port> <ticks> <players>
## godot --headless --path . --script res://tests/net_test_main.gd -- quitter <port> <ticks> <players>
##
## 期望：除 quitter 外，所有进程打印出相同的 hash。

const Sim := preload("res://scripts/sim.gd")
const Net := preload("res://scripts/net.gd")

var net: Net
var sim: Sim
var role := "host"
var port := 9001
var target_ticks := 900
var min_players := 2
var quit_at_tick := 250

var _accum := 0.0
var _last_lead := -1000
var _done := false
var _elapsed := 0.0
## 无头 CI 的兜底：超过这个秒数还没跑完就判失败并退出，
## 免得一套测试卡死在"永远等不到人加入"上。
const TIMEOUT_SECONDS := 60.0


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	role = args[0] if args.size() > 0 else "host"
	port = int(args[1]) if args.size() > 1 else 9001
	target_ticks = int(args[2]) if args.size() > 2 else 900
	min_players = int(args[3]) if args.size() > 3 else 2

	net = Net.new()
	add_child(net)
	net.match_started.connect(_on_start)
	net.input_received.connect(_on_input)
	net.lobby_changed.connect(func(p): print("[%s] lobby=%s" % [role, p]))

	if role == "host":
		net.host_game("Host", port)
	else:
		net.join_game("127.0.0.1", role, port)


func _on_start(seed_value: int, plist: Array) -> void:
	var ids := []
	for p in plist:
		ids.append(p.id)
	sim = Sim.new(seed_value, ids)
	print("[%s] start seed=%d ids=%s" % [role, seed_value, ids])


func _on_input(id: int, tick_no: int, fwd: float, turn: float, fire: bool) -> void:
	if sim:
		sim.push_input(id, tick_no, {"fwd": fwd, "turn": turn, "fire": fire})


## 确定性机器人按键（不依赖输入设备，方便无人值守跑测试）。
func _bot(pid: int, t: int) -> Dictionary:
	var fwd := 1.0
	var turn := 0.0
	match int((t / 40 + pid * 3) % 5):
		1: turn = 1.0
		2: fwd = -1.0; turn = -1.0
		3: turn = -1.0
	return {"fwd": fwd, "turn": turn, "fire": t % 24 == 0}


func _process(delta: float) -> void:
	if _done:
		return
	_elapsed += delta
	if _elapsed > TIMEOUT_SECONDS:
		print("RESULT role=%s TIMEOUT elapsed=%.0fs" % [role, _elapsed])
		get_tree().quit(1)
		return

	if net.mode == Net.Mode.HOST and sim == null and net.players.size() >= min_players:
		net.host_start_match(424242)
		return
	if sim == null:
		return

	if role == "quitter" and sim.tick >= quit_at_tick:
		print("[quitter] leaving at tick %d" % sim.tick)
		net.leave()
		get_tree().quit(0)
		return

	if net.mode == Net.Mode.HOST:
		_host_step(delta)
	elif net.mode == Net.Mode.CLIENT:
		_client_step()

	if sim.tick >= target_ticks:
		_done = true
		await get_tree().create_timer(0.5).timeout
		print("RESULT role=%s tick=%d hash=%d" % [role, sim.tick, sim.state_hash()])
		get_tree().quit(0)


func _host_step(delta: float) -> void:
	_accum += delta
	var guard := 0
	while _accum >= 1.0 / Sim.TICK_RATE and guard < 4:
		guard += 1
		_accum -= 1.0 / Sim.TICK_RATE
		if sim.tick >= target_ticks:
			return
		var lead: int = sim.tick + Sim.INPUT_DELAY
		sim.push_input(net.local_id, lead, _bot(net.local_id, lead))
		var t := sim.tick
		# 缺包就垫"无输入"继续跑：主机的时钟永远不被拖住
		if not sim.ready(t):
			for pid in sim.missing_inputs(t):
				sim.push_input(pid, t, {"fwd": 0.0, "turn": 0.0, "fire": false})
		var inputs := {}
		for tank in sim.tanks:
			inputs[tank.id] = sim._inputs[tank.id].get(t,
					{"fwd": 0.0, "turn": 0.0, "fire": false})
		sim.step()
		net.broadcast_tick(t, inputs)


func _client_step() -> void:
	var lead: int = sim.tick + Sim.INPUT_DELAY
	if lead > _last_lead:
		_last_lead = lead
		var i := _bot(net.local_id, lead)
		net.send_input(lead, i.fwd, i.turn, i.fire)

	var guard := 0
	while guard < 240:
		guard += 1
		var item: Array = net.pop_pending_tick()
		if item.is_empty():
			break
		if item[0] < sim.tick:
			continue
		while sim.tick < item[0]:
			for tank in sim.tanks:
				sim.push_input(tank.id, sim.tick, {"fwd": 0.0, "turn": 0.0, "fire": false})
			sim.step()
		for tank in sim.tanks:
			sim.push_input(tank.id, sim.tick, item[1].get(tank.id,
					{"fwd": 0.0, "turn": 0.0, "fire": false}))
		sim.step()
