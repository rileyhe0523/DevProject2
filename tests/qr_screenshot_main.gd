extends SceneTree

const T := preload("res://tests/qr_screenshot_export.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "QrShot"
	n.set_script(T)
	root.add_child(n)
