extends Node
## 演示完整流程并逐步截图：
##   1. 打开游戏 -> 大厅
##   2. 点「开服」-> 出现二维码（此时还没有任何手机）
##   3. 手机扫码 -> 页面打开 -> 手柄连上主机，大厅里多一个手机玩家
##   4. 点「开始对局」-> 手机摇杆真的能开坦克
##
## godot --path . --script res://tests/demo_flow_main.gd -- D:/GameDev2/shots

var main: Node
var phone: WebSocketPeer
var _seq := 0
var _sent := 0.0
var _step := 0
var _elapsed := 0.0
var _outdir := ""


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	_outdir = args[0] if args.size() > 0 else "user://"

	main = load("res://scenes/Main.tscn").instantiate()
	add_child(main)
	await get_tree().process_frame
	await get_tree().process_frame

	# --- 步骤 1：刚打开游戏 ---
	await get_tree().create_timer(0.4).timeout
	_shot("demo1_lobby.png")
	print("[1] 大厅（还没开服）")

	# --- 步骤 2：点开服，出现二维码 ---
	main.port_edit.value = 8910
	main._on_host_pressed()
	await get_tree().create_timer(0.8).timeout
	_shot("demo2_qr.png")
	print("[2] 开服后出现二维码，手机扫这个")

	# --- 步骤 3：模拟一台手机扫码进来 ---
	phone = WebSocketPeer.new()
	phone.connect_to_url("ws://127.0.0.1:8081")
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		phone.poll()
		if phone.get_ready_state() == WebSocketPeer.STATE_OPEN:
			break
		await get_tree().create_timer(0.02).timeout

	phone.send_text(JSON.stringify({"t": "hello", "token": "demo", "ver": 1}))
	await get_tree().create_timer(0.6).timeout
	_shot("demo3_joined.png")
	print("[3] 手机已连上，大厅里多了一个手机玩家（P1001）")

	# --- 步骤 4：开始对局，手机推摇杆 ---
	main._on_start_pressed()
	await get_tree().create_timer(0.5).timeout
	print("[4] 对局开始，模拟手机推摇杆前进")
	_step = 4


func _shot(name: String) -> void:
	var img := get_viewport().get_texture().get_image()
	img.save_png(_outdir.path_join(name))


func _process(delta: float) -> void:
	if main == null or phone == null:
		return
	_elapsed += delta

	if _step == 4:
		# 持续推摇杆：ay = -100 表示向前
		_sent += delta
		if _sent >= 1.0 / 30.0:
			_sent = 0.0
			if phone.get_ready_state() == WebSocketPeer.STATE_OPEN:
				phone.send_text(JSON.stringify({
					"t": "s", "n": _seq, "ax": 0, "ay": -100, "b": 0, "c": 0,
				}))
				_seq += 1
		phone.poll()

		if main.sim != null and main.sim.tick > 100:
			_shot("demo4_playing.png")
			var moved := 0.0
			for t in main.sim.tanks:
				if t.id == 1001:
					moved = t.pos.distance_to(Vector2(110, 610))
			print("[4] 手机控制的坦克已移动 %.0f px" % moved)
			_step = 5
			if main.phone_hub:
				main.phone_hub.stop()
			main.net.leave()
			get_tree().quit(0)
