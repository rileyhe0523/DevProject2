extends Node
## 端到端联机测试：直接跑真实的 Main.tscn（大厅 UI + 主循环），
## 用 Input.action_press 模拟真实按键，验证玩家实际操作路径下的同步。
##
## godot --headless --path . --script res://tests/live_main.gd -- host   <port> [ticks] [players]
## godot --headless --path . --script res://tests/live_main.gd -- client <port> [ticks] [players] [addr]
##
## 所有端跑到同一个 tick 就立即打印 RESULT ... hash=XXXX 并退出，
## 测试脚本比对各端 hash 是否完全相同。

const DEFAULT_TICKS := 1500
const TIMEOUT_SECONDS := 90.0
const JOIN_RETRY_SECONDS := 1.0
const JOIN_MAX_ATTEMPTS := 8

var main: Node
var role := "host"
var port := 9001
var addr := "127.0.0.1"
var target_ticks := DEFAULT_TICKS
var expect_players := 2

var _started := false
var _last_report := -1
var _elapsed := 0.0
var _join_attempts := 0
var _join_timer := 0.0
var _failed := false


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	role = args[0] if args.size() > 0 else "host"
	port = int(args[1]) if args.size() > 1 else 9001
	target_ticks = int(args[2]) if args.size() > 2 else DEFAULT_TICKS
	expect_players = int(args[3]) if args.size() > 3 else 2
	addr = args[4] if args.size() > 4 else "127.0.0.1"

	main = load("res://scenes/Main.tscn").instantiate()
	add_child(main)
	await get_tree().process_frame

	main.name_edit.text = "Bot_" + role
	main.net.status.connect(func(m): print("[%s] status: %s" % [role, m]))
	main.net.lobby_changed.connect(func(p): print("[%s] lobby: %s" % [role, p]))
	main.net.in_progress.connect(func(): print("[%s] IN PROGRESS" % role))

	if role == "host":
		main.port_edit.value = port
		main._on_host_pressed()


func _process(delta: float) -> void:
	_elapsed += delta
	if _elapsed > TIMEOUT_SECONDS:
		print("RESULT role=%s TIMEOUT elapsed=%.0fs" % [role, _elapsed])
		_quit(1)
		return

	# 客户端：主机可能还没起好，带重试地连
	if role == "client" and main.net.mode == main.Net.Mode.OFFLINE and not _started and not _failed:
		_join_timer += delta
		if _join_timer >= JOIN_RETRY_SECONDS:
			_join_timer = 0.0
			_join_attempts += 1
			if _join_attempts > JOIN_MAX_ATTEMPTS:
				_failed = true
				print("RESULT role=client GAVE-UP after %d join attempts" % JOIN_MAX_ATTEMPTS)
				_quit(1)
				return
			print("[client] join attempt %d -> %s:%d" % [_join_attempts, addr, port])
			main.addr_edit.text = addr
			main.port_edit.value = port
			main._on_join_pressed()
		return

	if not _started:
		if role == "host" and main.net.mode == main.Net.Mode.HOST and main.net.players.size() >= expect_players:
			print("[host] players ready, starting match")
			main._on_start_pressed()
			_started = true
		elif role == "client" and main.sim != null:
			_started = true
		return

	if main.sim == null:
		return

	# 主循环会在一帧里批量消化多个 tick，所以要在开局就设好冻结点，
	# 让它精确停在 target_ticks 上，各端才可能在同一 tick 比较 hash。
	if main.freeze_at_tick < 0:
		main.freeze_at_tick = target_ticks
		print("[%s] freeze set at tick %d" % [role, target_ticks])

	# 用真实的 Input 动作模拟按键（和玩家按键走同一条路径）
	var t: int = main.sim.tick
	_set_action("move_up", true)
	_set_action("move_left", (t / 45) % 2 == 0)
	_set_action("move_right", (t / 45) % 2 == 1)
	_set_action("fire", t % 19 == 0)

	if t % 300 == 0 and t > 0 and t != _last_report:
		_last_report = t
		print("TRACE role=%s tick=%d hash=%d" % [role, t, main.sim.state_hash()])

	# 一到目标 tick 就立刻上报，不再等网络包
	if t >= target_ticks:
		print("RESULT role=%s tick=%d hash=%d mode=%s" % [role, t, main.sim.state_hash(), main.net.mode])
		_quit(0)


## 干净退出：先松开所有按键并关掉连接，避免日志噪音。
func _quit(code: int) -> void:
	_set_action("move_up", false)
	_set_action("move_left", false)
	_set_action("move_right", false)
	_set_action("fire", false)
	if main and main.net:
		main.net.leave()
	get_tree().quit(code)


func _set_action(action: String, pressed: bool) -> void:
	if pressed:
		Input.action_press(action)
	else:
		Input.action_release(action)
