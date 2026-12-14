extends Node
## 截图/冒烟测试工具：进入单人练习、跑若干帧，并抓图验证渲染。
## godot --path . --script res://tests/shot_main.gd -- <outdir>

var main: Node


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	var outdir: String = args[0] if args.size() > 0 else "user://"
	main = load("res://scenes/Main.tscn").instantiate()
	add_child(main)
	await get_tree().process_frame
	await get_tree().process_frame

	await get_tree().create_timer(0.4).timeout
	_shot(outdir.path_join("01_lobby.png"))

	# 进单人练习
	main._on_solo_pressed()
	await get_tree().create_timer(2.5).timeout
	_shot(outdir.path_join("02_arena.png"))

	# 制造一点战斗：驱动 sim 输入，让它开火并移动
	if main.sim:
		main.sim.push_input(0, main.sim.tick, {"fwd": 1.0, "turn": 0.6, "fire": true})
	await get_tree().create_timer(1.2).timeout
	_shot(outdir.path_join("03_action.png"))

	print("DONE tick=", main.sim.tick if main.sim else -1)
	get_tree().quit(0)


func _shot(path: String) -> void:
	var img := get_viewport().get_texture().get_image()
	img.save_png(path)
	print("saved ", path, " ", img.get_size())
