extends SceneTree

const S := preload("res://tests/serve_node.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "Serve"
	n.set_script(S)
	root.add_child(n)
