extends Node
## Captures report screenshots of the Tahap 4 boss battle in a real window.
## Run:  SHOTS=docs/figures/game godot --path . res://tests/screenshot_runner.tscn
## (GUIDE=heuristic|gemini|jev|off selects the boss's decision-model guide.)
## The three regular encounters are marked as beaten so the BambooKing appears,
## the player walks into it, and the hero side is played by alpha-beta depth 2
## (so heals and shields happen and the boss has to replan). After every boss
## decision two shots are saved: the battle view and the same moment with the
## F1 overlay (PLANNING panel) open.

const MAX_DECISION_SHOTS := 14

var shots_dir: String = OS.get_environment("SHOTS")


func _ready() -> void:
	call_deferred("_start")


func _start() -> void:
	if shots_dir == "":
		shots_dir = ProjectSettings.globalize_path("res://docs/figures/game")
	DirAccess.make_dir_recursive_absolute(shots_dir)
	var tree := get_tree()
	get_parent().remove_child(self)
	tree.root.add_child(self)
	Game.defeated_encounters = {"bamboo_patrol": true, "bomber_squad": true, "bear_den": true}
	Game.party_hp = {}
	Game.ai_config["boss_brain"] = BossBrain.Mode.PLANNER
	# Env GUIDE = off | heuristic | jev | gemini picks the boss's decision-model guide.
	var guide := LlmGuide.BACKEND_NAMES.find(OS.get_environment("GUIDE"))
	if guide >= 0:
		Game.ai_config["boss_guide"] = guide
	tree.change_scene_to_file("res://main.tscn")
	_run()


func wait_frames(n: int) -> void:
	for _i in range(n):
		await get_tree().process_frame


func wait_until(pred: Callable, max_frames: int) -> bool:
	for _i in range(max_frames):
		if pred.call():
			return true
		await get_tree().process_frame
	return false


func shot(file_name: String) -> void:
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.save_png(shots_dir.path_join(file_name))
	print("  shot - " + file_name)


func _run() -> void:
	await wait_until(func(): return get_tree().current_scene != null and get_tree().current_scene.name == "World", 240)
	var world := get_tree().current_scene
	await wait_frames(10)
	var king: Node2D = world.get_node_or_null("Enemies/BambooKing")
	if king == null or not king.visible:
		push_error("BambooKing is not unlocked")
		get_tree().quit(1)
		return
	var region: Rect2i = world.pathfinder.region
	print("  map region (cells): %s, boss cell %s" % [region, Character.world_to_cell(king.global_position)])
	if OS.get_environment("REGION_ONLY") != "":
		get_tree().quit(0)
		return
	var player := get_tree().get_first_node_in_group("player") as Node2D
	player.global_position = king.global_position + Vector2(-56, 0)
	await wait_frames(20)
	await shot("01_overworld_boss.png")

	var in_battle := await wait_until(func(): return get_tree().current_scene is Battle, 1200)
	if not in_battle:
		push_error("the boss never reached the player")
		get_tree().quit(1)
		return
	var battle: Battle = get_tree().current_scene
	await wait_frames(30)
	await shot("02_battle_start.png")

	var hero_ai := MinimaxAI.new()
	hero_ai.side = BattleSim.PLAYER
	hero_ai.depth = 2
	hero_ai.eval_name = "tactical"
	hero_ai.ordering = MinimaxAI.Ordering.HEURISTIC
	var last_seen: BossBrain.Decision = null
	var n := 0
	var guard := 0
	while not battle.battle_over and guard < 20000:
		guard += 1
		await get_tree().process_frame
		if battle.state_machine.is_in(&"PlayerTurn"):
			var phase: Battle.PlayerTurn = battle.state_machine.current_state
			if not phase._busy and phase.stage == Battle.PlayerTurn.Stage.PICK_HERO:
				await wait_frames(10)
				if battle.state_machine.current_state == phase and not phase._busy:
					phase._execute(hero_ai.decide(battle.sim).action)
		elif battle.last_decision != null and battle.last_decision != last_seen:
			last_seen = battle.last_decision
			n += 1
			if n <= MAX_DECISION_SHOTS:
				await wait_frames(4)
				if battle.overlay._root.visible:
					battle.overlay.toggle()
				await shot("10_turn_%02d_battle.png" % n)
				battle.overlay.toggle()
				await wait_frames(2)
				await shot("10_turn_%02d_planning_overlay.png" % n)
				battle.overlay.toggle()
				print("    decision %d: %s" % [n, last_seen.describe(battle.sim)])
	await wait_frames(40)
	await shot("90_battle_result.png")
	print("  winner: %s, %s" % ["player" if battle.victory else "boss", battle.brain.stats_summary()])
	get_tree().quit(0)
