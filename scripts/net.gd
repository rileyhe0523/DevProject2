extends Node
## 局域网联机层（Host-Authoritative Lockstep）
##
## 架构选择：主机权威 + 确定性锁步
##   * 主机是唯一的"时钟"：它决定每个 tick 的所有玩家输入，并把结果广播出去。
##   * 所有端跑同一份 sim.gd，输入相同 ⇒ 状态相同 ⇒ 不需要同步任何位置/血量数据。
##   * 带宽极低（每秒约 1-2 KB），天然抗作弊（客户端无法伪造血量/位置）。
##
## 相比"状态同步（host 广播实体快照）"的好处：代码量小一个数量级，
## 网络抖动只表现为轻微延迟，不会出现瞬移/回弹。
##
## 相比"输入同步 + 互相等待"的好处：主机永远不会被慢客户端卡住 ——
## 某玩家这一 tick 的包没到，主机就按"没有按键"处理并继续跑。

signal lobby_changed(players: Dictionary)
signal match_started(seed: int, players: Array)
signal match_finished(winner_id: int)
signal returned_to_lobby()
signal status(message: String)
signal input_received(id: int, tick_no: int, fwd: float, turn: float, fire: bool)
signal in_progress()      ## 客户端加入时对局已经开打
signal request_lobby()    ## 客户端想回大厅

const PORT_DEFAULT := 8910
const MAX_PLAYERS := 4

## 客户端提前多少 tick 提交输入。LAN 下 4 tick ≈ 67ms，足够覆盖抖动。
const INPUT_LEAD_TICKS := 4

enum Mode { OFFLINE, HOST, CLIENT }

var mode: Mode = Mode.OFFLINE
var local_id: int = 0
var local_name: String = "Player"
var players: Dictionary = {}      ## id -> name（主机权威）
var host_tick: int = 0            ## 客户端看到的"主机已推进到哪一 tick"
var match_running: bool = false   ## 主机：当前是否在对局中

var _peer: ENetMultiplayerPeer
var _pending_ticks: Array = []    ## 客户端：待播放的 [tick_no, inputs]


func _ready() -> void:
	# RPC 需要节点在所有端上有相同路径，因此固定挂到 root 下并改名。
	name = "Net"
	var mp := get_tree().get_multiplayer()
	if mp:
		mp.peer_connected.connect(_on_peer_connected)
		mp.peer_disconnected.connect(_on_peer_disconnected)
		mp.connected_to_server.connect(_on_connected_to_server)
		mp.connection_failed.connect(_on_connection_failed)
		mp.server_disconnected.connect(_on_server_disconnected)


# --------------------------------------------------------------------------
# 对外接口
# --------------------------------------------------------------------------

func host_game(pname: String, port: int = PORT_DEFAULT) -> bool:
	leave()
	local_name = pname
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_server(port, MAX_PLAYERS)
	if err != OK:
		status.emit("开服失败（端口 %d 可能被占用）: %s" % [port, error_string(err)])
		return false
	_apply_peer()
	mode = Mode.HOST
	local_id = 1
	match_running = false
	players = {1: pname}
	lobby_changed.emit(players)
	status.emit("已开服，端口 %d，等待玩家加入" % port)
	return true


func join_game(address: String, pname: String, port: int = PORT_DEFAULT) -> bool:
	leave()
	local_name = pname
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_client(address, port)
	if err != OK:
		status.emit("连接失败: %s" % error_string(err))
		return false
	_apply_peer()
	mode = Mode.CLIENT
	status.emit("正在连接 %s:%d ..." % [address, port])
	return true


func leave() -> void:
	_pending_ticks.clear()
	host_tick = 0
	match_running = false
	if _peer and _peer.get_connection_status() != MultiplayerPeer.CONNECTION_DISCONNECTED:
		_peer.close()
	_peer = null
	var mp := get_tree().get_multiplayer()
	if mp:
		mp.multiplayer_peer = null
	mode = Mode.OFFLINE
	players = {}
	local_id = 0


func _apply_peer() -> void:
	var mp := get_tree().get_multiplayer()
	mp.multiplayer_peer = _peer


func is_host() -> bool:
	return mode == Mode.HOST


func player_list() -> Array:
	## 稳定排序后的 [{id, name, color_idx}]，保证所有端顺序一致。
	var ids := players.keys()
	ids.sort()
	var out := []
	for pid in ids:
		out.append({"id": pid, "name": players[pid]})
	return out


# --------------------------------------------------------------------------
# 信号处理
# --------------------------------------------------------------------------

func _on_peer_connected(id: int) -> void:
	if mode == Mode.HOST:
		status.emit("玩家 %d 已连接，等待其身份" % id)


func _on_peer_disconnected(id: int) -> void:
	if mode == Mode.HOST:
		players.erase(id)
		lobby_changed.emit(players)
		status.emit("玩家 %d 已离开" % id)
		# 对局中：主机继续跑，该玩家的坦克按无输入处理（sim 侧已支持）。
		# 注意不能因此重开一局 —— 否则和剩下的人状态就分叉了。
	elif mode == Mode.CLIENT:
		status.emit("与主机断开")


func _on_connected_to_server() -> void:
	local_id = get_tree().get_multiplayer().get_unique_id()
	# 连上就自报身份，主机登记后回发大厅
	_c2s_hello.rpc_id(1, local_name)


func _on_connection_failed() -> void:
	status.emit("连接失败：对方未开服或防火墙拦截")
	leave()


func _on_server_disconnected() -> void:
	status.emit("主机已关闭房间")
	leave()


## 客户端主动断开（回大厅 / 重开一局之前先清干净旧连接）。
func disconnect_client() -> void:
	if mode == Mode.CLIENT:
		leave()
		status.emit("已断开连接")


# --------------------------------------------------------------------------
# 客户端 -> 主机
# --------------------------------------------------------------------------

@rpc("any_peer", "call_remote", "reliable", 1)
func _c2s_hello(pname: String) -> void:
	if mode != Mode.HOST:
		return
	var id := get_tree().get_multiplayer().get_remote_sender_id()
	players[id] = pname.substr(0, 16)
	_s2c_lobby.rpc(players)
	lobby_changed.emit(players)
	status.emit("%s 加入了" % players[id])
	# 对局已经在打：告诉新来的客人"现在开不了局"，别让他干等
	if match_running:
		_s2c_in_progress.rpc_id(id)


@rpc("any_peer", "call_remote", "unreliable_ordered", 2)
func _c2s_input(tick_no: int, fwd: float, turn: float, fire: bool) -> void:
	if mode != Mode.HOST:
		return
	var id := get_tree().get_multiplayer().get_remote_sender_id()
	input_received.emit(id, tick_no, fwd, turn, fire)


# --------------------------------------------------------------------------
# 主机 -> 客户端
# --------------------------------------------------------------------------

@rpc("authority", "call_remote", "reliable", 1)
func _s2c_lobby(plist: Dictionary) -> void:
	if mode != Mode.CLIENT:
		return
	players = plist
	lobby_changed.emit(players)


@rpc("authority", "call_remote", "reliable", 2)
func _s2c_start(seed_value: int, plist: Dictionary) -> void:
	if mode != Mode.CLIENT:
		return
	players = plist
	_pending_ticks.clear()
	host_tick = 0
	match_started.emit(seed_value, player_list())


## 对局进行中才连进来的客户端：主机回一个"已经在打了"的状态，
## 客户端看到它回大厅等待，而不是傻等一个永远不来的开局包。
@rpc("authority", "call_remote", "reliable", 6)
func _s2c_in_progress() -> void:
	if mode != Mode.CLIENT:
		return
	# 注意：这里只上报，不要断开连接 —— 保持在线才能被下一局直接带上。
	in_progress.emit()


## 每个 tick 主机广播一次"这一 tick 所有人按了什么键"。
## 用 reliable 而不是 unreliable：锁步对丢包零容忍 —— 少一个 tick 的输入，
## 两端状态就永久分叉。LAN 上每 tick 包只有几十字节，60 包/秒 ≈ 2 KB/s，
## 用可靠传输完全负担得起，换来的是"绝不会因为丢包而不同步"。
@rpc("authority", "call_remote", "reliable", 3)
func _s2c_tick(tick_no: int, inputs: Dictionary) -> void:
	if mode != Mode.CLIENT:
		return
	host_tick = maxi(host_tick, tick_no)
	_pending_ticks.append([tick_no, inputs])


@rpc("authority", "call_remote", "reliable", 4)
func _s2c_match_finished(winner_id: int) -> void:
	if mode != Mode.CLIENT:
		return
	match_finished.emit(winner_id)


@rpc("authority", "call_remote", "reliable", 5)
func _s2c_back_to_lobby() -> void:
	if mode != Mode.CLIENT:
		return
	_pending_ticks.clear()
	returned_to_lobby.emit()


# --------------------------------------------------------------------------
# 主机侧发送 / 客户端侧取包（由 main 驱动）
# --------------------------------------------------------------------------

func host_start_match(seed_value: int) -> void:
	if mode != Mode.HOST:
		return
	host_tick = 0
	match_running = true
	_s2c_start.rpc(seed_value, players)
	match_started.emit(seed_value, player_list())


## 主机在大厅里（重新开一局前）把所有人拉回大厅。
func host_begin_lobby() -> void:
	if mode != Mode.HOST:
		return
	match_running = false
	_pending_ticks.clear()
	_s2c_back_to_lobby.rpc()
	returned_to_lobby.emit()


func broadcast_tick(tick_no: int, inputs: Dictionary) -> void:
	if mode != Mode.HOST:
		return
	_s2c_tick.rpc(tick_no, inputs)


func broadcast_match_finished(winner_id: int) -> void:
	if mode == Mode.HOST:
		_s2c_match_finished.rpc(winner_id)


func request_rematch() -> void:
	if mode == Mode.CLIENT:
		request_lobby.emit()   # 客户端只是"我想回大厅"，等主机发指令
	elif mode == Mode.HOST:
		host_begin_lobby()


## 客户端提交本机在 lead_tick 的输入。
func send_input(lead_tick: int, fwd: float, turn: float, fire: bool) -> void:
	if mode != Mode.CLIENT:
		return
	_c2s_input.rpc_id(1, lead_tick, fwd, turn, fire)


## 客户端取下一个待播放的 tick；没有则返回空数组。
func pop_pending_tick() -> Array:
	if _pending_ticks.is_empty():
		return []
	return _pending_ticks.pop_front()


func pending_count() -> int:
	return _pending_ticks.size()


## 猜一个手机能连上的局域网地址。
##
## 为什么不能"取第一个非回环 IPv4"：实测在 Windows 上，IP.get_local_addresses()
## 会把蓝牙适配器的链路本地地址（169.254.x.x）排在最前面，而那是手机根本
## 连不上的。二维码一旦印上它，扫了必然失败。
##
## 排序策略：
##   1. 排除 169.254.x.x（APIPA 链路本地，无路由）
##   2. 排除 127.x.x.x（回环）
##   3. 优先 RFC1918 私网段：192.168 > 10. > 172.16-31（家用路由器最常见排前面）
##   4. 其余（公网地址）放最后
func my_ip_hint() -> String:
	var private_192: Array = []
	var private_10: Array = []
	var private_172: Array = []
	var others: Array = []

	for ip in IP.get_local_addresses():
		if ip.count(".") != 3:
			continue                      # 跳过 IPv6
		if ip.begins_with("127."):
			continue                      # 回环
		if ip.begins_with("169.254."):
			continue                      # APIPA，无路由，手机连不上

		if ip.begins_with("192.168."):
			private_192.append(ip)
		elif ip.begins_with("10."):
			private_10.append(ip)
		elif ip.begins_with("172."):
			var second := int(ip.split(".")[1])
			if second >= 16 and second <= 31:
				private_172.append(ip)
			else:
				others.append(ip)
		else:
			others.append(ip)

	for bucket in [private_192, private_10, private_172, others]:
		if not bucket.is_empty():
			return bucket[0]
	return "127.0.0.1"


## 所有可能被手机访问到的地址（供 UI 全列出来，避免用户连错）。
func all_ip_hints() -> Array:
	var out := []
	for ip in IP.get_local_addresses():
		if ip.count(".") != 3:
			continue
		if ip.begins_with("127.") or ip.begins_with("169.254."):
			continue
		out.append(ip)
	return out
