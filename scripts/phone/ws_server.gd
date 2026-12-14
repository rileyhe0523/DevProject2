extends RefCounted
## 手机手柄接入层（WebSocket 服务端）+ 4 个虚拟手柄槽位。
##
## 定位：手机是"输入设备"，不是"游戏客户端"。
##   * 手机不跑 sim、不参与 tick 对齐、不进 net.gd
##   * 只产生 {fwd, turn, fire}，主机直接喂给 sim.push_input()
##   * 推论：手机方案零确定性风险；断线只是"该 pid 没输入"，现有垫空帧逻辑天然兜住
##
## 关键设计：
##   * 状态包（摇杆/按住）最新覆盖旧值，30Hz 固定发送
##   * 事件包（一次性动作）用累加计数，不是布尔位 —— 免疫采样丢失与丢包
##   * 200ms 无包 => 输入归零（不能保持"一直前进"，否则坦克跑飞）
##   * 3s 无包 => 断开、槽位置空；60s 后才释放 token（手机锁屏一秒回来不该丢槽位）

signal pad_connected(slot: int, pid: int, name: String)
signal pad_disconnected(slot: int, pid: int)
signal log_message(msg: String)

const MAX_PADS := 4
const PORT_DEFAULT := 8081

const PID_BASE := 1001          ## 手机 pid 从 1001 起，与 ENet 随机 32 位 id 隔离
const SILENCE_ZERO_INPUT_MS := 200
const SILENCE_DISCONNECT_MS := 3000
const TOKEN_RELEASE_MS := 60000
const HANDSHAKE_TIMEOUT_MS := 5000
const MAX_PACKET_BYTES := 512

const NAMES := ["手机1", "手机2", "手机3", "手机4"]

var _tcp: TCPServer
var _ready := false
var port: int = PORT_DEFAULT

## slot -> pad 字典（已认证）
var _pads: Dictionary = {}
## 尚未认证的连接（握手完成但还没发 hello）
var _pending: Array = []
## token -> { slot, released_at_ms }
var _tokens: Dictionary = {}


func listen(p: int = PORT_DEFAULT) -> int:
	port = p
	_tcp = TCPServer.new()
	var err := _tcp.listen(port, "0.0.0.0")   # 必须 0.0.0.0
	if err == OK:
		_ready = true
		port = _tcp.get_local_port()
		log_message.emit("手机手柄服务已监听 0.0.0.0:%d" % port)
	return err


func stop() -> void:
	for slot in _pads.keys():
		var pad: Dictionary = _pads[slot]
		if is_instance_valid(pad.ws):
			pad.ws.close()
	for pad in _pending:
		if is_instance_valid(pad.ws):
			pad.ws.close()
	_pads.clear()
	_pending.clear()
	_tokens.clear()
	if _tcp:
		_tcp.stop()
	_ready = false


func is_ready() -> bool:
	return _ready


func active_slots() -> Array:
	var out := _pads.keys()
	out.sort()
	return out


func active_pids() -> Array:
	var out := []
	for slot in active_slots():
		out.append(_pads[slot].pid)
	return out


func pad_count() -> int:
	return _pads.size()


func slot_info(slot: int) -> Dictionary:
	if not _pads.has(slot):
		return {}
	var p: Dictionary = _pads[slot]
	return {
		"slot": slot, "pid": p.pid, "name": p.name, "color": p.color,
		"rtt": p.rtt_ms, "age": Time.get_ticks_msec() - int(p.last_ms),
	}


## 主机每帧调用。
func poll() -> void:
	if not _ready:
		return

	_accept_new()
	_poll_pending()

	var now := Time.get_ticks_msec()
	var to_drop := []

	for slot in _pads.keys():
		var pad: Dictionary = _pads[slot]
		var ws: WebSocketPeer = pad.ws
		if not is_instance_valid(ws):
			to_drop.append(slot)
			continue

		ws.poll()
		var st := ws.get_ready_state()

		if st == WebSocketPeer.STATE_OPEN:
			while ws.get_available_packet_count() > 0:
				_handle_packet(pad, ws.get_packet())
			var age := now - int(pad.last_ms)
			if age > SILENCE_DISCONNECT_MS:
				log_message.emit("%s 超时断开（%dms 无数据）" % [pad.name, age])
				to_drop.append(slot)
			elif age > SILENCE_ZERO_INPUT_MS:
				# 输入归零：绝不能保持"一直前进"，否则坦克会一直跑
				pad.ax = 0.0
				pad.ay = 0.0
				pad.buttons = 0
		elif st == WebSocketPeer.STATE_CLOSED:
			log_message.emit("%s 连接关闭" % pad.name)
			to_drop.append(slot)

	for slot in to_drop:
		_drop_slot(slot, true)

	_expire_tokens(now)


# --------------------------------------------------------------------------
# 连接管理
# --------------------------------------------------------------------------

func _accept_new() -> void:
	while _tcp.is_connection_available():
		var stream := _tcp.take_connection()
		if stream == null:
			break
		var ws := WebSocketPeer.new()
		var err := ws.accept_stream(stream)
		if err != OK:
			stream.disconnect_from_host()
			continue
		_pending.append(_new_pad_dict(ws))


func _new_pad_dict(ws: WebSocketPeer) -> Dictionary:
	return {
		"slot": -1, "pid": 0, "token": "", "name": "", "color": 0,
		"ws": ws, "state": "pending",
		"last_ms": Time.get_ticks_msec(), "accepted_ms": Time.get_ticks_msec(),
		"last_seq": -1, "event_count": 0, "event_consumed": 0,
		"ax": 0.0, "ay": 0.0, "buttons": 0, "rtt_ms": 0,
	}


## 轮询未认证的连接：等它们发 hello，握手未完成或超时就清掉。
func _poll_pending() -> void:
	var now := Time.get_ticks_msec()
	var i := 0
	while i < _pending.size():
		var pad: Dictionary = _pending[i]
		var ws: WebSocketPeer = pad.ws
		if not is_instance_valid(ws):
			_pending.remove_at(i)
			continue

		ws.poll()
		var st := ws.get_ready_state()

		if st == WebSocketPeer.STATE_CLOSED:
			_pending.remove_at(i)
			continue

		if st == WebSocketPeer.STATE_OPEN:
			var promoted := false
			while ws.get_available_packet_count() > 0:
				var data := ws.get_packet()
				if data.size() > MAX_PACKET_BYTES:
					continue
				var msg = JSON.parse_string(data.get_string_from_utf8())
				if typeof(msg) == TYPE_DICTIONARY and str(msg.get("t", "")) == "hello":
					pad.last_ms = now
					_pending.remove_at(i)
					_on_hello(pad, msg)
					promoted = true
					break
			if promoted:
				continue
		# 握手迟迟不完成 / 迟迟不发 hello
		if now - int(pad.accepted_ms) > HANDSHAKE_TIMEOUT_MS:
			if is_instance_valid(ws):
				ws.close()
			_pending.remove_at(i)
			continue

		i += 1


func _find_free_slot() -> int:
	for s in MAX_PADS:
		if not _pads.has(s):
			return s
	return -1


func _handle_packet(pad: Dictionary, data: PackedByteArray) -> void:
	if data.size() > MAX_PACKET_BYTES:
		return
	pad.last_ms = Time.get_ticks_msec()

	var msg = JSON.parse_string(data.get_string_from_utf8())
	if typeof(msg) != TYPE_DICTIONARY:
		return

	match str(msg.get("t", "")):
		"s":
			_on_state(pad, msg)
		"ping":
			_send(pad, {"t": "pong", "c": msg.get("c", 0)})


func _on_hello(pad: Dictionary, msg: Dictionary) -> void:
	var token := str(msg.get("token", "")).substr(0, 64)
	if token.is_empty():
		token = "anon-%d" % Time.get_ticks_msec()

	# 同 token 重复连接：踢掉旧连接（页面刷新会产生这个，不处理就有幽灵手柄）
	for slot in _pads.keys():
		if _pads[slot].token == token:
			log_message.emit("同 token 重连，踢掉旧连接（slot %d）" % slot)
			_drop_slot(slot, false)

	# token 认回原槽位，否则找空闲槽
	var slot := -1
	if _tokens.has(token):
		var cand: int = _tokens[token].slot
		if not _pads.has(cand):
			slot = cand
	if slot < 0:
		slot = _find_free_slot()

	if slot < 0:
		_send(pad, {"t": "busy", "reason": "房间已满（最多 %d 个手机手柄）" % MAX_PADS})
		log_message.emit("拒绝连接：手柄已满")
		# 不能立刻 close：put_data/send_text 后马上关闭会丢掉未刷出的数据，
		# 客户端就收不到 busy 消息。交给 _pending 的握手超时来回收。
		pad.state = "rejecting"
		_pending.append(pad)
		return

	pad.slot = slot
	pad.pid = PID_BASE + slot
	pad.token = token
	pad.state = "active"
	var want := str(msg.get("name", "")).strip_edges()
	pad.name = (want if not want.is_empty() else NAMES[slot]).substr(0, 12)
	pad.color = slot
	pad.last_ms = Time.get_ticks_msec()

	_pads[slot] = pad
	_tokens[token] = {"slot": slot, "released_at_ms": 0}

	_send(pad, {
		"t": "welcome", "pid": pad.pid, "slot": slot,
		"name": pad.name, "color": pad.color, "hz": 30, "max": MAX_PADS,
	})
	log_message.emit("%s 已连接（slot %d, pid %d）" % [pad.name, slot, pad.pid])
	pad_connected.emit(slot, pad.pid, pad.name)


func _on_state(pad: Dictionary, msg: Dictionary) -> void:
	# 只认更新的序号；旧的直接丢（TCP 保证送达但不保证及时）
	var seq := int(msg.get("n", -1))
	if seq >= 0 and seq <= int(pad.last_seq):
		return
	pad.last_seq = seq

	pad.ax = clampf(float(msg.get("ax", 0)), -100.0, 100.0) / 100.0
	pad.ay = clampf(float(msg.get("ay", 0)), -100.0, 100.0) / 100.0
	pad.buttons = int(msg.get("b", 0))

	var c := int(msg.get("c", 0))
	if c > int(pad.event_count):
		pad.event_count = c


func _drop_slot(slot: int, release_token: bool) -> void:
	if not _pads.has(slot):
		return
	var pad: Dictionary = _pads[slot]
	if is_instance_valid(pad.ws):
		pad.ws.close()
	_pads.erase(slot)
	if release_token and _tokens.has(pad.token):
		_tokens[pad.token].released_at_ms = Time.get_ticks_msec()
	pad_disconnected.emit(slot, pad.pid)


func _expire_tokens(now: int) -> void:
	var dead := []
	for token in _tokens.keys():
		var rec: Dictionary = _tokens[token]
		if int(rec.released_at_ms) > 0 and now - int(rec.released_at_ms) > TOKEN_RELEASE_MS:
			dead.append(token)
	for t in dead:
		_tokens.erase(t)


# --------------------------------------------------------------------------
# 输入查询（主机每帧调用）
# --------------------------------------------------------------------------

## 返回可直接喂给 sim.push_input 的输入字典。
func get_input(pid: int) -> Dictionary:
	for slot in _pads.keys():
		var pad: Dictionary = _pads[slot]
		if pad.pid != pid:
			continue
		# 手机摇杆 Y 轴向上为负；坦克 fwd 用 +1 表示前进，所以取反
		return {
			"fwd": -float(pad.ay),
			"turn": float(pad.ax),
			"fire": (int(pad.buttons) & 1) != 0,
		}
	return {"fwd": 0.0, "turn": 0.0, "fire": false}


## 取走一次性的按键事件（计数式，不会因采样间隔丢失）。
func consume_events(pid: int) -> int:
	for slot in _pads.keys():
		var pad: Dictionary = _pads[slot]
		if pad.pid != pid:
			continue
		var n := int(pad.event_count) - int(pad.event_consumed)
		if n > 0:
			pad.event_consumed = pad.event_count
			return n
	return 0


func send_stat(slot: int, rtt_ms: int) -> void:
	if not _pads.has(slot):
		return
	var pad: Dictionary = _pads[slot]
	pad.rtt_ms = rtt_ms
	_send(pad, {
		"t": "stat", "rtt": rtt_ms,
		"age": Time.get_ticks_msec() - int(pad.last_ms),
	})


# --------------------------------------------------------------------------
# 发送
# --------------------------------------------------------------------------

func _send(pad: Dictionary, obj: Dictionary) -> void:
	var ws: WebSocketPeer = pad.ws
	if not is_instance_valid(ws) or ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	ws.send_text(JSON.stringify(obj))
