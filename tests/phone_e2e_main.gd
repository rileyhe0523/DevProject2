extends SceneTree

const T := preload("res://tests/phone_e2e.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "PhoneE2E"
	n.set_script(T)
	root.add_child(n)
