extends Node
## 从真实渲染的截图里裁出二维码，导出成纯 0/1 文本网格，交给 Python 独立解码。
##
## 这是"没有真手机相机时最强的验证"：证明 qr_view.gd 实际画出的像素
## （静区、整数倍模块、颜色对比）是可被扫描的，而不只是内存里的矩阵正确。
##
## godot --path . --script res://tests/qr_screenshot_export.gd -- D:/GameDev2/shots

var main: Node


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	var outdir: String = args[0] if args.size() > 0 else "user://"

	main = load("res://scenes/Main.tscn").instantiate()
	add_child(main)
	await get_tree().process_frame
	await get_tree().process_frame

	main.port_edit.value = 8910
	main._on_host_pressed()
	await get_tree().create_timer(0.8).timeout

	# 等一帧确保二维码已经画出来
	await get_tree().process_frame
	await get_tree().process_frame

	var img := get_viewport().get_texture().get_image()
	img.save_png(outdir.path_join("04_qr_lobby.png"))

	# 从控件自身位置裁剪（比全图找白色块更准）
	var qv: Control = main.qr_view
	if qv == null or not qv.is_valid():
		print("FAIL: qr_view invalid")
		get_tree().quit(1)
		return

	var r: Rect2 = qv.get_global_rect()
	var x := int(r.position.x)
	var y := int(r.position.y)
	var w := int(r.size.x)
	var h := int(r.size.y)
	print("qr_view rect = ", r, " image=", img.get_size())

	# 裁出一个正方形（控件可能不是正方形）
	var side: int = mini(w, h)
	var crop := img.get_region(Rect2i(x, y, side, side))
	crop.save_png(outdir.path_join("05_qr_crop.png"))

	# 导出 0/1 网格（每像素一个字符），交给 Python
	var f := FileAccess.open(outdir.path_join("05_qr_crop.pgm"), FileAccess.WRITE)
	if f == null:
		print("FAIL: cannot write crop")
		get_tree().quit(1)
		return
	f.store_line("%d %d" % [crop.get_width(), crop.get_height()])
	for py in crop.get_height():
		var line := ""
		for px in crop.get_width():
			var c := crop.get_pixel(px, py)
			var g: float = (c.r + c.g + c.b) / 3.0
			line += "1" if g < 0.5 else "0"
		f.store_line(line)
	f.close()

	print("exported ", crop.get_width(), "x", crop.get_height())
	print("url = ", "http://%s:8080" % main.net.my_ip_hint())

	if main.phone_hub:
		main.phone_hub.stop()
	main.net.leave()
	get_tree().quit(0)
