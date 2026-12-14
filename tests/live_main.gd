extends SceneTree
## 端到端测试入口：跑真实的 Main.tscn（含大厅 UI、输入、场景切换）。
##
## godot --headless --path . --script res://tests/live_main.gd -- host   <port>
## godot --headless --path . --script res://tests/live_main.gd -- client <port> [addr]

const Runner := preload("res://tests/live_runner_node.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "Runner"
	n.set_script(Runner)
	root.add_child(n)
