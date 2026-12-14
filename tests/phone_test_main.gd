extends SceneTree

const T := preload("res://tests/phone_test.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "PhoneTest"
	n.set_script(T)
	root.add_child(n)
