extends RefCounted
## Tahap 4 tests: the planning model ([PlanModel]) against the simulation.
## Driven by tests/test_battle.gd (same headless runner).

var failures := 0
var rng := RandomNumberGenerator.new()

const FIXTURE_HP := {"ninja": 40, "flame": 35, "knight": 60, "monk": 35, "giant_bamboo": 150}


func run() -> void:
	rng.seed = 2024
	_test_snapshot_and_grounding()
	_test_effects()
	_test_literals()
	_test_model_matches_sim()
	_test_planner_search()
	_test_planner_goals()
	_test_planner_executes()
	_test_brain()
	_test_self_model()
	_test_guide()
	_test_monitor()


func check(cond: bool, msg: String) -> void:
	if cond:
		print("  ok   - " + msg)
	else:
		failures += 1
		print("  FAIL - " + msg)


# --- Helpers ---------------------------------------------------------------------

func _boss_sim() -> BattleSim:
	var s := BattleSim.create(["ninja", "flame", "knight", "monk"], ["giant_bamboo"])
	for u in s.units:
		if FIXTURE_HP.has(u.data.id):
			u.data.max_hp = FIXTURE_HP[u.data.id]
			u.hp = u.data.max_hp
	s.side_to_move = BattleSim.NPC
	s.full_targeting = true
	return s


func _u(sim: BattleSim, id: String) -> UnitState:
	for u in sim.units:
		if u.data.id == id:
			return u
	return null


func _skill(sim: BattleSim, skill_id: String) -> SkillData:
	for sk in _u(sim, "giant_bamboo").data.skills:
		if sk.id == skill_id:
			return sk
	return null


func _action(sim: BattleSim, skill_id: String, target_ids: Array = []) -> PlanModel.PlanAction:
	var boss := _u(sim, "giant_bamboo")
	var targets: Array[int] = []
	for id in target_ids:
		targets.append(_u(sim, id).index)
	if targets.is_empty():
		var sk := _skill(sim, skill_id)
		match sk.target_mode:
			SkillData.TargetMode.SELF:
				targets.append(boss.index)
			SkillData.TargetMode.ALL_ENEMIES:
				for f in sim.alive_units(BattleSim.PLAYER):
					targets.append(f.index)
	return PlanModel.PlanAction.make(boss.index, _skill(sim, skill_id), targets)


func _ids(actions: Array) -> Array:
	var out := []
	for a in actions:
		out.append(a.id())
	out.sort()
	return out


func _sim_action_ids(sim: BattleSim) -> Array:
	var out := []
	for a in sim.legal_actions(BattleSim.NPC):
		if a.is_pass():
			continue
		var t: PackedStringArray = []
		for i in a.targets:
			t.append(str(i))
		out.append("%s(%s)" % [a.skill.id, ",".join(t)])
	out.sort()
	return out


# --- Tests -------------------------------------------------------------------------

func _test_snapshot_and_grounding() -> void:
	print("[Plan model: state and grounding]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var state := PlanModel.from_sim(sim)
	check(state.actor == boss.index, "from_sim picks the boss as the planning actor (%d)" % state.actor)
	check(state.hp[boss.index] == 150 and state.hp[_u(sim, "monk").index] == 35 and state.potions == 3,
		"snapshot copies HP and potions (%s)" % state.describe())
	var actions := PlanModel.ground_actions(state)
	check(actions.size() == 10, "start: 4 Root Slam + Sap Surge + 4 Bamboo Spear + Harden Bark = 10 grounded actions (%d)" % actions.size())
	check(_ids(actions) == _sim_action_ids(sim), "grounded actions equal BattleSim.legal_actions under full targeting")
	check(PlanModel.applicable(state, _action(sim, "sap_surge")) and not PlanModel.applicable(state, _action(sim, "thorn_storm")),
		"applicable(): Sap Surge yes, Thorn Storm (needs rage + phase 2) no")
	check(PlanModel.holds_in_sim(sim, _action(sim, "harden_bark")), "holds_in_sim checks the real simulation")
	boss.shield = 15
	check(not PlanModel.holds_in_sim(sim, _action(sim, "harden_bark")), "holds_in_sim fails once the real boss is shielded")
	boss.shield = 0
	var again := PlanModel.from_sim(sim)
	check(state.equals(again) and state.key() == again.key(), "equal states have equal keys")
	check(PlanModel.from_sim(state.to_sim()).equals(state), "to_sim() round-trips the abstract state")
	var battle_action := _action(sim, "bamboo_spear", ["monk"]).to_battle_action()
	check(battle_action.unit == boss.index and battle_action.skill.id == "bamboo_spear" and battle_action.targets == [_u(sim, "monk").index],
		"to_battle_action() builds the executable action")


func _test_effects() -> void:
	print("[Plan model: effects]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var monk := _u(sim, "monk")
	var flame := _u(sim, "flame")
	var s0 := PlanModel.from_sim(sim)
	var s1 := PlanModel.apply(s0, _action(sim, "sap_surge"))
	check(s1.has_flag(boss.index, "enraged") and not s0.has_flag(boss.index, "enraged"), "apply() returns a new state; Sap Surge grants enraged without mutating the parent")
	check(s1.ult == 25, "self-buff charges the ultimate in the model too (%d)" % s1.ult)
	check(PlanModel.predicted_damage(s1, _skill(sim, "bamboo_spear"), monk.index) == 24
		and PlanModel.predicted_damage(s1, _skill(sim, "bamboo_spear"), flame.index) == 12,
		"predicted_damage: enraged 24 on Monk, halved to 12 on Flame (Fire beats Wind)")
	var s2 := PlanModel.apply(s1, _action(sim, "bamboo_spear", ["monk"]))
	check(s2.hp[monk.index] == 11 and not s2.has_flag(boss.index, "enraged"), "Bamboo Spear: Monk 35 -> 11 and the rage is spent")
	check(_ids(PlanModel.ground_actions(s2)).has("sap_surge(%d)" % boss.index), "Sap Surge is applicable again after the rage is spent")
	# Phase 2 after the turn boundaries, then Thorn Storm with burn ticks.
	var s3 := s2.clone()
	s3.hp[boss.index] = 60
	s3 = PlanModel.apply(s3, _action(sim, "sap_surge"))
	check(s3.has_flag(boss.index, "phase2"), "the boss's next turn start sets phase2 below 50% HP")
	var storm := _action(sim, "thorn_storm")
	check(PlanModel.applicable(s3, storm), "Thorn Storm becomes applicable (enraged + phase2)")
	var s4 := PlanModel.apply(s3, storm)
	check(s4.hp[monk.index] == 11 - 6 - 2 and s4.burn[monk.index] == 1, "Thorn Storm then the hero burn tick: Monk 11 -> 5 -> 3, burn 2 -> 1 (hp %d burn %d)" % [s4.hp[monk.index], s4.burn[monk.index]])
	check(s4.hp[flame.index] == 35 - 3 - 2, "Flame takes 3 (halved) + 2 burn (hp %d)" % s4.hp[flame.index])
	# Kill, shield absorb, boss burn tick and Regrow.
	var s5 := s4.clone()
	s5.ult = 0  # a full bar would leave only the ultimate (AUTO mode)
	s5.hp[monk.index] = 3
	s5.shield[monk.index] = 4
	s5 = PlanModel.apply(s5, _action(sim, "root_slam", ["monk"]))
	check(s5.hp[monk.index] == 0 and s5.burn[monk.index] == 0 and not s5.is_alive(monk.index), "6 damage through 4 shield kills Monk at 3 HP and clears the burn")
	check(not s5.alive_units(BattleSim.PLAYER).has(monk.index) and _ids(PlanModel.ground_actions(s5)).has("root_slam(%d)" % flame.index)
		and not _ids(PlanModel.ground_actions(s5)).has("root_slam(%d)" % monk.index), "dead heroes are no longer targets")
	var s6 := s5.clone()
	s6.burn[boss.index] = 2
	s6 = PlanModel.apply(s6, _action(sim, "regrow"))
	check(s6.hp[boss.index] == 60 + 25 - 2 and s6.burn[boss.index] == 1 and s6.potions == 2 and s6.has_flag(boss.index, "used_regrow"),
		"Regrow heals 25, drinks a potion, then the boss's own burn ticks (hp %d)" % s6.hp[boss.index])
	check(not PlanModel.applicable(s6, _action(sim, "regrow")), "Regrow is spent in the model")
	var s7 := s0.clone()
	s7.ult = 100
	check(_ids(PlanModel.ground_actions(s7)) == ["bamboo_fury(%s)" % ",".join(PackedStringArray(["0", "1", "2", "3"]))], "AUTO ultimate mode: a full bar leaves only Bamboo Fury (%s)" % str(_ids(PlanModel.ground_actions(s7))))
	var s8 := PlanModel.apply(s7, PlanModel.ground_actions(s7)[0])
	check(s8.ult == 0 and s8.hp[monk.index] == 35 - 8, "the ultimate empties the bar and hits everyone (monk %d)" % s8.hp[monk.index])


func _test_literals() -> void:
	print("[Plan model: literals]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var monk := _u(sim, "monk")
	var s := PlanModel.from_sim(sim)
	check(s.holds("alive(%d)" % monk.index) and not s.holds("dead(%d)" % monk.index), "alive/dead literals")
	check(s.holds("not enraged(%d)" % boss.index) and s.holds("!burning(%d)" % monk.index), "negation with 'not ' and '!'")
	var parsed := PlanModel.parse_literal(" not low_hp(4) ")
	check(parsed["neg"] and parsed["pred"] == "low_hp" and parsed["unit"] == 4, "parse_literal splits negation, predicate and unit")
	var goal := ["dead(%d)" % monk.index, "enraged(%d)" % boss.index]
	check(s.unsatisfied(goal) == 2, "goal-count: 2 unsatisfied literals")
	var s2 := PlanModel.apply(s, _action(sim, "sap_surge"))
	check(s2.unsatisfied(goal) == 1 and not s2.holds_all(goal), "goal-count drops to 1 after Sap Surge")
	s2.hp[monk.index] = 0
	check(s2.holds_all(goal), "holds_all once Monk is dead and the boss enraged")
	check(s2.holds("low_hp(%d)" % monk.index) and s2.holds("not low_hp(%d)" % boss.index), "low_hp literal follows the HP ratio")


## Randomised fidelity: from many perturbed positions, the model's applicable
## actions must equal the simulation's legal actions and apply() must predict
## the simulation exactly when the player passes.
func _test_model_matches_sim() -> void:
	print("[Plan model vs BattleSim]")
	var walks := 150
	var steps := 0
	var mismatched_actions := 0
	var mismatched_states := 0
	var first_error := ""
	var used_skills := {}
	for w in range(walks):
		var sim := _boss_sim()
		var boss := _u(sim, "giant_bamboo")
		for u in sim.alive_units(BattleSim.PLAYER):
			u.hp = rng.randi_range(1, u.data.max_hp)
			u.burn = rng.randi_range(0, 2)
			u.shield = 10 if rng.randf() < 0.2 else 0
		boss.hp = rng.randi_range(20, boss.data.max_hp)
		boss.burn = rng.randi_range(0, 2)
		boss.shield = 15 if rng.randf() < 0.3 else 0
		boss.ult = 25 * rng.randi_range(0, 4)
		if rng.randf() < 0.3:
			boss.set_flag("enraged")
		if boss.hp_ratio() < 0.5 and rng.randf() < 0.5:
			boss.set_flag("phase2")
		sim.potions[BattleSim.NPC] = rng.randi_range(0, 3)
		var state := PlanModel.from_sim(sim)
		for step in range(6):
			if sim.is_terminal():
				break
			var actions := PlanModel.ground_actions(state)
			if _ids(actions) != _sim_action_ids(sim):
				mismatched_actions += 1
				if first_error == "":
					first_error = "actions differ at %s: model %s vs sim %s" % [sim.describe(), str(_ids(actions)), str(_sim_action_ids(sim))]
				break
			if actions.is_empty():
				break
			var action: PlanModel.PlanAction = actions[rng.randi_range(0, actions.size() - 1)]
			used_skills[action.skill.id] = true
			var predicted := PlanModel.apply(state, action)
			sim.apply(action.to_battle_action(), 1)
			sim.apply(BattleAction.pass_action())
			var actual := PlanModel.from_sim(sim, boss.index)
			steps += 1
			if not predicted.equals(actual):
				mismatched_states += 1
				if first_error == "":
					first_error = "state differs after %s:\n    predicted %s\n    actual    %s" % [action.id(), predicted.key(), actual.key()]
				break
			state = actual
	check(mismatched_actions == 0, "applicable actions match legal actions on every visited state (%d steps)" % steps)
	check(mismatched_states == 0, "apply() predicts BattleSim exactly with a passing player (%d steps)" % steps)
	check(used_skills.size() == 7, "the walks exercised all 7 boss skills: %s" % str(used_skills.keys()))
	if first_error != "":
		print("    first mismatch: " + first_error)


# --- Planner -----------------------------------------------------------------------

func _planner(h: BossPlanner.Heuristic = BossPlanner.Heuristic.DAMAGE, max_len: int = 4) -> BossPlanner:
	var p := BossPlanner.new()
	p.heuristic = h
	p.max_plan_length = max_len
	return p


func _kill_goal(sim: BattleSim, hero_id: String) -> BossPlanner.Goal:
	var h := _u(sim, hero_id)
	return BossPlanner.Goal.make("Kill " + h.display_name(), "kill", ["dead(%d)" % h.index], h.index)


func _plan_ids(r: BossPlanner.PlanResult) -> Array:
	var out := []
	for a in r.steps:
		out.append(a.skill.id)
	return out


func _test_planner_search() -> void:
	print("[Planner: search]")
	# Monk at 22 HP: two calm Spears (20) fall short, Sap Surge -> Spear (24) kills.
	var sim := _boss_sim()
	var monk := _u(sim, "monk")
	var boss := _u(sim, "giant_bamboo")
	monk.hp = 22
	var state := PlanModel.from_sim(sim)
	var goal := _kill_goal(sim, "monk")
	var p := _planner()
	check(p.lower_bound(state, goal) == 1, "DAMAGE bound: 22 HP / (24 + burn 2) -> 1 action (%d)" % p.lower_bound(state, goal))
	var r := p.plan_for(state, goal)
	check(r.found and _plan_ids(r) == ["sap_surge", "bamboo_spear"] and r.steps[1].targets == [monk.index],
		"A* finds the setup chain Sap Surge -> Bamboo Spear(Monk): %s" % r.describe(state))
	check(r.end_state.holds("dead(%d)" % monk.index) and r.end_state.hp[monk.index] == 0, "the plan's end state has Monk dead")
	check(r.expanded > 0 and r.generated >= r.expanded and r.time_ms >= 0.0, "search statistics recorded (%s)" % r.summary())

	var results := {}
	for h in [BossPlanner.Heuristic.NONE, BossPlanner.Heuristic.GOAL_COUNT, BossPlanner.Heuristic.DAMAGE]:
		var ph := _planner(h)
		ph.prune_unreachable = false
		results[h] = ph.plan_for(state, goal)
	check(results[BossPlanner.Heuristic.NONE].found and results[BossPlanner.Heuristic.NONE].length() == 2
		and results[BossPlanner.Heuristic.GOAL_COUNT].length() == 2 and results[BossPlanner.Heuristic.DAMAGE].length() == 2,
		"every heuristic returns an optimal 2-step plan (uniform cost / goal-count / damage)")
	check(results[BossPlanner.Heuristic.DAMAGE].expanded <= results[BossPlanner.Heuristic.NONE].expanded,
		"the damage heuristic expands no more nodes than uniform cost (%d <= %d)" % [results[BossPlanner.Heuristic.DAMAGE].expanded, results[BossPlanner.Heuristic.NONE].expanded])
	var r2 := _planner().plan_for(state, goal)
	check(_plan_ids(r2) == _plan_ids(r), "planning is deterministic")

	# Depth bound and unreachable goals.
	check(not _planner(BossPlanner.Heuristic.DAMAGE, 1).plan_for(state, goal).found, "max_plan_length 1 cannot kill Monk at 22 HP")
	var knight_goal := _kill_goal(sim, "knight")
	check(p.lower_bound(state, knight_goal) == 3, "DAMAGE bound for Knight at 60 HP: 3 actions (%d)" % p.lower_bound(state, knight_goal))
	var rk := p.plan_for(state, knight_goal)
	check(not rk.found and rk.note == "no plan within bound" and rk.expanded > 0,
		"Knight at 60 HP: the loose bound admits the search, which proves no 4-step plan exists (%s, %d expanded)" % [rk.note, rk.expanded])
	var rk1 := _planner(BossPlanner.Heuristic.DAMAGE, 2).plan_for(state, knight_goal)
	check(not rk1.found and rk1.note == "unreachable within bound" and rk1.expanded == 0,
		"with max_plan_length 2 the bound prunes Knight at the root without expanding (%s)" % rk1.note)
	var pk := _planner()
	pk.prune_unreachable = false
	pk.node_limit = 300
	var rk2 := pk.plan_for(state, knight_goal)
	check(not rk2.found and rk2.note == "node limit" and rk2.expanded == 300, "without pruning the node limit stops the search (%s, %d)" % [rk2.note, rk2.expanded])
	var already := BossPlanner.Goal.make("x", "x", ["alive(%d)" % monk.index])
	check(not p.plan_for(state, already).found and p.plan_for(state, already).note == "already satisfied", "a goal that already holds yields no plan")

	# Burn every hero: Sap Surge (boundary sets phase 2) -> Thorn Storm.
	boss.hp = 60
	state = PlanModel.from_sim(sim)
	var burn_goal: BossPlanner.Goal = null
	for g in p.candidate_goals(state):
		if g.kind == "burn_all":
			burn_goal = g
	var rb := p.plan_for(state, burn_goal)
	check(rb.found and _plan_ids(rb) == ["sap_surge", "thorn_storm"], "burn-all goal: Sap Surge -> Thorn Storm once phase 2 is reached (%s)" % rb.describe(state))
	# Recover: Regrow alone, impossible without potions.
	var recover := BossPlanner.Goal.make("Recover", "recover", ["not low_hp(%d)" % boss.index])
	check(_plan_ids(p.plan_for(state, recover)) == ["regrow"], "recover goal: Regrow in one step")
	sim.potions[BattleSim.NPC] = 0
	check(not p.plan_for(PlanModel.from_sim(sim), recover).found, "recover is impossible without potions")


func _test_planner_goals() -> void:
	print("[Planner: goals and selection]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var monk := _u(sim, "monk")
	var state := PlanModel.from_sim(sim)
	var p := _planner()
	var goals := p.candidate_goals(state)
	var kinds := []
	for g in goals:
		kinds.append(g.kind)
	check(kinds.count("kill") == 4 and kinds.has("burn_all") and kinds.has("fortify") and not kinds.has("recover"),
		"at full HP: 4 kill goals, burn-all, fortify, no recover (%s)" % str(kinds))
	check(goals[0].target == monk.index, "the healer is the first kill candidate (%s)" % goals[0].name)
	var fortify: BossPlanner.Goal = null
	for g in goals:
		if g.kind == "fortify":
			fortify = g
	check(fortify.literals.size() == 2 and fortify.literals.has("shielded(%d)" % boss.index) and fortify.literals.has("enraged(%d)" % boss.index),
		"fortify = shield + every status the boss can grant (%s)" % str(fortify.literals))
	var rf := p.plan_for(state, fortify)
	check(rf.found and rf.length() == 2 and _plan_ids(rf).has("harden_bark") and _plan_ids(rf).has("sap_surge"), "fortify plan: Harden Bark + Sap Surge (%s)" % rf.describe(state))

	# decide(): a reachable kill beats fortifying.
	monk.hp = 22
	state = PlanModel.from_sim(sim)
	var d := p.decide(state)
	check(d.found and d.goal.kind == "kill" and d.goal.target == monk.index, "decide() (gain per action) picks the 2-step kill of Monk (%s)" % d.describe(state))
	var pe := _planner()
	pe.scoring = BossPlanner.Scoring.END_VALUE
	var de := pe.decide(state)
	check(de.found and de.goal.kind == "kill" and de.goal.target != monk.index and de.length() == 4,
		"end-value scoring prefers the 4-step kill of a bigger hero instead (%s)" % de.describe(state))
	check(d.candidates.size() == goals.size() and d.goals_tried == goals.size() and d.total_expanded >= d.expanded,
		"decide() reports every goal tried (%d) with aggregated statistics" % d.candidates.size())
	var found_count := 0
	for c in d.candidates:
		if c["found"]:
			found_count += 1
	check(found_count >= 2, "several goals had plans; the best score won (%d found, best %.1f)" % [found_count, d.score])

	# No kill reachable: a non-kill goal is chosen.
	for u in sim.alive_units(BattleSim.PLAYER):
		u.hp = u.data.max_hp
		u.data.max_hp = 200
		u.hp = 200
	state = PlanModel.from_sim(sim)
	var d2 := p.decide(state)
	check(d2.found and d2.goal.kind != "kill", "with no kill in reach the boss picks %s" % d2.goal.name)

	# Nothing reachable at all: found = false, fallback expected.
	var p1 := _planner(BossPlanner.Heuristic.DAMAGE, 0)
	var d3 := p1.decide(state)
	check(not d3.found and d3.note == "no goal reachable" and d3.candidates.size() == goals.size(), "max_plan_length 0: no goal reachable, candidates still listed")


## Plans are executable: replaying the steps on the real simulation with a
## passing player satisfies the goal, and every step passes holds_in_sim.
func _test_planner_executes() -> void:
	print("[Planner: plans are executable]")
	var walks := 40
	var plans := 0
	var invalid_steps := 0
	var unmet_goals := 0
	var p := _planner()
	for w in range(walks):
		var sim := _boss_sim()
		var boss := _u(sim, "giant_bamboo")
		for u in sim.alive_units(BattleSim.PLAYER):
			u.hp = rng.randi_range(5, u.data.max_hp)
		boss.hp = rng.randi_range(30, boss.data.max_hp)
		if rng.randf() < 0.3:
			boss.set_flag("enraged")
		var d := p.decide(PlanModel.from_sim(sim))
		if not d.found:
			continue
		plans += 1
		for step in d.steps:
			if not PlanModel.holds_in_sim(sim, step):
				invalid_steps += 1
				break
			sim.apply(step.to_battle_action(), 1)
			sim.apply(BattleAction.pass_action())
		if not PlanModel.from_sim(sim, boss.index).holds_all(d.goal.literals):
			unmet_goals += 1
	check(plans > 0 and invalid_steps == 0, "every plan step is applicable on the real simulation when replayed (%d plans)" % plans)
	check(unmet_goals == 0, "replaying a plan with a passing player achieves its goal (%d plans)" % plans)


# --- Brain: execute / monitor / replan -----------------------------------------------

func _brain(mode: BossBrain.Mode = BossBrain.Mode.PLANNER, max_len: int = 4) -> BossBrain:
	var b := BossBrain.new()
	b.mode = mode
	b.planner.max_plan_length = max_len
	b.fallback = MinimaxAI.new()
	b.fallback.side = BattleSim.NPC
	b.fallback.depth = 2
	b.fallback.eval_name = "tactical"
	return b


func _player_passes(sim: BattleSim) -> void:
	sim.apply(BattleAction.pass_action())


func _test_brain() -> void:
	print("[Brain: execution monitoring]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var monk := _u(sim, "monk")
	monk.hp = 22
	var brain := _brain()

	var d1 := brain.decide(sim)
	check(d1.source == "plan" and d1.replanned and d1.reason == "no plan" and d1.action.skill.id == "sap_surge",
		"first turn: plans and plays step 1 (%s)" % d1.describe(sim))
	check(d1.plan.goal.target == monk.index and d1.remaining.size() == 1 and d1.step_index == 0, "the plan is Kill Monk with one step left")
	sim.apply(d1.action, 1)
	_player_passes(sim)
	var d2 := brain.decide(sim)
	check(d2.source == "plan" and not d2.replanned and d2.action.skill.id == "bamboo_spear" and d2.action.targets == [monk.index],
		"second turn: continues the plan without replanning (%s)" % d2.describe(sim))
	check(brain.steps_continued == 1 and brain.replans == 0, "continuation counted, no stale replan")
	sim.apply(d2.action, 1)
	_player_passes(sim)
	check(not monk.is_alive(), "Monk is dead after the plan")
	var d3 := brain.decide(sim)
	check(d3.replanned and d3.reason == "plan finished" and d3.action != null and not d3.action.is_pass(), "after the plan ends the brain plans again (%s)" % d3.reason)

	# Plan monitoring: the player heals Monk, the old plan no longer kills.
	sim = _boss_sim()
	boss = _u(sim, "giant_bamboo")
	monk = _u(sim, "monk")
	monk.hp = 22
	brain = _brain()
	var e1 := brain.decide(sim)
	sim.apply(e1.action, 1)
	_player_passes(sim)
	monk.hp = 35  # healed by the player
	var e2 := brain.decide(sim)
	check(e2.replanned and e2.reason == "goal unreachable by plan" and brain.replans == 1,
		"replans when the remaining steps no longer reach the goal (%s)" % e2.reason)
	check(PlanModel.holds_in_sim(sim, PlanModel.PlanAction.make(boss.index, e2.action.skill, e2.action.targets)), "the new action is applicable")

	# Action monitoring: a precondition breaks (boss already shielded).
	sim = _boss_sim()
	boss = _u(sim, "giant_bamboo")
	for u in sim.alive_units(BattleSim.PLAYER):
		u.data.max_hp = 200
		u.hp = 200
	brain = _brain()
	var f1 := brain.decide(sim)
	check(f1.plan.goal.kind == "fortify", "no kill in reach: the boss fortifies (%s)" % f1.describe(sim))
	sim.apply(f1.action, 1)
	_player_passes(sim)
	var next_skill: String = f1.remaining[0].skill.id if not f1.remaining.is_empty() else ""
	if next_skill == "harden_bark":
		boss.shield = 15
	else:
		boss.set_flag("enraged")
	var f2 := brain.decide(sim)
	check(f2.replanned and (f2.reason.begins_with("precondition failed") or f2.reason.begins_with("goal reached")),
		"a broken precondition or an already reached goal triggers replanning (%s)" % f2.reason)

	# Fallback, pass, hybrid, minimax.
	var g := _brain(BossBrain.Mode.PLANNER, 0)
	var gd := g.decide(_boss_sim())
	check(gd.source == "fallback" and gd.search != null and not gd.action.is_pass() and g.fallbacks == 1, "no reachable goal: minimax fallback decides (%s)" % gd.describe(_boss_sim()))
	var stunned := _boss_sim()
	_u(stunned, "giant_bamboo").stun = 1
	var pd := _brain().decide(stunned)
	check(pd.source == "pass" and pd.action.is_pass(), "a stunned boss passes")
	var h := _brain(BossBrain.Mode.HYBRID)
	var hsim := _boss_sim()
	_u(hsim, "monk").hp = 22
	var hd := h.decide(hsim)
	var first_steps := []
	for c in hd.plan.candidates:
		if c["found"]:
			first_steps.append(c["steps"][0].id())
	check(hd.source == "hybrid" and hd.search != null and hd.search.root_scores.size() <= first_steps.size() and hd.search.root_scores.size() >= 1,
		"hybrid: minimax chooses among the candidate plans' first steps (%d roots from %d plans)" % [hd.search.root_scores.size(), first_steps.size()])
	var m := _brain(BossBrain.Mode.MINIMAX)
	check(m.decide(_boss_sim()).source == "minimax", "minimax mode uses the plain search")
	check(brain.history.size() == 2 and brain.stats_summary().length() > 0, "history and summary are kept")


# --- Self-awareness and the LLM guide ------------------------------------------------

func _brain_with_self_check() -> BossBrain:
	var b := _brain()
	b.self_check = true
	return b


func _test_self_model() -> void:
	print("[Self-model: prediction errors, estimates, self-check]")
	var sim := _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var ninja := _u(sim, "ninja")
	var knight := _u(sim, "knight")
	ninja.hp = 30
	knight.hp = 40
	var brain := _brain_with_self_check()
	var sm := brain.self_model
	var d1 := brain.decide(sim)
	check(sm.rounds == 1 and sm.damage_history.is_empty() and sm.last_surprises.is_empty(), "first turn: observed, nothing to compare yet")
	sim.apply(d1.action, 1)
	# The heroes fight back instead of passing: 12 damage to the boss and a 5 HP heal.
	var healed := knight if d1.action.targets.has(ninja.index) else ninja
	boss.hp -= 12
	healed.hp += 5
	_player_passes(sim)
	var d2 := brain.decide(sim)
	check(sm.damage_history == [12] and is_equal_approx(sm.damage_rate(), 12.0), "the boss notices 12 damage its model did not predict (%s)" % str(sm.damage_history))
	check(sm.hero_gains.get(healed.index, 0) == 5 and sm.last_surprises.size() == 2,
		"and the 5 HP %s gained beyond the prediction (%s)" % [healed.display_name(), " | ".join(sm.last_surprises)])
	var state := PlanModel.from_sim(sim)
	var eff := boss.hp + boss.shield
	check(sm.rounds_to_live(state) == ceili(eff / 12.0), "rounds to live = effective HP / damage rate (%d)" % sm.rounds_to_live(state))
	check(sm.summary(state)["damage_taken_per_round"] == 12.0 and sm.accuracy(state)["hero_recovery_beyond_model"].has(healed.display_name()),
		"the summaries carry the estimates for the guide")
	sim.apply(d2.action, 1)
	boss.stun = 1
	_player_passes(sim)
	var d3 := brain.decide(sim)
	check(d3.source == "pass" and sm.stuns == 1 and sm.last_surprises.has("I am stunned and lose this turn") and sm.stun_rate() > 0.0,
		"a stunned turn is counted as a lost turn")

	# Self-check: the boss drops below 50 % HP while a plan is running.
	for self_check in [true, false]:
		sim = _boss_sim()
		boss = _u(sim, "giant_bamboo")
		boss.hp = 90
		brain = _brain()
		brain.self_check = self_check
		var e1 := brain.decide(sim)
		if e1.remaining.is_empty():
			check(false, "the first plan has more than one step (%s)" % e1.describe(sim))
			continue
		sim.apply(e1.action, 1)
		boss.hp = 60
		_player_passes(sim)
		var e2 := brain.decide(sim)
		if self_check:
			var kinds := []
			for c in e2.plan.candidates:
				kinds.append(c["goal"].kind)
			check(e2.replanned and e2.reason == "self-check: I fell below 50% HP" and brain.self_checks == 1 and brain.self_model.plans_rethought == 1,
				"self-check: falling below 50%% HP makes the boss rethink its plan (%s)" % e2.reason)
			check(kinds.has("recover"), "and the rethink weighs Recover, which the old plan never considered (%s)" % str(kinds))
		else:
			check(not e2.reason.begins_with("self-check"), "without self-check the stale-free plan simply continues (%s)" % e2.describe(sim))

	# The guide's self-assessment is kept and shows up in later reports.
	sm = BossSelfModel.new()
	sm.record_assessment(-1.0, -1.0)
	check(sm.assessment.is_empty(), "no assessment is recorded when no yes/no question was answered")
	sm.record_assessment(0.724, 0.31)
	var st := PlanModel.from_sim(_boss_sim())
	check(sm.assessment["danger"] == 0.72 and sm.assessment["defend"] == 0.31 and sm.summary(st)["last_self_assessment"]["danger"] == 0.72,
		"the decision model's danger / defend probabilities are kept for later reports")


## A decision-API response: same answer shapes for Jev and Gemini, only
## the usage field names differ.
func _decision_reply(probs: Dictionary, danger := 0.2, defend := 0.1, gemini := false) -> String:
	var best := ""
	for id in probs:
		if best == "" or probs[id] > probs[best]:
			best = id
	var answers := {
		"goal": {"type": "choice", "choice": best, "confidence": probs[best], "probabilities": probs},
		"danger": {"type": "noul", "noul": danger},
		"defend": {"type": "noul", "noul": defend},
	}
	if gemini:
		return JSON.stringify({"answers": answers, "usage": {"total_input_tokens": 1200, "total_output_tokens": 0, "total_tokens": 1200}})
	return JSON.stringify({"model": "jev-1.14.0", "answers": answers, "usage": {"input_tokens": 1100, "output_tokens": 9}})


func _test_guide() -> void:
	print("[Decision-model guide: goals, state, requests, answers, stance, heuristic]")
	var sim := _boss_sim()
	var monk := _u(sim, "monk")
	monk.hp = 22
	var state := PlanModel.from_sim(sim)
	var p := _planner()
	var result := p.decide(state)
	var ids := []
	var found_ids: Array[String] = []
	for c in result.candidates:
		ids.append(c["goal"].id())
		if c["found"]:
			found_ids.append(c["goal"].id())
	var unique := {}
	for id in ids:
		unique[id] = true
	check(unique.size() == ids.size() and ids.has("kill_%d" % monk.index) and ids.has("burn_all") and ids.has("fortify"),
		"every candidate goal has a stable unique id (%s)" % str(ids))

	var other_id := ""
	for id in found_ids:
		if id != result.goal.id() and other_id == "":
			other_id = id
	var alt := p.choose(result, other_id)
	check(alt != result and alt.found and alt.goal.id() == other_id and alt.length() > 0 and alt.end_state != null and alt.candidates == result.candidates,
		"choose() switches to another goal's verified plan (%s)" % alt.describe(state))
	check(p.choose(result, "kill_99") == result and p.choose(result, result.goal.id()) == result,
		"an unknown id or the planner's own goal keeps the planner's plan")

	var jev := LlmGuide.new()
	jev.backend = LlmGuide.Backend.JEV
	jev.api_key = "test-key"
	var brief := jev.build_brief(state, result, BossSelfModel.new(), "", "no plan")
	var cands: Array = brief["candidates"]
	check(cands.size() == found_ids.size() and cands[0]["planner_rank"] == 1 and cands[0]["id"] == result.goal.id()
		and brief["unreachable_goals"].size() == ids.size() - found_ids.size(),
		"state: goals with a plan, ranked by utility (top = planner's pick), the rest listed as unreachable")
	var monk_entry: Dictionary = {}
	for h in brief["heroes"]:
		if h["name"] == "Monk":
			monk_entry = h
	check(monk_entry.get("hp", 0) == 22 and str(monk_entry.get("abilities", [])).contains("Heal"), "state: heroes with HP and their abilities (Monk can heal)")
	var locks := {}
	for sk in brief["your_skills"]:
		locks[sk["name"]] = sk.get("locked_because", "")
	check(locks.get("Regrow", "") == "only below 50% HP" and locks.get("Thorn Storm", "") == "needs enraged, phase2" and locks.get("Root Slam", "x") == "",
		"state: the boss knows which of its skills are locked and why (%s)" % str(locks))
	var kill_monk: Dictionary = {}
	for c in cands:
		if c["id"] == "kill_%d" % monk.index:
			kill_monk = c
	check(kill_monk.get("predicted_outcome", []).has("Monk dies") and kill_monk.get("kind", "") == "kill" and brief["you"]["rounds_to_live"] == BossSelfModel.SAFE_ROUNDS,
		"state: each plan's kind and predicted outcome, the boss's rounds to live (%s)" % str(kill_monk.get("predicted_outcome", [])))

	# Requests: one call, three atomic questions.
	var body := jev.request_body(brief)
	var q: Dictionary = body["questions"]
	check(jev.request_url() == "https://api.typesafe.ai/v1/systemone" and body["model"] == "jev-1.14.0" and body["state"] == brief
		and q["goal"]["type"] == "choice" and q["goal"]["criteria"].keys() == Array(found_ids)
		and q["danger"]["type"] == "noul" and q["defend"]["criteria"].has("true"),
		"Jev request: state object + goal choice over planned goals + danger/defend yes/no questions")
	check(str(q["goal"]["criteria"]["kill_%d" % monk.index]).contains("Monk dies") and not JSON.stringify(body).contains("test-key"),
		"each option describes its plan and outcome; the key never goes into the body")
	check(jev.request_headers().has("Authorization: Bearer test-key"), "Jev auth: bearer token")
	var gem := LlmGuide.new()
	gem.backend = LlmGuide.Backend.GEMINI
	gem.api_key = "g-key"
	var gbody := gem.request_body(brief)
	check(gem.request_url() == "https://generativelanguage.googleapis.com/v1beta/decisions" and gbody["model"] == "gemini-decision-1"
		and gbody["input"] is String and str(gbody["input"]).contains(result.goal.id()) and not gbody.has("state")
		and gbody["questions"]["danger"]["criteria"].has("true_description") and gem.request_headers().has("x-goog-api-key: g-key"),
		"Gemini request: report as text input, Gemini's yes/no criteria names, x-goog-api-key")
	var nokey := LlmGuide.new()
	nokey.backend = LlmGuide.Backend.GEMINI
	nokey.read_env_key = false
	check(nokey.credentials_problem() == "GEMINI_API_KEY is not set" and nokey.request_headers().size() == 1, "without a key the guide reports which env var is missing")

	# Answers.
	var cids := LlmGuide.candidate_ids(brief)
	var probs := {}
	for id in cids:
		probs[id] = 0.1 / (cids.size() - 1)
	probs[cids[-1]] = 0.9
	var a := LlmGuide.parse_response(200, _decision_reply(probs, 0.72, 0.1), cids)
	check(a.ok and a.model_choice == cids[-1] and is_equal_approx(a.danger, 0.72) and is_equal_approx(a.defend, 0.1)
		and a.input_tokens == 1100 and a.model == "jev-1.14.0" and a.probabilities.size() == cids.size(),
		"Jev answer: choice, probabilities, danger/defend and usage are read")
	var ga := LlmGuide.parse_response(200, _decision_reply(probs, 0.3, 0.2, true), cids)
	check(ga.ok and ga.input_tokens == 1200 and ga.model_choice == cids[-1], "Gemini answer: same shapes, Gemini's usage field")
	check(LlmGuide.parse_response(200, _decision_reply({"kill_99": 1.0}), cids).error == "goal 'kill_99' is not a candidate", "a goal outside the candidates is rejected")
	check(LlmGuide.parse_response(200, JSON.stringify({"answers": {}}), cids).error == "no answer to the goal question", "a missing goal answer is a failure")
	check(LlmGuide.parse_response(422, JSON.stringify({"detail": [{"loc": ["body", "questions"], "msg": "field required", "type": "missing"}]}), cids).error == "HTTP 422: field required",
		"Jev validation errors keep the message")
	check(LlmGuide.parse_response(400, JSON.stringify({"error": {"code": "safety", "message": "blocked"}}), cids).error == "HTTP 400: blocked",
		"Gemini errors keep the message")
	check(not LlmGuide.parse_response(200, "<html>bad gateway</html>", cids).ok, "a non-JSON body is a failure")

	# Combining the answers: stance filter and confidence threshold.
	var kinds := {}
	for c in cands:
		kinds[c["id"]] = c["kind"]
	var fort_id := ""
	var kill_id := ""
	for id in cids:
		if kinds[id] == "fortify":
			fort_id = id
		elif kill_id == "" and kinds[id] == "kill":
			kill_id = id
	var mixed := {}
	for id in cids:
		mixed[id] = 0.0
	mixed[kill_id] = 0.55
	mixed[fort_id] = 0.45
	var attack := LlmGuide.parse_response(200, _decision_reply(mixed, 0.2, 0.1), cids)
	jev.resolve(attack, brief)
	check(attack.stance == "attack" and attack.goal_id == kill_id and is_equal_approx(attack.confidence, 1.0) and not attack.deferred,
		"stance attack: the best attacking goal is picked (%s)" % attack.summary())
	var defend := LlmGuide.parse_response(200, _decision_reply(mixed, 0.8, 0.7), cids)
	jev.resolve(defend, brief)
	check(defend.stance == "defend" and defend.goal_id == fort_id and defend.model_choice == kill_id,
		"stance defend: the defensive goal wins although the choice question preferred %s (%s)" % [kill_id, defend.summary()])
	var flat := {}
	for id in cids:
		flat[id] = 1.0 / cids.size()
	var unsure := LlmGuide.parse_response(200, _decision_reply(flat, 0.2, -1.0), cids)
	unsure.defend = -1.0
	jev.min_confidence = 0.5
	jev.resolve(unsure, brief)
	check(unsure.stance == "" and unsure.deferred and unsure.confidence < 0.5, "a flat distribution is below the threshold: deferred to the planner (%s)" % unsure.summary())
	jev.min_confidence = 0.3

	var hb := {"you": {"hp": 40, "max_hp": 150, "rounds_to_live": 2, "damage_taken_per_round": 20.0},
		"planner_accuracy": {"plan_break_rate_per_round": 0.25, "stun_rate_per_turn": 0.0},
		"utility_meaning": "evaluation gain per boss action",
		"candidates": [{"id": "kill_1", "goal": "Kill Knight", "kind": "kill", "length": 4, "utility": 12.0}, {"id": "recover", "goal": "Recover", "kind": "recover", "length": 1, "utility": 8.0}]}
	var h := LlmGuide.heuristic(hb)
	check(h.goal_id == "recover" and h.danger > 0.9, "heuristic: a 1-step recovery beats a 4-step kill the boss will not live to finish")
	hb["you"]["rounds_to_live"] = BossSelfModel.SAFE_ROUNDS
	hb["planner_accuracy"]["plan_break_rate_per_round"] = 0.0
	check(LlmGuide.heuristic(hb).goal_id == "kill_1", "heuristic: safe and unbroken, the higher utility wins")

	# Through the brain.
	var brain := _brain()
	brain.guide = LlmGuide.new()
	brain.guide.backend = LlmGuide.Backend.HEURISTIC
	var gsim := _boss_sim()
	_u(gsim, "monk").hp = 22
	var d := brain.decide(gsim)
	check(d.advice != null and d.advice.ok and d.advice.source == "heuristic" and d.plan.goal.id() == d.advice.goal_id
		and brain.consults == 1 and brain.guide.consults == 1 and d.planner_goal != "" and not brain.self_model.assessment.is_empty(),
		"brain + heuristic guide: the advised goal's plan runs and the assessment is kept (%s)" % d.describe(gsim))
	var sync_brain := _brain()
	sync_brain.guide = LlmGuide.new()
	sync_brain.guide.backend = LlmGuide.Backend.JEV
	sync_brain.guide.read_env_key = false
	var sd := sync_brain.decide(gsim)
	check(sd.advice == null and sd.source == "plan" and sync_brain.consults == 0, "synchronous decide() never waits on the network guide")


func _test_monitor() -> void:
	print("[Decision-model guide: per-turn self-monitoring]")
	var mb := {"you": {"hp": 50, "max_hp": 150, "rounds_to_live": 2, "damage_taken_per_round": 25.0},
		"planner_accuracy": {"plan_break_rate_per_round": 0.1, "stun_rate_per_turn": 0.0},
		"current_plan": {"goal": "Kill Knight", "kind": "kill", "steps_done": 1, "remaining_steps": ["Sap Surge", "Bamboo Spear -> Knight", "Bamboo Spear -> Knight"]}}
	var m := LlmGuide.heuristic_monitor(mb)
	check(m.ok and m.rethink >= 0.6 and m.danger > 0.9, "heuristic monitor: 3 steps left but 2 rounds to live -> rethink (%s)" % m.summary())
	mb["you"]["rounds_to_live"] = 10
	check(LlmGuide.heuristic_monitor(mb).rethink < 0.6, "heuristic monitor: enough time left -> keep the plan")

	var sim := _boss_sim()
	var state := PlanModel.from_sim(sim)
	var p := _planner()
	var plan := p.decide(state)
	var gem := LlmGuide.new()
	gem.backend = LlmGuide.Backend.GEMINI
	gem.api_key = "g-key"
	var remaining: Array[PlanModel.PlanAction] = []
	remaining.assign(plan.steps.slice(1))
	var brief := gem.build_monitor_brief(state, BossSelfModel.new(), plan, remaining, 1)
	var body := gem.request_body(brief, gem.monitor_questions())
	check(brief["current_plan"]["goal"] == plan.goal.name and brief["current_plan"]["remaining_steps"].size() == remaining.size()
		and not brief.has("candidates") and body["questions"].keys() == ["rethink", "danger"] and body["questions"]["rethink"]["criteria"].has("true_description"),
		"monitor request: running plan and its remaining steps, rethink + danger yes/no questions")
	var ok := LlmGuide.parse_monitor_response(200, JSON.stringify({"answers": {"rethink": {"type": "noul", "noul": 0.81, "confidence": 0.81},
		"danger": {"type": "noul", "noul": 0.4, "confidence": 0.6}}, "usage": {"total_input_tokens": 700}}))
	check(ok.ok and is_equal_approx(ok.rethink, 0.81) and is_equal_approx(ok.danger, 0.4) and ok.input_tokens == 700, "monitor answer: rethink and danger read")
	check(LlmGuide.parse_monitor_response(200, JSON.stringify({"answers": {"danger": {"noul": 0.4}}})).error == "no answer to the rethink question"
		and LlmGuide.parse_monitor_response(429, JSON.stringify({"error": {"code": 429, "message": "quota"}})).error == "HTTP 429: quota",
		"monitor answer: a missing rethink or an HTTP error is a failure")

	# Through the brain (offline monitor): asked only while a plan continues.
	sim = _boss_sim()
	var boss := _u(sim, "giant_bamboo")
	var brain := _brain()
	brain.monitor = true
	brain.guide = LlmGuide.new()
	brain.guide.backend = LlmGuide.Backend.HEURISTIC
	var d1 := brain.decide(sim)
	check(d1.monitor == null and brain.monitor_checks == 0, "no monitoring on a turn that plans anyway")
	sim.apply(d1.action, 1)
	boss.hp -= 70   # a brutal hero turn: rounds to live collapses
	_player_passes(sim)
	var left := d1.remaining.size()
	var d2 := brain.decide(sim)
	var rtl := brain.self_model.rounds_to_live(PlanModel.from_sim(sim))
	check(d2.monitor != null and d2.monitor.ok and brain.monitor_checks == 1, "a continuing plan is checked by the monitor (%s)" % d2.describe(sim))
	if left > rtl:
		check(d2.replanned and d2.reason.begins_with("self-check: guide doubts the plan") and brain.monitor_rethinks == 1 and brain.self_checks == 1,
			"%d steps left, %d rounds to live: the boss drops the plan (%s)" % [left, rtl, d2.reason])
	else:
		check(not d2.replanned and brain.monitor_rethinks == 0, "%d steps left, %d rounds to live: the plan continues" % [left, rtl])
	check(brain.self_model.assessment.has("danger"), "the monitor's danger estimate is kept by the self-model")
