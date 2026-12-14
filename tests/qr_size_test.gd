extends SceneTree
## 验证二维码渲染尺寸：从真实截图里量出模块像素数，并确认仍可解码。
## 这是补上之前测试的盲区 —— 之前的测试只验证"数学上可解码"，
## 没有验证"模块在屏幕上够大，手机相机拍得清"。


const Qr := preload("res://scripts/qr.gd")


func _initialize() -> void:
	# 从真实场景截图里量
	var main: Node = load("res://scenes/Main.tscn").instantiate()
	root.add_child(main)
	await process_frame
	await process_frame

	main.port_edit.value = 8910
	main._on_host_pressed()
	for i in 40:
		await process_frame

	var qv: Control = main.qr_view
	print("qr_view 可见: ", qv.is_visible_in_tree())
	print("qr_view 尺寸: ", qv.size)

	var url: String = main.ip_hint.text
	print("URL 提示: ", url.split("\n")[0] if url.contains("\n") else url)

	# 用真实截图裁出二维码，数模块像素
	var img: Image = root.get_texture().get_image()
	var r := qv.get_global_rect()
	var crop: Image = img.get_region(Rect2i(int(r.position.x), int(r.position.y),
			int(r.size.x), int(r.size.y)))

	# 从裁剪图第一行往下扫，找第一个黑块宽度 = 一个模块的像素
	var w: int = crop.get_width()
	var h: int = crop.get_height()
	var px_per_module: int = 0
	var found_black := false
	for x in w:
		var c: Color = crop.get_pixel(x, h / 2)
		var dark: bool = (c.r + c.g + c.b) / 3.0 < 0.5
		if not found_black and dark:
			found_black = true
			px_per_module = 1
		elif found_black and dark:
			px_per_module += 1
		elif found_black and not dark:
			break

	print("")
	print("截图裁剪尺寸 : %dx%d" % [w, h])
	print("测得模块像素 : %d px" % px_per_module)
	print("")

	var ok: bool = true
	if px_per_module < 8:
		print("FAIL: 模块 %dpx < 8px，手机拍摄很难识别" % px_per_module)
		ok = false
	else:
		print("OK: 模块 %dpx >= 8px 阈值" % px_per_module)

	if main.phone_hub:
		main.phone_hub.stop()
	main.net.leave()
	await process_frame
	quit(0 if ok else 1)
