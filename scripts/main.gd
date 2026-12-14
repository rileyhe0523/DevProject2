extends Control
## 主控制器：大厅 UI + 联机 + 锁步主循环。
##
## 每帧的分工（全部集中在 _process 里，逻辑一目了然）：
##   主机(HOST)   : 采样本机输入 → 若该 tick 有人的包没到就垫补"无输入"
##                  → sim.step() → 把这一 tick 的完整输入广播出去
##   客户(CLIENT) : 采样本机输入 → 提前 INPUT_DELAY 发给主机
##                  → 取出主机下发的 tick 包，逐个重放
##   单人(OFFLINE): 本机输入直接喂给 sim
##
## 关键不变量：客户端重放的是"主机实际用过的输入"，包括主机垫补出来的无输入。
## 只要两边跑同一份 sim.gd，画面与判定就必然一致。

const Sim := preload("res://scripts/sim.gd")
const Net := preload("res://scripts/net.gd")
const ArenaView := preload("res://scripts/arena_view.gd")
const PhoneHub := preload("res://scripts/phone/phone_hub.gd")
const QrView := preload("res://scripts/qr_view.gd")
const NetDiag := preload("res://scripts/net_diag.gd")

const TICK_DT := 1.0 / Sim.TICK_RATE

var net: Net
var sim: Sim
var view: ArenaView
var phone_hub: PhoneHub

var arena_root: Node2D
var lobby_panel: Control
var status_label: Label
var players_box: VBoxContainer
var name_edit: LineEdit
var addr_edit: LineEdit
var port_edit: SpinBox
var start_btn: Button
var ip_hint: Label
var result_panel: Control
var result_label: Label
var qr_box: VBoxContainer
var qr_view: QrView
var net_diag_level: int = 0
var net_diag_text: String = ""
var diag_label: Label

var _accum: float = 0.0
var _last_lead_tick: int = -1000
var _result_shown: bool = false

## 测试用：>=0 时主循环不允许推进到该 tick 之后（会精确停在该 tick）。
## 自动化测试靠它把两端停在同一个 tick 上比较 state_hash。
var freeze_at_tick: int = -1


func _ready() -> void:
	_build_ui()

	net = Net.new()
	add_child(net)
	net.lobby_changed.connect(_on_lobby_changed)
	net.match_started.connect(_on_match_started)
	net.match_finished.connect(_on_match_finished)
	net.returned_to_lobby.connect(_on_returned_to_lobby)
	net.status.connect(_set_status)
	net.input_received.connect(_on_input_received)
	net.in_progress.connect(_on_net_in_progress)
	net.request_lobby.connect(_on_net_request_lobby)

	# 手机手柄总入口。手机是"输入设备"而不是"游戏客户端"：
	# 它不跑 sim、不参与 tick 对齐，只把 {fwd, turn, fire} 送到主机。
	# 因此手机方案不引入任何确定性风险。
	phone_hub = PhoneHub.new()
	phone_hub.pad_connected.connect(_on_phone_connected)
	phone_hub.pad_disconnected.connect(_on_phone_disconnected)
	phone_hub.log_message.connect(func(m): print("[phone] ", m))


# ==========================================================================
# UI
# ==========================================================================

func _build_ui() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE

	arena_root = Node2D.new()
	arena_root.name = "ArenaRoot"
	add_child(arena_root)
	view = ArenaView.new()
	view.name = "ArenaView"
	arena_root.add_child(view)
	view.visible = false

	lobby_panel = _build_lobby()
	add_child(lobby_panel)

	result_panel = _build_result()
	add_child(result_panel)
	result_panel.visible = false


func _build_lobby() -> Control:
	var bg := ColorRect.new()
	bg.name = "Lobby"
	bg.color = Color("0d1017")
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_STOP

	# 面板内容会随二维码/玩家列表变高。用 ScrollContainer 兜底，
	# 保证小窗口或 720p 下也永远能看到底部按钮，而不是被裁掉。
	var scroll := ScrollContainer.new()
	scroll.set_anchors_preset(Control.PRESET_FULL_RECT)
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	bg.add_child(scroll)

	var center := CenterContainer.new()
	center.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	center.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.add_child(center)

	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color("161b26")
	style.border_color = Color("2c3546")
	style.set_border_width_all(1)
	style.set_corner_radius_all(12)
	style.set_content_margin_all(24)
	panel.add_theme_stylebox_override("panel", style)
	center.add_child(panel)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 8)
	panel.add_child(vb)

	var title := Label.new()
	title.text = "局域网坦克"
	title.add_theme_font_size_override("font_size", 32)
	vb.add_child(title)

	var sub := Label.new()
	sub.text = "同一局域网内最多 4 人互射。一台电脑开服，其他人填主机 IP 加入。"
	sub.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	sub.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	sub.custom_minimum_size = Vector2(520, 0)
	vb.add_child(sub)

	vb.add_child(HSeparator.new())

	var form := GridContainer.new()
	form.columns = 2
	form.add_theme_constant_override("h_separation", 14)
	form.add_theme_constant_override("v_separation", 10)
	vb.add_child(form)

	form.add_child(_label("昵称", 0.8))
	name_edit = LineEdit.new()
	name_edit.text = "Player"
	name_edit.custom_minimum_size = Vector2(320, 0)
	form.add_child(name_edit)

	form.add_child(_label("主机 IP", 0.8))
	addr_edit = LineEdit.new()
	addr_edit.text = "127.0.0.1"
	addr_edit.custom_minimum_size = Vector2(320, 0)
	form.add_child(addr_edit)

	form.add_child(_label("端口", 0.8))
	port_edit = SpinBox.new()
	port_edit.min_value = 1024
	port_edit.max_value = 65535
	port_edit.value = Net.PORT_DEFAULT
	port_edit.custom_minimum_size = Vector2(150, 0)
	form.add_child(port_edit)

	var buttons := HBoxContainer.new()
	buttons.add_theme_constant_override("separation", 10)
	vb.add_child(buttons)

	var host_btn := _action_button("开服（做主机）", buttons)
	host_btn.pressed.connect(_on_host_pressed)

	var join_btn := _action_button("加入房间", buttons)
	join_btn.pressed.connect(_on_join_pressed)

	var solo_btn := _action_button("单人练习", buttons)
	solo_btn.pressed.connect(_on_solo_pressed)

	start_btn = _action_button("开始对局", vb)
	start_btn.disabled = true
	start_btn.modulate = Color(1.15, 1.1, 1.1)
	start_btn.pressed.connect(_on_start_pressed)

	vb.add_child(HSeparator.new())

	ip_hint = Label.new()
	ip_hint.add_theme_color_override("font_color", Color(0.45, 0.85, 1.0))
	ip_hint.add_theme_font_size_override("font_size", 14)
	ip_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ip_hint.custom_minimum_size = Vector2(520, 0)
	vb.add_child(ip_hint)

	# 手机手柄二维码：四个手机轮流手输 IP 会毁掉体验，扫一下就进场。
	# 尺寸很关键：屏幕对屏幕拍摄时，每个 QR 模块至少要 8px 才能稳定识别。
	# v2 码是 25+8=33 个模块，所以 33*8 = 264px 是下限。
	# 但面板总高有限，260px 在 720p 下既能保证模块 ~8px，又不会把玩家列表挤出去。
	qr_box = VBoxContainer.new()
	qr_box.add_theme_constant_override("separation", 4)
	qr_box.visible = false
	qr_box.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	vb.add_child(qr_box)

	qr_view = QrView.new()
	qr_view.custom_minimum_size = Vector2(260, 260)
	qr_view.min_module_px = 7.5          # 260/33 ≈ 7.9px，贴近阈值但留余量
	qr_view.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	qr_box.add_child(qr_view)

	var qr_hint := Label.new()
	qr_hint.name = "QrHint"
	qr_hint.text = "手机相机扫这个码"
	qr_hint.add_theme_color_override("font_color", Color(1, 1, 1, 0.55))
	qr_hint.add_theme_font_size_override("font_size", 12)
	qr_hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	qr_box.add_child(qr_hint)

	# 网络自检提示条：手机连不上时这是最直接的线索
	diag_label = Label.new()
	diag_label.visible = false
	diag_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	diag_label.custom_minimum_size = Vector2(520, 0)
	diag_label.add_theme_font_size_override("font_size", 13)
	vb.add_child(diag_label)

	players_box = VBoxContainer.new()
	players_box.add_theme_constant_override("separation", 3)
	vb.add_child(players_box)

	status_label = Label.new()
	status_label.text = "开服，或输入主机 IP 加入。"
	status_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.55))
	status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status_label.custom_minimum_size = Vector2(520, 0)
	vb.add_child(status_label)

	var hint := Label.new()
	hint.text = "移动 W/S · 转向 A/D · 开火 空格 · 子弹可反弹 2 次"
	hint.add_theme_color_override("font_color", Color(1, 1, 1, 0.3))
	hint.add_theme_font_size_override("font_size", 13)
	vb.add_child(hint)

	return bg


func _build_result() -> Control:
	var layer := ColorRect.new()
	layer.name = "Result"
	layer.color = Color(0, 0, 0, 0.55)
	layer.set_anchors_preset(Control.PRESET_FULL_RECT)
	layer.mouse_filter = Control.MOUSE_FILTER_STOP

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	layer.add_child(center)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 16)
	vb.alignment = BoxContainer.ALIGNMENT_CENTER
	center.add_child(vb)

	result_label = Label.new()
	result_label.add_theme_font_size_override("font_size", 40)
	result_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vb.add_child(result_label)

	var again := _action_button("再来一局", vb)
	again.custom_minimum_size = Vector2(240, 46)
	again.pressed.connect(_on_rematch_pressed)

	var back := _action_button("返回大厅", vb)
	back.custom_minimum_size = Vector2(240, 46)
	back.pressed.connect(_on_back_pressed)

	return layer


func _label(text: String, alpha: float = 1.0) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_color_override("font_color", Color(1, 1, 1, alpha))
	return l


func _action_button(text: String, parent: Node) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(0, 42)
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(b)
	return b


func _set_status(msg: String) -> void:
	if status_label:
		status_label.text = msg


# ==========================================================================
# 大厅交互
# ==========================================================================

func _on_host_pressed() -> void:
	if net.host_game(name_edit.text.strip_edges(), int(port_edit.value)):
		start_btn.disabled = false
		# 开服的同时把手机手柄服务也拉起来（手机只是输入设备，和 ENet 玩家并存）
		var ok := phone_hub.start()
		if ok:
			_set_status("房间已开。\n电脑联机：朋友填 %s:%d\n手机手柄：浏览器打开 http://%s:8080"
					% [net.my_ip_hint(), int(port_edit.value),
					   net.my_ip_hint()])
			# 手机连不上最常见的原因是防火墙/网络类型，开服时顺手查一遍
			_run_net_diag()
			_refresh_players()
			_refresh_diag()
		else:
			_set_status("房间已开（手机手柄启动失败，端口 8080/8081 可能被占用）")


## 检查防火墙与网络类型。公用网络下 Windows 会静默丢掉手机的所有入站包，
## 表现就是"扫码没反应"，所以这个必须主动提示，不能让用户去猜。
func _run_net_diag() -> void:
	var diag: Dictionary = NetDiag.diagnose([8080, 8081])
	net_diag_level = int(diag.level)
	net_diag_text = "%s\n%s" % [diag.title, diag.detail]

	if int(diag.level) == NetDiag.Level.OK:
		net_diag_level = 0
		return

	# 先尝试自动放行（需要管理员权限；失败就降级成提示）
	var opened := NetDiag.try_open_firewall([8080, 8081])

	if int(diag.level) == NetDiag.Level.ERROR:
		# 公用网络：即使规则加上了，Public profile 仍可能拦。尝试切专用。
		var ifaces: Array = _public_aliases()
		var switched := false
		for a in ifaces:
			if NetDiag.try_set_private(str(a)):
				switched = true
		if switched:
			net_diag_level = 0
			net_diag_text = "已自动把网络切到「专用」，手机现在应该能连上了。"
			if not opened:
				NetDiag.try_open_firewall([8080, 8081])
		elif opened:
			net_diag_level = 1
			net_diag_text = "已放行端口，但网络仍是「公用」。若手机连不上，请手动改为「专用」。"
		else:
			net_diag_text += "\n\n自动配置失败（需要管理员权限）。请以管理员身份打开 PowerShell 执行：\n" \
					+ str(diag.fix_command)
	else:
		if opened:
			net_diag_level = 0
			net_diag_text = "已放行端口 8080/8081。"
		else:
			net_diag_text += "\n\n需要管理员权限才能自动放行。请以管理员身份执行：\n" \
					+ str(diag.fix_command)


func _public_aliases() -> Array:
	var out := []
	for p in NetDiag._connection_profiles():
		if p.category == "Public":
			out.append(p.alias)
	return out


func _on_join_pressed() -> void:
	net.join_game(addr_edit.text.strip_edges(), name_edit.text.strip_edges(),
			int(port_edit.value))
	start_btn.disabled = true


func _on_solo_pressed() -> void:
	net.leave()
	net.mode = Net.Mode.OFFLINE
	net.local_id = 0
	_start_match(randi(), [{"id": 0, "name": name_edit.text.strip_edges()}])


func _on_start_pressed() -> void:
	if net.mode != Net.Mode.HOST:
		return
	var total := net.players.size() + phone_hub.pad_count()
	if total == 0:
		_set_status("房间里还没有人")
		return
	# 种子由主机决定并下发，保证所有端地图/出生点完全一致
	net.host_start_match(randi())


func _on_rematch_pressed() -> void:
	result_panel.visible = false
	if net.mode == Net.Mode.OFFLINE:
		_start_match(randi(), [{"id": 0, "name": name_edit.text.strip_edges()}])
	elif net.mode == Net.Mode.HOST:
		net.host_begin_lobby()
		_set_status("人都还在，点「开始对局」再来一局")
	else:
		net.request_rematch()
		_set_status("已请求重开，等房主决定")


func _on_back_pressed() -> void:
	result_panel.visible = false
	if net.mode == Net.Mode.OFFLINE:
		_on_returned_to_lobby()
	elif net.mode == Net.Mode.HOST:
		net.host_begin_lobby()
	else:
		net.request_rematch()


## 中途加入的客户端：对局已经在进行，不要等一个永远不来的开局包。
## 保持连接（这样才能被下一局直接带上），只在本地回到大厅等待。
func _on_net_in_progress() -> void:
	sim = null
	view.visible = false
	result_panel.visible = false
	lobby_panel.visible = true
	_refresh_players()
	_set_status("房主正在对局中，等这局结束会自动开始下一局。")
	ip_hint.text = "已连接，等待下一局"
	start_btn.disabled = true


## 客户端点了「返回大厅」：通知主机把所有人拉回大厅。
func _on_net_request_lobby() -> void:
	if net.mode == Net.Mode.HOST:
		net.host_begin_lobby()


## 开服后显示手机手柄二维码。编码失败就静默隐藏，不让它挡住流程。
func _show_qr(url: String) -> void:
	if qr_box == null or qr_view == null:
		return
	var ok := qr_view.set_text(url)
	qr_box.visible = ok
	if not ok:
		push_warning("二维码生成失败：%s" % url)


## 把网络自检结果显示到大厅
func _refresh_diag() -> void:
	if diag_label == null:
		return
	if net_diag_text.is_empty():
		diag_label.visible = false
		return
	diag_label.visible = true
	diag_label.text = net_diag_text
	if net_diag_level >= 2:
		diag_label.add_theme_color_override("font_color", Color("ef5350"))
	elif net_diag_level == 1:
		diag_label.add_theme_color_override("font_color", Color("ffb300"))
	else:
		diag_label.add_theme_color_override("font_color", Color("8bc34a"))


func _on_lobby_changed(_players: Dictionary) -> void:
	_refresh_players()
	if net.mode == Net.Mode.HOST:
		var ip := net.my_ip_hint()
		var all := net.all_ip_hints()
		ip_hint.text = "电脑联机：%s:%d\n手机手柄：http://%s:8080" % [
			ip, int(port_edit.value), ip]
		# 本机有多个网卡时都列出来，避免扫了连不上却不知道换哪个
		if all.size() > 1:
			ip_hint.text += "\n其它可用地址：" + ", ".join(all)
		start_btn.disabled = net.players.is_empty() and phone_hub.pad_count() == 0
		_show_qr("http://%s:8080" % ip)
		_refresh_diag()
	elif net.mode == Net.Mode.CLIENT:
		ip_hint.text = "已连接主机，等待房主开始"


# --------------------------------------------------------------------------
# 手机手柄事件
# --------------------------------------------------------------------------

func _on_phone_connected(slot: int, pid: int, pname: String) -> void:
	_set_status("手机 %s 已连接（P%d）" % [pname, pid])
	_refresh_players()
	if net.mode == Net.Mode.HOST:
		start_btn.disabled = false


func _on_phone_disconnected(slot: int, pid: int) -> void:
	_set_status("手机 P%d 已断开" % pid)
	_refresh_players()
	# 对局中掉线：sim 侧会按"无输入"处理，主机继续跑，不分叉


func _refresh_players() -> void:
	for c in players_box.get_children():
		c.queue_free()

	var plist := net.player_list()
	var pad_n: int = phone_hub.pad_count() if phone_hub else 0
	if plist.is_empty() and pad_n == 0:
		return

	var head := Label.new()
	head.text = "房间内 %d/%d（电脑 %d · 手机 %d）" % [
		plist.size() + pad_n, Net.MAX_PLAYERS + PhoneHub.MAX_PADS, plist.size(), pad_n]
	head.add_theme_font_size_override("font_size", 13)
	head.add_theme_color_override("font_color", Color(1, 1, 1, 0.45))
	players_box.add_child(head)

	for i in plist.size():
		var p: Dictionary = plist[i]
		var l := Label.new()
		var mine := "  ← 你" if p.id == net.local_id else ""
		l.text = "  P%d   %s%s" % [p.id, p.name, mine]
		l.add_theme_color_override("font_color", Sim.TANK_COLORS[i % Sim.TANK_COLORS.size()])
		players_box.add_child(l)

	# 手机手柄单独列出，带上延迟，方便现场判断 WiFi 好不坏
	if pad_n > 0 and phone_hub:
		for slot in phone_hub.active_slots():
			var info: Dictionary = phone_hub.slot_info(slot)
			var l := Label.new()
			l.text = "  P%d   %s（手机 %dms）" % [
				info.pid, info.name, int(info.rtt)]
			l.add_theme_color_override("font_color",
				Sim.TANK_COLORS[int(info.color) % Sim.TANK_COLORS.size()])
			players_box.add_child(l)


# ==========================================================================
# 对局生命周期
# ==========================================================================

func _on_match_started(seed_value: int, plist: Array) -> void:
	_start_match(seed_value, plist)


func _start_match(seed_value: int, plist: Array) -> void:
	var ids: Array = []
	for p in plist:
		ids.append(p.id)
	# 主机侧：把当前连着的手机手柄也纳入对局（手机 pid 是 1001..1004）
	if net.mode == Net.Mode.HOST and phone_hub:
		for pid in phone_hub.active_pids():
			ids.append(pid)
	if ids.is_empty():
		ids = [0]

	sim = Sim.new(seed_value, ids)
	_accum = 0.0
	_last_lead_tick = -1000
	_result_shown = false

	view.bind(sim, net.local_id)
	view.visible = true
	lobby_panel.visible = false
	result_panel.visible = false
	_set_status("")


func _on_match_finished(winner_id: int) -> void:
	_show_result(winner_id)


func _on_returned_to_lobby() -> void:
	sim = null
	result_panel.visible = false
	view.visible = false
	lobby_panel.visible = true
	_refresh_players()
	_set_status("回到大厅")


func _show_result(winner_id: int) -> void:
	if _result_shown:
		return
	_result_shown = true
	var name := "P%d" % winner_id
	for p in net.player_list():
		if p.id == winner_id:
			name = p.name
	if winner_id == net.local_id:
		result_label.text = "你赢了！"
		result_label.add_theme_color_override("font_color", Color("8bc34a"))
	else:
		result_label.text = "胜者：%s" % name
		result_label.add_theme_color_override("font_color", Color("ffb74d"))
	result_panel.visible = true


# ==========================================================================
# 主循环
# ==========================================================================

func _process(delta: float) -> void:
	# 手机手柄服务必须在**每一帧**都泵，不管当前在对局还是大厅。
	# 它负责握手、心跳、超时归零；停了手机就会掉线。
	if phone_hub and phone_hub.is_running():
		phone_hub.poll(delta)

	if sim == null:
		return

	if sim.match_over:
		if not _result_shown:
			if net.mode == Net.Mode.HOST:
				net.broadcast_match_finished(sim.winner_id)
			_show_result(sim.winner_id)
		return

	match net.mode:
		Net.Mode.OFFLINE:
			_step_offline(delta)
		Net.Mode.HOST:
			_step_host(delta)
		Net.Mode.CLIENT:
			_step_client()


func _local_input() -> Dictionary:
	var fwd := 0.0
	if Input.is_action_pressed("move_up"):
		fwd += 1.0
	if Input.is_action_pressed("move_down"):
		fwd -= 1.0
	var turn := 0.0
	if Input.is_action_pressed("move_left"):
		turn -= 1.0
	if Input.is_action_pressed("move_right"):
		turn += 1.0
	return {
		"fwd": fwd, "turn": turn,
		"fire": Input.is_action_pressed("fire") or Input.is_key_pressed(KEY_SPACE),
	}


## 单人练习：本地按真实时间推进，和联机跑的是同一套 sim。
func _step_offline(delta: float) -> void:
	_accum += delta
	var guard := 0
	while _accum >= TICK_DT and guard < 5:
		_accum -= TICK_DT
		guard += 1
		if sim.match_over:
			return
		sim.push_input(0, sim.tick, _local_input())
		sim.step()


## 主机：按真实时间以固定 60Hz 推进；某个玩家这一 tick 没到包就垫补"无输入"，
## 绝不等待 —— 一个人卡了不会拖住全场。
func _step_host(delta: float) -> void:
	_accum += delta
	var guard := 0
	while _accum >= TICK_DT and guard < 4:
		guard += 1
		if sim.match_over:
			return
		if freeze_at_tick >= 0 and sim.tick >= freeze_at_tick:
			_accum = 0.0
			return
		_accum -= TICK_DT

		# 本机输入提前 INPUT_DELAY 生效，和其它玩家看到的延迟量对齐
		var lead: int = sim.tick + Sim.INPUT_DELAY
		sim.push_input(net.local_id, lead, _local_input())

		# 所有手机手柄：同样提前 INPUT_DELAY。
		# 手机是"输入设备"，走的就是这个入口，不参与任何 tick 对齐。
		if phone_hub and phone_hub.is_running():
			for pid in phone_hub.active_pids():
				sim.push_input(pid, lead, phone_hub.get_input(pid))

		var t := sim.tick
		if not sim.ready(t):
			for pid in sim.missing_inputs(t):
				sim.push_input(pid, t, {"fwd": 0.0, "turn": 0.0, "fire": false})

		# 先把这一 tick 所有人（含垫补）的输入取出来，再推进，再广播
		var inputs := {}
		for tank in sim.tanks:
			inputs[tank.id] = sim._inputs[tank.id].get(t,
					{"fwd": 0.0, "turn": 0.0, "fire": false})
		sim.step()
		net.broadcast_tick(t, inputs)

		# 测试模式：推到冻结点就停住，不再继续推进
		if freeze_at_tick >= 0 and sim.tick >= freeze_at_tick:
			_accum = 0.0
			return


func _on_input_received(id: int, tick_no: int, fwd: float, turn: float, fire: bool) -> void:
	if sim == null or net.mode != Net.Mode.HOST:
		return
	sim.push_input(id, tick_no, {"fwd": fwd, "turn": turn, "fire": fire})


## 客户端：只负责"报输入"和"重放主机下发的 tick"，不做本地预测。
## 因此画面会比主机晚一个网络单程（LAN 下 ~1-3ms），但永远不会出现回滚/瞬移。
func _step_client() -> void:
	if sim.match_over:
		return
	if freeze_at_tick >= 0 and sim.tick >= freeze_at_tick:
		return

	var lead: int = sim.tick + Sim.INPUT_DELAY
	if lead > _last_lead_tick:
		_last_lead_tick = lead
		var inp := _local_input()
		net.send_input(lead, inp.fwd, inp.turn, inp.fire)

	var guard := 0
	while guard < 240:
		guard += 1
		var item: Array = net.pop_pending_tick()
		if item.is_empty():
			break
		var tick_no: int = item[0]
		if tick_no < sim.tick:
			continue
		# 理论上不会跳 tick（可靠传输），真跳了就补空帧，别把队列堵死
		while sim.tick < tick_no:
			_fill_step({})
			if sim.match_over:
				return
			if freeze_at_tick >= 0 and sim.tick >= freeze_at_tick:
				return
		_fill_step(item[1])
		if sim.match_over:
			return
		if freeze_at_tick >= 0 and sim.tick >= freeze_at_tick:
			return


func _fill_step(inputs: Dictionary) -> void:
	for tank in sim.tanks:
		var q: Dictionary = inputs.get(tank.id,
				{"fwd": 0.0, "turn": 0.0, "fire": false})
		sim.push_input(tank.id, sim.tick, q)
	sim.step()
