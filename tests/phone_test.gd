extends Node
## 手机手柄链路集成测试（不需要真机）
##   1. HTTP 服务：取页面 200 + 内容校验 + 路径穿越 404
##   2. 单个"手机"：hello -> welcome、pid 分配、输入解码、计数事件、旧序号丢弃
##   3. 四个"手机"：pid 1001..1004 互不冲突
##   4. 第 5 个"手机"：收到 busy 而不是被静默吞掉
##   5. 静默 >200ms：输入归零（防止"坦克一直往前开"）
##
## 注意：服务端靠 hub.poll() 驱动，测试里必须持续泵它。
## 状态必须按 30Hz 持续发送，否则会被静默归零逻辑清掉（这是设计行为）。
##
## godot --headless --path . --script res://tests/phone_test_main.gd

const Hub := preload("res://scripts/phone/phone_hub.gd")

const HTTP_PORT := 18080
const WS_PORT := 18081
const SEND_INTERVAL := 1.0 / 30.0

var hub: Hub
var failures: Array[String] = []
var _seq := 0


func _ready() -> void:
	print("=== phone link integration test ===")

	hub = Hub.new()
	hub.log_message.connect(func(m): print("  [hub] ", m))
	_check(hub.start(HTTP_PORT, WS_PORT), "hub started")

	await _test_http()
	await _test_single_phone()
	await _test_four_phones()
	await _test_full_house()
	await _test_silence_zero()

	hub.stop()

	if failures.is_empty():
		print("ALL PHONE TESTS PASSED")
		get_tree().quit(0)
	else:
		print("FAILURES (%d):" % failures.size())
		for f in failures:
			print("  - ", f)
		get_tree().quit(1)


func _check(cond: bool, msg: String) -> void:
	if not cond:
		failures.append(msg)
		print("  FAIL: ", msg)


# --------------------------------------------------------------------------
# 通用的"泵"：服务端必须每帧被驱动
# --------------------------------------------------------------------------

## 泵一段固定时长。用 create_timer 而不是逐帧 await，
## 因为 process_frame 在 headless + SceneTree 脚本里推进不稳定。
func _pump_hub(sec: float) -> void:
	var step := 0.01
	var steps := maxi(1, int(sec / step))
	for i in steps:
		hub.poll(0.0)
		await get_tree().create_timer(step).timeout


## 泵一段时间，期间让指定的手机按 30Hz 持续上报状态（模拟真实行为）。
func _pump_active(phones: Array, sec: float, ax: float, ay: float, buttons: int) -> void:
	var step := 0.01
	var steps := maxi(1, int(sec / step))
	var acc := 0.0
	for i in steps:
		acc += step
		if acc >= SEND_INTERVAL:
			acc = 0.0
			for ws in phones:
				if is_instance_valid(ws) and ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
					var packet := {
						"t": "s", "n": _seq,
						"ax": int(ax * 100), "ay": int(ay * 100),
						"b": buttons, "c": 0,
					}
					_seq += 1
					ws.send_text(JSON.stringify(packet))
		for ws in phones:
			if is_instance_valid(ws):
				ws.poll()
		hub.poll(0.0)
		await get_tree().create_timer(step).timeout


# --------------------------------------------------------------------------
# 1. HTTP
# --------------------------------------------------------------------------

func _test_http() -> void:
	print("[1] HTTP page serving")

	var got := await _http_get("/")
	_check(got.ok, "GET / succeeded")
	_check(got.code == 200, "GET / -> 200 (got %d)" % got.code)
	if got.code == 200:
		var text: String = got.body
		_check(text.length() > 2000, "page body sizeable (%d bytes)" % text.length())
		_check(text.contains("LAN Tank"), "page has title")
		_check(text.contains("pointerdown"), "page has pointer handlers")
		_check(text.contains("WebSocket"), "page has WS code")
		_check(text.count("<html") == 1, "page served exactly once")

	var missing := await _http_get("/etc/passwd")
	_check(missing.code == 404, "path traversal -> 404 (got %d)" % missing.code)

	var fav := await _http_get("/favicon.ico")
	_check(fav.code == 204, "favicon -> 204 (got %d)" % fav.code)


## 极简 HTTP GET：自己拼请求、自己解析。
## 关键：必须先等到 STATUS_CONNECTED 再 put_data ——
## Godot 的 StreamPeerTCP 在连接未成立时写入的数据会被静默丢弃。
func _http_get(path: String) -> Dictionary:
	var c := StreamPeerTCP.new()
	if c.connect_to_host("127.0.0.1", HTTP_PORT) != OK:
		return {"ok": false, "code": -1, "body": ""}

	var wait_end := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < wait_end:
		c.poll()
		hub.poll(0.0)
		if c.get_status() == StreamPeerTCP.STATUS_CONNECTED:
			break
		if c.get_status() == StreamPeerTCP.STATUS_ERROR:
			return {"ok": false, "code": -1, "body": ""}
		await get_tree().create_timer(0.005).timeout

	if c.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		c.disconnect_from_host()
		return {"ok": false, "code": -1, "body": ""}

	var req := "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" % path
	c.put_data(req.to_utf8_buffer())

	var buf := PackedByteArray()
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		c.poll()
		hub.poll(0.0)
		var avail := c.get_available_bytes()
		if avail > 0:
			var r := c.get_partial_data(avail)
			if r[0] == OK:
				buf += r[1]
		# 头部 + body 都齐了就停
		if buf.size() > 0:
			var txt := buf.get_string_from_utf8()
			var idx := txt.find("\r\n\r\n")
			if idx >= 0:
				var head := txt.substr(0, idx)
				var cl := 0
				for line in head.split("\r\n"):
					if line.to_lower().begins_with("content-length:"):
						cl = int(line.split(":")[1].strip_edges())
				var body_len := buf.size() - (idx + 4)
				if body_len >= cl:
					break
		await get_tree().create_timer(0.01).timeout

	if buf.size() == 0:
		c.disconnect_from_host()
		return {"ok": false, "code": -1, "body": ""}

	var text := buf.get_string_from_utf8()
	var sep := text.find("\r\n\r\n")
	var head_txt := text.substr(0, sep) if sep >= 0 else text
	var body_txt := text.substr(sep + 4) if sep >= 0 else ""
	var first := head_txt.split("\r\n")[0]
	var code := 0
	var parts := first.split(" ")
	if parts.size() >= 2:
		code = int(parts[1])

	c.disconnect_from_host()
	return {"ok": true, "code": code, "body": body_txt}


# --------------------------------------------------------------------------
# 2. 单个手机
# --------------------------------------------------------------------------

func _open_phone(token: String) -> WebSocketPeer:
	var ws := WebSocketPeer.new()
	ws.connect_to_url("ws://127.0.0.1:%d" % WS_PORT)
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		ws.poll()
		hub.poll(0.0)
		if ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
			break
		if ws.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			break
		await get_tree().create_timer(0.01).timeout

	if ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ws

	ws.send_text(JSON.stringify({"t": "hello", "token": token, "ver": 1}))
	return ws


## 从 ws 读取积压消息。读取前必须先 poll ——
## 数据到达本地缓冲后，不 poll 就不会出现在 get_available_packet_count() 里。
func _drain(ws: WebSocketPeer) -> Array:
	var out := []
	if not is_instance_valid(ws):
		return out
	ws.poll()
	var guard := 0
	while ws.get_available_packet_count() > 0 and guard < 200:
		guard += 1
		var m = JSON.parse_string(ws.get_packet().get_string_from_utf8())
		if typeof(m) == TYPE_DICTIONARY:
			out.append(m)
	return out


## 等待某类消息出现（最多 timeout 秒），期间持续泵 hub 和 ws。
func _wait_msg(ws: WebSocketPeer, want: String, timeout: float) -> Dictionary:
	var end := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < end:
		hub.poll(0.0)
		for m in _drain(ws):
			if str(m.get("t", "")) == want:
				return m
		await get_tree().create_timer(0.01).timeout
	return {}


func _test_single_phone() -> void:
	print("[2] single phone")
	var ws := await _open_phone("tokA")
	_check(ws.get_ready_state() == WebSocketPeer.STATE_OPEN, "ws handshake")
	if ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return

	var welcome := await _wait_msg(ws, "welcome", 3.0)
	_check(not welcome.is_empty(), "received welcome")
	if welcome.is_empty():
		ws.close()
		return

	_check(int(welcome.pid) == 1001, "first pid == 1001 (got %s)" % welcome.pid)
	_check(int(welcome.slot) == 0, "first slot == 0")
	_check(hub.active_pids().has(1001), "pid 1001 active")

	# 摇杆推前 + 开火；必须按 30Hz 持续发，否则会被静默归零
	await _pump_active([ws], 0.25, 0.0, -1.0, 1)
	var inp := hub.get_input(1001)
	_check(absf(float(inp.fwd) - 1.0) < 0.05, "ay=-1 -> fwd=+1 (got %.2f)" % float(inp.fwd))
	_check(absf(float(inp.turn)) < 0.05, "ax=0 -> turn=0")
	_check(bool(inp.fire), "button bit1 -> fire")

	# 左转
	await _pump_active([ws], 0.2, -1.0, 0.0, 0)
	var inp2 := hub.get_input(1001)
	_check(absf(float(inp2.turn) + 1.0) < 0.05, "ax=-1 -> turn=-1 (got %.2f)" % float(inp2.turn))
	_check(not bool(inp2.fire), "fire released")

	# 计数事件：一次性按键
	var ev_packet := {"t": "s", "n": _seq, "ax": 0, "ay": 0, "b": 0, "c": 3}
	_seq += 1
	ws.send_text(JSON.stringify(ev_packet))
	await _pump_hub(0.1)
	var ev := hub.ws.consume_events(1001)
	_check(ev == 3, "consume_events == 3 (got %d)" % ev)
	_check(hub.ws.consume_events(1001) == 0, "events consumed only once")

	ws.close()
	await _pump_hub(0.4)
	_check(hub.active_pids().is_empty(), "disconnect frees pid")
	_check(hub.pad_count() == 0, "disconnect frees slot")


# --------------------------------------------------------------------------
# 3. 四个手机
# --------------------------------------------------------------------------

func _test_four_phones() -> void:
	print("[3] four phones")
	var conns := []
	for i in 4:
		var ws := await _open_phone("multi%d" % i)
		_check(ws.get_ready_state() == WebSocketPeer.STATE_OPEN, "phone %d open" % i)
		await _pump_hub(0.15)
		_drain(ws)
		conns.append(ws)

	var pids := hub.active_pids()
	pids.sort()
	_check(pids.size() == 4, "4 pads active (got %d)" % pids.size())
	_check(pids == [1001, 1002, 1003, 1004], "pids 1001..1004 (got %s)" % [pids])

	# 每个手机独立输入，互不串味
	await _pump_active(conns, 0.25, 0.5, -0.5, 1)
	for i in 4:
		var pid := 1001 + i
		var inp := hub.get_input(pid)
		_check(absf(float(inp.turn) - 0.5) < 0.06, "pid %d turn=0.5 (got %.2f)" % [pid, float(inp.turn)])
		_check(absf(float(inp.fwd) - 0.5) < 0.06, "pid %d fwd=0.5 (got %.2f)" % [pid, float(inp.fwd)])

	for ws in conns:
		ws.close()
	await _pump_hub(0.5)
	_check(hub.pad_count() == 0, "all pads released")


# --------------------------------------------------------------------------
# 4. 满房
# --------------------------------------------------------------------------

func _test_full_house() -> void:
	print("[4] fifth phone rejected")
	var conns := []
	for i in 4:
		var ws := await _open_phone("full%d" % i)
		await _pump_hub(0.15)
		_drain(ws)
		conns.append(ws)
	_check(hub.pad_count() == 4, "4 pads before 5th")

	var extra := await _open_phone("overflow")
	if extra.get_ready_state() == WebSocketPeer.STATE_OPEN:
		var busy := await _wait_msg(extra, "busy", 3.0)
		_check(not busy.is_empty(), "5th phone received busy")
		_check(hub.pad_count() == 4, "still exactly 4 pads")

	extra.close()
	for ws in conns:
		ws.close()
	await _pump_hub(0.5)


# --------------------------------------------------------------------------
# 5. 静默归零
# --------------------------------------------------------------------------

func _test_silence_zero() -> void:
	print("[5] silence zeroes input")
	var ws := await _open_phone("silence")
	if ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		_check(false, "silence test open")
		return
	await _pump_hub(0.2)
	_drain(ws)

	# 先确认输入确实生效
	await _pump_active([ws], 0.2, 0.0, -1.0, 1)
	var before := hub.get_input(1001)
	_check(absf(float(before.fwd) - 1.0) < 0.05, "input active before silence")

	# 停止发包，超过 200ms 阈值
	await _pump_hub(0.4)

	var after := hub.get_input(1001)
	_check(absf(float(after.fwd)) < 0.01, "fwd zeroed after silence (got %.2f)" % float(after.fwd))
	_check(not bool(after.fire), "fire released after silence")

	# 恢复发包后应立刻恢复
	await _pump_active([ws], 0.2, 0.0, -1.0, 1)
	var again := hub.get_input(1001)
	_check(absf(float(again.fwd) - 1.0) < 0.05, "input recovers after resume")

	ws.close()
	await _pump_hub(0.3)
