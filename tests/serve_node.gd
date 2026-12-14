extends Node
## 启动手机手柄服务并保持运行，用于人工在浏览器里打开验证。
## godot --path . --script res://tests/serve_main.gd

var hub


func _ready() -> void:
	var Hub := load("res://scripts/phone/phone_hub.gd")
	hub = Hub.new()
	hub.log_message.connect(func(m): print("[phone] ", m))
	var ok: bool = hub.start(8080, 8081)
	print("")
	print("=========================================")
	print(" phone hub started: ", ok)
	print("")
	print("  Local check (this PC):")
	print("    http://127.0.0.1:8080")
	print("")
	print("  From a phone on the same WiFi:")
	for ip in IP.get_local_addresses():
		if ip.count(".") == 3 and not ip.begins_with("127."):
			print("    http://%s:8080" % ip)
	print("")
	print("  websocket port: 8081")
	print("=========================================")
	print("")


func _process(_d: float) -> void:
	if hub:
		hub.poll(_d)
