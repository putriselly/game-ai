class_name BossBrain
extends RefCounted
## PLAN -> EXECUTE -> MONITOR -> REPLAN loop that drives a boss in the live
## battle (Tahap 4).
##
## Each NPC turn the brain plays the next step of its current plan if that
## step is still applicable on the REAL state ([method PlanModel.applicable])
## and the goal has not been reached; otherwise it asks [BossPlanner] for a
## new plan. The player acts between every two steps, so plans go stale when
## heroes die, heal, shield or stun the boss: how often that happens is a
## measured property (see the counters). When no goal is reachable the brain
## falls back to [MinimaxAI], so the boss never stalls.
##
## Modes: PLANNER (above), MINIMAX (control: the ordinary NPC search) and
## HYBRID (the first step of every candidate plan becomes a root action for
## minimax, which picks among them with the opponent in mind).
##
## SELF-AWARENESS and the LLM GUIDE (PLANNER mode): every turn the
## [BossSelfModel] compares the real state with what the relaxed model
## predicted, so the boss knows how much damage it takes, how long it will
## last and how often its plans break. With [member self_check] it also
## replans when its own status opens goals the running plan never weighed.
## When a replanning has a real choice (two or more goals with a plan), the
## optional [LlmGuide] (a decision model: Jev or Gemini Decisions) scores
## the candidate goals from a report built from the self-model and the
## candidate plans; the planner only accepts goals it has a verified plan
## for and keeps its own pick when the guide fails or is unsure. With
## [member monitor] the guide is also asked on every turn of a running plan
## whether to drop it (and whether the boss is in danger): a high rethink
## probability triggers a self-check replanning.

enum Mode { MINIMAX, PLANNER, HYBRID }
const MODE_NAMES: Array[String] = ["minimax", "planner", "hybrid"]


## One decision, with everything the overlay and the experiments want to know.
class Decision:
	var action: BattleAction
	var source: String = ""          # "plan", "fallback", "hybrid", "minimax", "pass"
	var plan: BossPlanner.PlanResult # plan in force after this decision (null when none)
	var step_index: int = -1         # index of the executed step in the plan
	var remaining: Array[PlanModel.PlanAction] = []
	var replanned: bool = false      # a (re)planning happened this turn
	var reason: String = ""          # why: no plan / plan finished / goal reached / precondition failed / no goal reachable
	var search: MinimaxAI.SearchResult  # set when minimax ran (fallback, hybrid, minimax)
	var advice: LlmGuide.Advice      # the guide's answer when it was consulted this turn (deferred = planner kept)
	var monitor: LlmGuide.Advice     # the guide's per-turn monitoring answer (rethink / danger), if asked
	var planner_goal: String = ""    # goal the utility alone picked (set when replanning)
	var time_ms: float = 0.0

	## True when the guide's goal replaced the planner's own pick.
	func guide_overrode() -> bool:
		return advice != null and advice.ok and plan != null and plan.found and plan.goal.name != planner_goal

	func describe(sim: BattleSim) -> String:
		var text := "%s: %s" % [source, action.describe(sim) if action else "-"]
		if plan != null and plan.found and step_index >= 0:
			text += "  [%s, step %d/%d]" % [plan.goal.name, step_index + 1, plan.length()]
		if replanned:
			text += "  (replanned: %s)" % reason
		elif monitor != null:
			text += "  (self-check: keep, %s)" % monitor.summary()
		if advice != null:
			var verdict := "agreed"
			if not advice.ok:
				verdict = "failed, " + advice.error
			elif advice.deferred:
				verdict = "unsure (p %.2f), planner decides" % advice.confidence
			elif guide_overrode():
				verdict = "overrode " + planner_goal
			text += "  (guide: %s)" % verdict
		return text


var mode: Mode = Mode.PLANNER
var planner := BossPlanner.new()
## Used by MINIMAX / HYBRID and as the fallback of PLANNER.
var fallback: MinimaxAI = MinimaxAI.new()
## Picks among the candidate goals on replanning (null or OFF = the utility decides).
var guide: LlmGuide = null
## What the boss knows about itself and about its model's mistakes.
var self_model := BossSelfModel.new()
## Replan when the boss's own status opens goals the running plan never
## weighed (it fell below 50 % HP, phase 2 began).
var self_check := false
## Ask the guide every turn of a running plan whether to drop it.
var monitor := false

var current_plan: BossPlanner.PlanResult = null
var remaining: Array[PlanModel.PlanAction] = []
var next_step_index := 0

# --- Counters (per battle) ---
var decisions := 0
var plans_made := 0        # every call to the planner
var replans := 0           # plannings forced by a stale plan (precondition failed)
var steps_executed := 0    # plan steps played
var steps_continued := 0   # steps played from a plan made on an earlier turn
var fallbacks := 0         # turns decided by minimax because no goal was reachable
var self_checks := 0       # plannings forced by the boss's own status change
var consults := 0          # guide consultations
var guide_overrides := 0   # the guide chose another goal than the utility
var guide_failures := 0    # consultations without usable advice
var guide_deferrals := 0   # answers below the guide's confidence threshold (planner's pick kept)
var monitor_checks := 0    # per-turn monitoring questions asked
var monitor_rethinks := 0  # ... that made the boss drop its plan
var history: Array[Decision] = []


func mode_name() -> String:
	return MODE_NAMES[mode]


## Decides the boss's action for the side to move in [param sim]. An
## asynchronous guide (Jev / Gemini) is not consulted here: the live
## battle uses [method decide_async].
func decide(sim: BattleSim) -> Decision:
	var start := Time.get_ticks_usec()
	var state := PlanModel.from_sim(sim)
	var d := _open(sim, state)
	if d.source == "pass":
		return _close(d, state, start)
	match mode:
		Mode.MINIMAX:
			d.search = fallback.decide(sim)
			d.action = d.search.action
			d.source = "minimax"
		Mode.HYBRID:
			_decide_hybrid(sim, d)
		Mode.PLANNER:
			var reason := _why_replan(state)
			var result: BossPlanner.PlanResult = null
			var advice: LlmGuide.Advice = null
			if _should_monitor(reason) and not guide.is_async():
				d.monitor = guide.monitor_now(_monitor_brief(state))
				reason = _monitor_reason(d.monitor)
			if reason != "":
				result = planner.decide(state)
				if _should_consult(result) and not guide.is_async():
					advice = guide.advise_now(_brief(state, result, reason))
			_decide_planner(sim, state, d, reason, result, advice)
	return _close(d, state, start)


## [method decide] that waits for a network guide (Jev / Gemini) when a
## replanning is due (a coroutine: call with await).
func decide_async(sim: BattleSim) -> Decision:
	if mode != Mode.PLANNER or guide == null or not guide.is_async():
		return decide(sim)
	var start := Time.get_ticks_usec()
	var state := PlanModel.from_sim(sim)
	var d := _open(sim, state)
	if d.source == "pass":
		return _close(d, state, start)
	var reason := _why_replan(state)
	var result: BossPlanner.PlanResult = null
	var advice: LlmGuide.Advice = null
	if _should_monitor(reason):
		d.monitor = await guide.monitor(_monitor_brief(state))
		reason = _monitor_reason(d.monitor)
	if reason != "":
		result = planner.decide(state)
		if _should_consult(result):
			advice = await guide.advise(_brief(state, result, reason))
	_decide_planner(sim, state, d, reason, result, advice)
	return _close(d, state, start)


## Starts a decision: counts it, lets the self-model observe the real state,
## and handles the stunned (pass-only) turn.
func _open(sim: BattleSim, state: PlanModel.PlanState) -> Decision:
	var d := Decision.new()
	decisions += 1
	self_model.observe(state)
	var legal := sim.legal_actions(BattleSim.NPC)
	if legal.size() == 1 and legal[0].is_pass():
		d.action = legal[0]
		d.source = "pass"
		d.plan = current_plan
	return d


func _close(d: Decision, state: PlanModel.PlanState, start: int) -> Decision:
	self_model.expect(state, d.action)
	return _finish(d, start)


## Worth asking the guide: it is on and the planner found plans for at least
## two goals (with one there is nothing to choose).
func _should_consult(result: BossPlanner.PlanResult) -> bool:
	if guide == null or not guide.is_enabled() or result == null or not result.found:
		return false
	var plans := 0
	for c in result.candidates:
		if c["found"]:
			plans += 1
	return plans >= 2


## Monitoring applies when a plan would simply continue this turn.
func _should_monitor(reason: String) -> bool:
	return monitor and reason == "" and guide != null and guide.is_enabled()


func _monitor_brief(state: PlanModel.PlanState) -> Dictionary:
	return guide.build_monitor_brief(state, self_model, current_plan, remaining, next_step_index)


## Replanning reason from a monitoring answer ("" = keep the plan).
func _monitor_reason(m: LlmGuide.Advice) -> String:
	monitor_checks += 1
	if not m.ok:
		return ""
	self_model.record_assessment(m.danger, -1.0)
	if m.rethink >= guide.rethink_threshold:
		monitor_rethinks += 1
		return "self-check: guide doubts the plan (rethink %d%%)" % roundi(100.0 * m.rethink)
	return ""


func _brief(state: PlanModel.PlanState, result: BossPlanner.PlanResult, reason: String) -> Dictionary:
	var current := current_plan.goal.name if current_plan != null and current_plan.found else ""
	return guide.build_brief(state, result, self_model, current, reason, planner.scoring)


## Plays the next plan step; when [param reason] is not empty the plan is
## replaced by [param result], or by the guide's goal from [param advice].
func _decide_planner(sim: BattleSim, state: PlanModel.PlanState, d: Decision, reason: String,
		result: BossPlanner.PlanResult, advice: LlmGuide.Advice) -> void:
	if current_plan != null and current_plan.found and not remaining.is_empty():
		self_model.plan_rounds += 1   # the running plan survived (or not) one hero turn
	if reason != "":
		d.replanned = true
		d.reason = reason
		plans_made += 1
		_close_plan(reason)
		if result.found:
			d.planner_goal = result.goal.name
		if advice != null:
			d.advice = advice
			consults += 1
			if not advice.ok:
				guide_failures += 1
			else:
				self_model.record_assessment(advice.danger, advice.defend)
				if advice.deferred:
					guide_deferrals += 1
				else:
					var chosen := planner.choose(result, advice.goal_id)
					if chosen != result:
						guide_overrides += 1
					result = chosen
		current_plan = result
		remaining = []
		next_step_index = 0
		self_model.plan_started(state)
		if current_plan.found:
			remaining = current_plan.steps.duplicate()
		else:
			fallbacks += 1
			d.reason = reason + "; no goal reachable"
			d.search = fallback.decide(sim)
			d.action = d.search.action
			d.source = "fallback"
			d.plan = current_plan
			return
	else:
		steps_continued += 1
	var step: PlanModel.PlanAction = remaining.pop_front()
	d.action = step.to_battle_action()
	d.step_index = next_step_index
	next_step_index += 1
	steps_executed += 1
	d.source = "plan"
	d.plan = current_plan
	d.remaining = remaining.duplicate()


## Books the end of the plan being replaced under [param reason].
func _close_plan(reason: String) -> void:
	if reason == "precondition failed" or reason == "goal unreachable by plan":
		replans += 1
		self_model.plans_broken += 1
	elif reason.begins_with("self-check"):
		self_checks += 1
		self_model.plans_rethought += 1
	elif (reason == "plan finished" or reason == "goal reached") and current_plan != null and current_plan.found:
		self_model.plans_finished += 1


## Execution monitoring: "" when the plan can simply go on. Action monitoring
## checks the next step's preconditions; plan monitoring replays the remaining
## steps on the current (relaxed) state and demands that the goal still comes
## out, so a plan the player has undone (healed the target, say) is dropped.
func _why_replan(state: PlanModel.PlanState) -> String:
	if current_plan == null:
		return "no plan"
	if remaining.is_empty():
		return "plan finished"
	if current_plan.found and state.holds_all(current_plan.goal.literals):
		return "goal reached"
	if self_check:
		var change := self_model.status_change(state)
		if change != "":
			return "self-check: " + change
	if not PlanModel.applicable(state, remaining[0]):
		return "precondition failed"
	var projected := state
	for step in remaining:
		if not PlanModel.applicable(projected, step):
			return "precondition failed"
		projected = PlanModel.apply(projected, step)
	if not projected.holds_all(current_plan.goal.literals):
		return "goal unreachable by plan"
	return ""


func _decide_hybrid(sim: BattleSim, d: Decision) -> void:
	var state := PlanModel.from_sim(sim)
	plans_made += 1
	d.replanned = true
	d.reason = "hybrid replans every turn"
	current_plan = planner.decide(state)
	var allowed: Array[BattleAction] = []
	for c in current_plan.candidates:
		if c["found"] and not c["steps"].is_empty():
			var first: PlanModel.PlanAction = c["steps"][0]
			var ba := first.to_battle_action()
			var duplicate := false
			for a in allowed:
				duplicate = duplicate or a.same_as(ba)
			if not duplicate:
				allowed.append(ba)
	if allowed.is_empty():
		fallbacks += 1
		d.source = "fallback"
	else:
		d.source = "hybrid"
	d.search = fallback.decide(sim, allowed)
	d.action = d.search.action
	d.plan = current_plan
	remaining = []


func _finish(d: Decision, start: int) -> Decision:
	d.time_ms = (Time.get_ticks_usec() - start) / 1000.0
	history.append(d)
	return d


## Share of executed plan steps that came from an earlier turn's plan: how
## much of the planning survives the player's moves.
func continuation_rate() -> float:
	return float(steps_continued) / float(steps_executed) if steps_executed > 0 else 0.0


func stats_summary() -> String:
	var text := "%d decisions, %d plans, %d replans (stale), %d fallbacks, %d steps (%.0f%% continued)" % [
		decisions, plans_made, replans, fallbacks, steps_executed, 100.0 * continuation_rate()]
	if self_check:
		text += ", %d self-checks" % self_checks
	if guide != null and guide.is_enabled():
		text += ", guide %s: %d consults, %d overrides, %d unsure, %d failed" % [guide.backend_name(), consults, guide_overrides, guide_deferrals, guide_failures]
		if monitor:
			text += ", %d monitor checks (%d rethinks)" % [monitor_checks, monitor_rethinks]
	return text
