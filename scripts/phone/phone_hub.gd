extends RefCounted
## 手机手柄总入口：同时管 HTTP 页面服务 和 WebSocket 手柄接入。
##
## main.gd 只需要认识这个类：
##   phone_hub.start()               -> bool
##   phone_hub.poll()                每帧
##   phone_hub.active_pids()         拿到所有手机玩家的 pid
##   phone_hub.get_input(pid)        拿到该手机本帧的输入
##   phone_hub.stop()
##
## 手机 pid 从 1001 起，与 ENet 的随机 32 位 unique id 天然隔离。

signal pad_connected(slot: int, pid: int, name: String)
signal pad_disconnected(slot: int, pid: int)
signal log_message(msg: String)

const HttpServer := preload("res://scripts/phone/http_server.gd")
const WsServer := preload("res://scripts/phone/ws_server.gd")

const HTTP_PORT := 8080
const WS_PORT := 8081

## 转出常量，调用方只需要认识 PhoneHub
const MAX_PADS := WsServer.MAX_PADS

var http: HttpServer
var ws: WsServer
var _running := false
var _stat_timer := 0.0


func start(http_port: int = HTTP_PORT, ws_port: int = WS_PORT) -> bool:
	stop()

	http = HttpServer.new()
	var herr := http.listen(http_port)

	ws = WsServer.new()
	ws.pad_connected.connect(func(s, p, n): pad_connected.emit(s, p, n))
	ws.pad_disconnected.connect(func(s, p): pad_disconnected.emit(s, p))
	ws.log_message.connect(func(m): log_message.emit(m))
	var werr := ws.listen(ws_port)

	_running = (werr == OK)

	if herr != OK:
		log_message.emit("HTTP 页面服务启动失败（端口 %d）：%s" % [http_port, error_string(herr)])
	if werr != OK:
		log_message.emit("WebSocket 服务启动失败（端口 %d）：%s" % [ws_port, error_string(werr)])

	if _running:
		log_message.emit("手机手柄已就绪：浏览器打开 http://<本机IP>:%d" % http.port())

	return _running


func stop() -> void:
	if http:
		http.stop()
	if ws:
		ws.stop()
	http = null
	ws = null
	_running = false


func is_running() -> bool:
	return _running


func poll(delta: float = 0.0) -> void:
	if not _running:
		return
	http.poll()
	ws.poll()

	# 1Hz 给手机回报 RTT / 数据新鲜度，手机上显示信号条
	if delta > 0.0:
		_stat_timer += delta
		if _stat_timer >= 1.0:
			_stat_timer = 0.0
			_broadcast_stats()


func _broadcast_stats() -> void:
	for slot in ws.active_slots():
		var info := ws.slot_info(slot)
		# 用客户端上报 age 近似 RTT（LAN 上足够用来判断信号好坏）
		ws.send_stat(slot, int(info.get("age", 0)))


func active_pids() -> Array:
	return ws.active_pids() if _running else []


func active_slots() -> Array:
	return ws.active_slots() if _running else []


func get_input(pid: int) -> Dictionary:
	if not _running:
		return {"fwd": 0.0, "turn": 0.0, "fire": false}
	return ws.get_input(pid)


func pad_count() -> int:
	return ws.pad_count() if _running else 0


func slot_info(slot: int) -> Dictionary:
	return ws.slot_info(slot) if _running else {}


## 各手机到主机的延迟概览，给大厅 UI 显示。
func summary() -> String:
	if not _running:
		return "手机手柄：未启动"
	if pad_count() == 0:
		return "手机手柄：等待连接（%d 个可用）" % WsServer.MAX_PADS
	var parts := []
	for slot in active_slots():
		var i := slot_info(slot)
		parts.append("%s %dms" % [i.name, i.rtt])
	return "手机手柄：" + " · ".join(parts)
