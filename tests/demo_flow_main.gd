extends SceneTree

const D := preload("res://tests/demo_flow_node.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "Demo"
	n.set_script(D)
	root.add_child(n)
