class_name DebugOverlay
extends CanvasLayer
## AI debug overlay (toggle with F1). Shows every root action the NPC
## considered with its score, the node statistics of the last search, running
## totals, live controls for the search settings, and a "compare" button that
## runs all algorithms on the current state to contrast their node counts.

var battle: Battle
var _root: PanelContainer
var _text: RichTextLabel
var _compare_text: RichTextLabel
var _controls: Dictionary = {}
var _total_nodes := 0
var _total_time := 0.0
var _decisions := 0
var _history: Array[String] = []
var _csp_info: Array[String] = []
var _local_info: Array[String] = []
var _plan_info: Array[String] = []


func setup(battle_node: Battle) -> void:
	battle = battle_node


func _ready() -> void:
	layer = 20
	_root = PanelContainer.new()
	_root.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT)
	_root.offset_left = -470
	_root.offset_bottom = 640
	# Wider content (the settings grid) grows to the left, never off-screen.
	_root.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_root.visible = false
	add_child(_root)

	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 8)
	_root.add_child(margin)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	margin.add_child(box)

	var title := Label.new()
	title.text = "AI DEBUG  (F1 to hide)"
	title.add_theme_font_size_override("font_size", 16)
	box.add_child(title)

	var grid := GridContainer.new()
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 6)
	box.add_child(grid)
	_add_option(grid, "Algorithm", "algorithm", MinimaxAI.ALGORITHM_NAMES)
	_add_spin(grid, "Depth", "depth", 1, 8, 1)
	_add_option(grid, "Eval", "eval", BattleEvaluator.EVALUATIONS)
	_add_option(grid, "Personality", "personality", BattleEvaluator.PERSONALITIES)
	_add_option(grid, "Ordering", "ordering", MinimaxAI.ORDERING_NAMES)
	_add_spin(grid, "Node limit", "node_limit", 0, 100000, 50)
	_add_option(grid, "Ultimate", "ultimate_mode", ["auto", "choice"])
	_add_spin(grid, "Hit chance", "hit_chance", 0.3, 1.0, 0.05)
	_add_option(grid, "Target rule", "target_rule", ["weakest", "threat", "toughest", "per_unit"])
	_add_check(grid, "Full targeting", "full_targeting")
	_add_option(grid, "Boss brain", "boss_brain", BossBrain.MODE_NAMES)
	_add_option(grid, "Plan heuristic", "plan_heuristic", BossPlanner.HEURISTIC_NAMES)
	_add_option(grid, "Plan scoring", "plan_scoring", BossPlanner.SCORING_NAMES)
	_add_spin(grid, "Max plan len", "max_plan_length", 1, 8, 1)
	_add_option(grid, "Guide", "boss_guide", LlmGuide.BACKEND_NAMES)
	_add_check(grid, "Self-check", "boss_self_check")
	_add_spin(grid, "Min conf", "guide_min_confidence", 0.0, 1.0, 0.05)
	_add_check(grid, "Monitor", "guide_monitor")

	var compare := Button.new()
	compare.text = "Compare algorithms on current state"
	compare.pressed.connect(compare_now)
	box.add_child(compare)

	_text = RichTextLabel.new()
	_text.bbcode_enabled = true
	_text.fit_content = true
	_text.custom_minimum_size = Vector2(0, 200)
	_text.add_theme_font_size_override("normal_font_size", 13)
	box.add_child(_text)
	_compare_text = RichTextLabel.new()
	_compare_text.bbcode_enabled = true
	_compare_text.fit_content = true
	_compare_text.add_theme_font_size_override("normal_font_size", 13)
	box.add_child(_compare_text)
	_render()


func _add_option(grid: GridContainer, label: String, key: String, names: Array) -> void:
	var l := Label.new()
	l.text = label
	grid.add_child(l)
	var opt := OptionButton.new()
	for n in names:
		opt.add_item(n)
	var current = Game.ai_config[key]
	opt.selected = names.find(current) if current is String else int(current)
	opt.item_selected.connect(func(i):
		Game.ai_config[key] = names[i] if current is String else i
		if battle:
			battle.apply_ai_config())
	grid.add_child(opt)
	_controls[key] = opt


func _add_spin(grid: GridContainer, label: String, key: String, min_v: float, max_v: float, step: float) -> void:
	var l := Label.new()
	l.text = label
	grid.add_child(l)
	var spin := SpinBox.new()
	spin.min_value = min_v
	spin.max_value = max_v
	spin.step = step
	spin.value = Game.ai_config[key]
	spin.value_changed.connect(func(v):
		Game.ai_config[key] = int(v) if step >= 1 else v
		if battle:
			battle.apply_ai_config())
	grid.add_child(spin)
	_controls[key] = spin


func _add_check(grid: GridContainer, label: String, key: String) -> void:
	var l := Label.new()
	l.text = label
	grid.add_child(l)
	var box := CheckBox.new()
	box.button_pressed = Game.ai_config[key]
	box.toggled.connect(func(on):
		Game.ai_config[key] = on
		if battle:
			battle.apply_ai_config())
	grid.add_child(box)
	_controls[key] = box


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode == KEY_F1:
		_root.visible = not _root.visible
		get_viewport().set_input_as_handled()


func toggle() -> void:
	_root.visible = not _root.visible


## Called by the battle after every NPC decision.
func show_result(result: MinimaxAI.SearchResult, sim: BattleSim) -> void:
	_decisions += 1
	_total_nodes += result.nodes
	_total_time += result.time_ms
	var lines: Array[String] = []
	lines.append("[b]Decision %d[/b]  %s" % [_decisions, result.summary()])
	var sorted := result.root_scores.duplicate()
	sorted.sort_custom(func(a, b): return a["score"] > b["score"])
	for entry in sorted:
		var action: BattleAction = entry["action"]
		var chosen := action == result.action
		var score := "%s%.1f" % ["<= " if entry["bound"] else "", entry["score"]]
		var line := "%s  [%s]" % [action.describe(sim), score]
		lines.append(("[color=yellow]> %s[/color]" if chosen else "   %s") % line)
	_history = lines
	_render()


## Called by the battle after every boss decision (Tahap 4).
func show_plan(decision: BossBrain.Decision, sim: BattleSim, brain: BossBrain) -> void:
	var lines: Array[String] = []
	var planner := brain.planner
	lines.append("[b]Boss brain: %s[/b]  (heuristic %s, scoring %s, max len %d)" % [
		brain.mode_name(), planner.heuristic_name(), BossPlanner.SCORING_NAMES[planner.scoring], planner.max_plan_length])
	lines.append("Decision %d: %s  %.1f ms" % [brain.decisions, decision.describe(sim), decision.time_ms])
	var plan := decision.plan
	if plan != null and plan.found:
		var state := PlanModel.from_sim(sim)
		var parts: Array[String] = []
		for i in range(plan.steps.size()):
			var name := plan.steps[i].describe(state)
			if i < decision.step_index:
				parts.append("[color=gray]%s[/color]" % name)
			elif i == decision.step_index:
				parts.append("[color=yellow]> %s[/color]" % name)
			else:
				parts.append(name)
		lines.append("Goal [b]%s[/b] (score %.1f): %s" % [plan.goal.name, plan.score, " -> ".join(parts)])
	if decision.replanned:
		lines.append("[color=orange]Replanned: %s[/color]" % decision.reason)
	lines.append("Self: %s" % brain.self_model.describe(PlanModel.from_sim(sim)))
	for s in brain.self_model.last_surprises:
		lines.append("   [color=gray]%s[/color]" % s)
	if decision.monitor != null:
		var m := decision.monitor
		if m.ok:
			lines.append("[color=cyan]Self-check (%s, %.0f ms): %s -> %s[/color]" % [m.label(), m.latency_ms, m.summary(),
				"rethink" if decision.reason.begins_with("self-check: guide") else "keep plan"])
		else:
			lines.append("[color=red]Self-check failed: %s (plan kept)[/color]" % m.error)
	var advice := decision.advice
	if advice != null:
		if advice.ok:
			var verdict := "agrees with planner"
			if advice.deferred:
				verdict = "unsure, planner's %s kept" % decision.planner_goal
			elif decision.guide_overrode():
				verdict = "over planner's %s" % decision.planner_goal
			lines.append("[color=cyan]Guide (%s, %.0f ms): %s  (%s)[/color]" % [advice.label(), advice.latency_ms,
				advice.summary(), verdict])
			var names := {}
			if plan != null:
				for c in plan.candidates:
					names[c["goal"].id()] = c["goal"].name
			var probs: Array[String] = []
			for id in advice.probabilities:
				probs.append("%s %.2f" % [names.get(id, id), advice.probabilities[id]])
			lines.append("   p: " + ", ".join(probs))
		else:
			lines.append("[color=red]Guide failed: %s (planner's own pick kept)[/color]" % advice.error)
	if plan != null and not plan.candidates.is_empty():
		lines.append("Goals considered:")
		for c in plan.candidates:
			var goal: BossPlanner.Goal = c["goal"]
			if c["found"]:
				lines.append("   %s%s: %d steps, score %.1f, %d expanded" % [
					"> " if plan.found and goal == plan.goal else "", goal.name, c["length"], c["score"], c["expanded"]])
			else:
				lines.append("   %s: %s (%d expanded)" % [goal.name, c["note"], c["expanded"]])
		lines.append("Search: %d goals, %d expanded, %d generated, %.1f ms" % [
			plan.goals_tried, plan.total_expanded, plan.total_generated, plan.total_time_ms])
	lines.append("[i]%s[/i]" % brain.stats_summary())
	_plan_info = lines
	if decision.search != null:
		show_result(decision.search, sim)
	else:
		_render()


func _render() -> void:
	var text := "\n".join(_history)
	if not _plan_info.is_empty():
		text = "[b]PLANNING[/b]\n" + "\n".join(_plan_info) + ("\n\n" + text if not _history.is_empty() else "")
	if not _csp_info.is_empty():
		text += "\n\n[b]CSP[/b]\n" + "\n".join(_csp_info)
	if not _local_info.is_empty():
		text += "\n\n[b]Local Search[/b]\n" + "\n".join(_local_info)
	if _decisions > 0:
		text += "\n[i]Totals: %d decisions, %d nodes, %.1f ms (avg %.0f nodes)[/i]" % [
			_decisions, _total_nodes, _total_time, float(_total_nodes) / _decisions]
	if text.strip_edges() == "":
		text = "[i]No NPC decision yet.[/i]"
	_text.text = text


## Runs every algorithm on a copy of the current state and lists node counts.
func compare_now() -> void:
	if battle == null or battle.sim == null:
		return
	var configs := [
		{"label": "minimax", "algorithm": MinimaxAI.Algorithm.MINIMAX, "ordering": MinimaxAI.Ordering.NONE, "node_limit": 0},
		{"label": "alpha-beta (no ordering)", "algorithm": MinimaxAI.Algorithm.ALPHABETA, "ordering": MinimaxAI.Ordering.NONE, "node_limit": 0},
		{"label": "alpha-beta + ordering", "algorithm": MinimaxAI.Algorithm.ALPHABETA, "ordering": MinimaxAI.Ordering.HEURISTIC, "node_limit": 0},
		{"label": "alpha-beta, budget 100", "algorithm": MinimaxAI.Algorithm.ALPHABETA, "ordering": MinimaxAI.Ordering.HEURISTIC, "node_limit": 100},
	]
	var lines: Array[String] = ["[b]Compare (depth %d, %s)[/b]" % [Game.ai_config["depth"], Game.ai_config["eval"]]]
	for c in configs:
		var ai := battle.make_ai()
		ai.algorithm = c["algorithm"]
		ai.ordering = c["ordering"]
		ai.node_limit = c["node_limit"]
		var sim := battle.sim.clone()
		sim.side_to_move = BattleSim.NPC
		var r := ai.decide(sim)
		lines.append("%s: nodes %d, pruned %d, %.1f ms -> %s (%.1f)%s" % [
			c["label"], r.nodes, r.pruned, r.time_ms, r.action.describe(sim),
			_score_of(r), " [budget]" if r.cutoff else ""])
	_compare_text.text = "\n".join(lines)


func _score_of(r: MinimaxAI.SearchResult) -> float:
	for entry in r.root_scores:
		if entry["action"] == r.action:
			return entry["score"]
	return 0.0
	
func set_csp_info(info: Array[String]) -> void:
	_csp_info = info
	_render()
	
func set_local_info(info: Array[String]) -> void:
	_local_info = info
	_render()
