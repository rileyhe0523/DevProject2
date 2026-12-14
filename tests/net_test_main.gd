extends SceneTree
## 联机压测入口：主机 + N 个客户端跑同一局，结束打印 tick 与 state_hash。
##
## godot --headless --path . --script res://tests/net_test_main.gd -- host    <port> <ticks> <players>
## godot --headless --path . --script res://tests/net_test_main.gd -- client  <port> <ticks> <players>
## godot --headless --path . --script res://tests/net_test_main.gd -- quitter <port> <ticks> <players>
##
## 期望：除 quitter 外，所有进程打印出相同的 hash。
## 只会跑 tick，不渲染 —— 所以能用极快速度验证同步逻辑。

const Runner := preload("res://tests/net_runner_node.gd")


func _initialize() -> void:
	var n := Node.new()
	n.name = "Runner"
	n.set_script(Runner)
	root.add_child(n)
