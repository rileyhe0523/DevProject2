extends SceneTree

const Shooter := preload("res://tests/shot_node.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "Shooter"
	n.set_script(Shooter)
	root.add_child(n)
