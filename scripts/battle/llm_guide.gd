class_name LlmGuide
extends RefCounted
## DECISION-MODEL GUIDE for the boss planner: a "System 1" decision model
## (TypeSafe Jev or Google's Gemini Decisions API) reads a situation report
## and scores which of the planner's goals the boss pursues next.
##
## Division of labour (the decision model guides, the planner verifies):
## * [BossPlanner] finds a plan for every candidate goal with A* over the
##   relaxed model and scores it with the evaluation function. It cannot see
##   that heroes heal, shield and stun, nor how long the boss will last.
## * [BossSelfModel] measures exactly that: where the real battle departed
##   from the planner's predictions, damage taken per round, rounds to live.
## * The guide sends both as the shared state of ONE request with three
##   atomic questions and combines the answers in code ([method resolve]):
##   - "goal"   (choice over the goal ids that have a verified plan),
##   - "defend" (yes/no: would defending/recovering help more than attacking?)
##     sets the stance, which restricts the goal choice to matching goals,
##   - "danger" (yes/no: will the boss fall within 3 rounds?) is the boss's
##     calibrated self-assessment, kept by the self-model and fed back into
##     later states.
##   When the model's probability for the pick (within the stance) is below
##   [member min_confidence], or on any failure (no key, network, timeout,
##   bad answer), the brain keeps the planner's own choice, so the boss never
##   stalls on the guide.
##
## Backends: OFF; HEURISTIC, a deterministic offline stand-in (NOT a model)
## that applies a fixed rule to the same report (risk-adjusted gain per
## round), used by the tests and as the experiments' baseline; GEMINI (the
## default: Gemini Decisions API, free tier, GEMINI_API_KEY from
## aistudio.google.com) and JEV (api.typesafe.ai, paid, TYPESAFE_API_KEY).
## Both decision APIs return option probabilities from a single forward pass
## instead of generated text.
##
## SELF-MONITORING: while a plan runs, [method monitor] asks every boss turn
## whether the boss should drop its plan ("rethink") and whether it is in
## danger; a high rethink probability makes the brain replan (self-check).

enum Backend { OFF, HEURISTIC, JEV, GEMINI }
const BACKEND_NAMES: Array[String] = ["off", "heuristic", "jev", "gemini"]
## Per backend: endpoint, default model (Jev pinned to a version, as its docs
## advise when thresholds are tuned against it), env var with the key.
const ENDPOINTS: Array[String] = ["", "", "https://api.typesafe.ai/v1/systemone", "https://generativelanguage.googleapis.com/v1beta/decisions"]
const DEFAULT_MODELS: Array[String] = ["", "heuristic", "jev-1.14.0", "gemini-decision-1"]
const KEY_ENV: Array[String] = ["", "", "TYPESAFE_API_KEY", "GEMINI_API_KEY"]
const DEFAULT_LOG_PATH := "user://llm_guide_log.jsonl"
## Goal kinds that count as the "defend" stance.
const DEFENSIVE_KINDS: Array[String] = ["fortify", "recover"]

const GOAL_QUESTION := "Which goal should the boss pursue next? One hero acts between every two boss actions (attacking, healing, shielding or stunning), but the planner's plans and utilities assume the heroes do nothing. Prefer the plan most likely to finish and pay off before the boss falls (state.you.rounds_to_live) and before the heroes undo it (state.planner_accuracy)."
const DANGER_QUESTION := "Will the boss be defeated within the next 3 rounds? Judge from its HP and shield, state.you.rounds_to_live and state.you.damage_taken_per_round, and the heroes' remaining strength."
const DANGER_TRUE := "The boss is likely to fall within 3 rounds."
const DANGER_FALSE := "The boss will very likely survive at least 3 more rounds."
const DEFEND_QUESTION := "Would defending or recovering now (gaining shield or healing the boss) help the boss more than attacking a hero?"
const DEFEND_TRUE := "The boss gains more by shielding or healing itself now."
const DEFEND_FALSE := "The boss gains more by attacking a hero now."
const RETHINK_QUESTION := "Should the boss abandon its current plan (state.current_plan) now and choose a new goal? Consider whether the remaining steps can still finish before the boss falls (state.you.rounds_to_live) and before the heroes undo them, and whether the boss's situation has changed since the plan was made."
const RETHINK_TRUE := "The current plan is unlikely to pay off now; a new goal is better."
const RETHINK_FALSE := "The current plan is still worth finishing."
## HTTP codes worth one more try after a pause (free-tier rate limit, overload).
const RETRY_CODES: Array[int] = [429, 500, 503, 529]


## The guide's answer for one consultation.
class Advice:
	var ok := false                  ## false: no usable answer, the brain keeps the planner's choice
	var goal_id := ""                ## final pick after [method LlmGuide.resolve]
	var goal_name := ""              ## its display name ("Kill Monk")
	var model_choice := ""           ## the model's own winner, before the stance filter
	var probabilities: Dictionary = {}  ## goal id -> probability
	var confidence := 0.0            ## probability of the pick within the stance
	var danger := -1.0               ## P(boss falls within 3 rounds); -1 = not asked
	var defend := -1.0               ## P(defending beats attacking); -1 = not asked
	var rethink := -1.0              ## monitoring: P(the running plan should be dropped); -1 = not asked
	var stance := ""                 ## "attack", "defend" or "" (no stance question)
	var deferred := false            ## confidence below the threshold: planner's pick kept
	var error := ""
	var source := ""                 ## "jev", "gemini" or "heuristic"
	var model := ""
	var latency_ms := 0.0
	var input_tokens := 0

	## "gemini gemini-decision-1", or just the source when there is no separate model.
	func label() -> String:
		return source if model == "" or model == source else "%s %s" % [source, model]

	static func failed(why: String) -> Advice:
		var a := Advice.new()
		a.error = why
		return a

	## One line for the battle log and overlay.
	func summary() -> String:
		if not ok:
			return "failed: " + error
		if rethink >= 0.0:
			return "rethink %d%%%s" % [roundi(100.0 * rethink), ", danger %d%%" % roundi(100.0 * danger) if danger >= 0.0 else ""]
		var text := "%s (p %.2f)" % [goal_name if goal_name != "" else goal_id, confidence]
		if danger >= 0.0:
			text += ", danger %d%%" % roundi(100.0 * danger)
		if defend >= 0.0:
			text += ", defend %d%% -> %s" % [roundi(100.0 * defend), stance]
		if deferred:
			text += ", unsure: planner decides"
		return text

	func to_dict() -> Dictionary:
		return {"ok": ok, "goal_id": goal_id, "model_choice": model_choice, "probabilities": probabilities,
			"confidence": snappedf(confidence, 0.001), "danger": snappedf(danger, 0.001), "defend": snappedf(defend, 0.001),
			"rethink": snappedf(rethink, 0.001),
			"stance": stance, "deferred": deferred, "error": error, "source": source, "model": model,
			"latency_ms": snappedf(latency_ms, 0.1), "input_tokens": input_tokens}


var backend: Backend = Backend.OFF
## "" = the backend's default model.
var model := ""
## Picks whose probability within the stance falls below this are left to the planner.
var min_confidence := 0.3
## Monitoring: a rethink probability at or above this makes the brain replan.
var rethink_threshold := 0.6
## Extra attempts after a rate-limit / overload answer, and the first pause
## (doubled each time; the server's Retry-After wins, capped at MAX_RETRY_WAIT_S).
var max_retries := 2
var retry_base_s := 1.0
const MAX_RETRY_WAIT_S := 5.0
## Seconds before an HTTP request is abandoned (decision models answer in well under one).
var timeout_s := 10.0
## Explicit key; "" = read the backend's env var (when [member read_env_key]).
var api_key := ""
var read_env_key := true
## "" = the backend's endpoint (tests point this at a closed port).
var endpoint := ""
## Node the HTTPRequest is added to (the battle scene or a test runner).
var http_parent: Node = null
## Test hook replacing the HTTP call: func(body: String, headers: PackedStringArray)
## -> {"code": int, "body": String} or {"error": String}; may be a coroutine.
var transport: Callable = Callable()
## JSONL transcript of every consultation (state + answer, never the key); "" = off.
var log_path := ""

# --- Counters ---
var consults := 0                    ## goal questions asked
var monitors := 0                    ## monitoring questions asked
var retries := 0
var failures := 0
var deferrals := 0
var total_latency_ms := 0.0
var input_tokens := 0
var errors: Dictionary = {}          ## error text -> count
var last_advice: Advice = null
var last_brief: Dictionary = {}


## GEMINI (free tier) when GEMINI_API_KEY is set, else JEV when
## TYPESAFE_API_KEY is set, else OFF.
static func default_backend() -> Backend:
	if OS.get_environment(KEY_ENV[Backend.GEMINI]) != "":
		return Backend.GEMINI
	if OS.get_environment(KEY_ENV[Backend.JEV]) != "":
		return Backend.JEV
	return Backend.OFF


func backend_name() -> String:
	return BACKEND_NAMES[backend]


func model_id() -> String:
	return model if model != "" else DEFAULT_MODELS[backend]


func is_enabled() -> bool:
	return backend != Backend.OFF


## True when answers arrive over the network (callers must use [method advise]).
func is_async() -> bool:
	return backend == Backend.JEV or backend == Backend.GEMINI


func _key() -> String:
	if api_key != "" or not read_env_key or KEY_ENV[backend] == "":
		return api_key
	return OS.get_environment(KEY_ENV[backend])


## Why a network backend cannot run ("" = it can).
func credentials_problem() -> String:
	if is_async() and _key() == "" and not transport.is_valid():
		return "%s is not set" % KEY_ENV[backend]
	return ""


# --- State (the situation report) -----------------------------------------------------

## Situation report for one replanning: the boss's self-model, its skills,
## the heroes, how wrong the planner has been, and every candidate goal of
## [param result] (a [method BossPlanner.decide] outcome).
func build_brief(state: PlanModel.PlanState, result: BossPlanner.PlanResult, self_model: BossSelfModel,
		current_goal: String, reason: String, scoring: BossPlanner.Scoring = BossPlanner.Scoring.GAIN_RATE) -> Dictionary:
	var brief := _base_brief(state, self_model)
	var candidates: Array = []
	var unreachable: Array[String] = []
	for c in result.candidates:
		var goal: BossPlanner.Goal = c["goal"]
		if not c["found"]:
			unreachable.append("%s (%s)" % [goal.name, c["note"]])
			continue
		var steps: Array[String] = []
		for step in c["steps"]:
			steps.append(step.describe(state))
		candidates.append({"id": goal.id(), "goal": goal.name, "kind": goal.kind, "length": c["length"], "steps": steps,
			"utility": snappedf(c["score"], 0.1), "predicted_outcome": describe_outcome(state, c["end_state"])})
	candidates.sort_custom(func(x, y): return x["utility"] > y["utility"])
	for i in range(candidates.size()):
		candidates[i]["planner_rank"] = i + 1
	brief["current_plan"] = {"goal": current_goal if current_goal != "" else "none", "reconsidering_because": reason}
	brief["utility_meaning"] = "evaluation gain per boss action" if scoring == BossPlanner.Scoring.GAIN_RATE else "evaluation of the end state minus a length penalty"
	brief["candidates"] = candidates
	brief["unreachable_goals"] = unreachable
	return brief


## Situation report for the per-turn monitoring question: the same base as
## [method build_brief] plus the running plan, its remaining steps and what
## they are still predicted to achieve.
func build_monitor_brief(state: PlanModel.PlanState, self_model: BossSelfModel, plan: BossPlanner.PlanResult,
		remaining: Array[PlanModel.PlanAction], steps_done: int) -> Dictionary:
	var brief := _base_brief(state, self_model)
	var steps: Array[String] = []
	var projected := state
	for step in remaining:
		steps.append(step.describe(projected))
		if PlanModel.applicable(projected, step):
			projected = PlanModel.apply(projected, step)
	brief["current_plan"] = {"goal": plan.goal.name, "kind": plan.goal.kind, "steps_done": steps_done,
		"remaining_steps": steps, "predicted_outcome": describe_outcome(state, projected)}
	return brief


## The boss, its skills, the heroes and the planner's track record.
func _base_brief(state: PlanModel.PlanState, self_model: BossSelfModel) -> Dictionary:
	var sim := state.sim
	var a := state.actor
	var boss := sim.units[a]
	var me := self_model.summary(state)
	me["name"] = boss.display_name()
	me["element"] = boss.data.element

	var skills: Array = []
	for s in boss.data.skills:
		var why := _skill_blocker(state, s)
		var entry := {"name": s.display_name, "effect": s.description, "ready": why == ""}
		if why != "":
			entry["locked_because"] = why
		skills.append(entry)

	var heroes: Array = []
	for u in sim.side_units(BattleSim.other(boss.side)):
		var h := u.index
		if not state.is_alive(h):
			heroes.append({"name": u.display_name(), "alive": false})
			continue
		var abilities: Array[String] = []
		for s in u.data.skills:
			abilities.append("%s%s: %s" % [s.display_name, " (ultimate)" if s.is_ultimate else "", s.description])
		var matchup: Variant = PlanModel.ELEMENT_KB.get_element_status(boss.data.element, u.data.element)
		heroes.append({
			"name": u.display_name(), "alive": true, "hp": state.hp[h], "max_hp": state.max_hp(h),
			"shield": state.shield.get(h, 0), "burning_turns": state.burn.get(h, 0), "stunned": u.is_stunned(),
			"element": u.data.element,
			"my_damage_against": "double" if matchup == PlanModel.ELEMENT_KB.STRENGTH else ("half" if matchup == PlanModel.ELEMENT_KB.WEAKNESS else "normal"),
			"threat": snappedf(sim.threat_of(u), 0.1), "abilities": abilities})

	return {
		"battle_turn": sim.turn,
		"you": me,
		"your_skills": skills,
		"heroes": heroes,
		"planner_accuracy": self_model.accuracy(state),
	}


## Why the boss cannot use [param skill] right now ("" = usable).
static func _skill_blocker(state: PlanModel.PlanState, skill: SkillData) -> String:
	var a := state.actor
	if skill.is_ultimate and state.ult < BattleSim.ULT_MAX:
		return "ultimate bar at %d%%" % roundi(100.0 * state.ult / BattleSim.ULT_MAX)
	var missing: Array[String] = []
	for flag in skill.requires:
		if not state.has_flag(a, flag):
			missing.append(flag)
	if not missing.is_empty():
		return "needs " + ", ".join(missing)
	for flag in skill.forbids:
		if state.has_flag(a, flag):
			return "not while " + flag
	if skill.once_per_battle and state.has_flag(a, skill.used_flag()):
		return "already used this battle"
	if skill.only_if_user_hp_below > 0.0 and state.hp_ratio(a) >= skill.only_if_user_hp_below:
		return "only below %d%% HP" % roundi(100.0 * skill.only_if_user_hp_below)
	if BattleSim.consumes_potion(skill) and state.potions <= 0:
		return "no potions left"
	return ""


## What a plan changes, from the boss's point of view ("Monk dies", ...).
static func describe_outcome(state: PlanModel.PlanState, end: PlanModel.PlanState) -> Array[String]:
	var out: Array[String] = []
	if end == null:
		return out
	for i in range(state.sim.units.size()):
		var who := "I" if i == state.actor else state.sim.units[i].display_name()
		if state.is_alive(i) and not end.is_alive(i):
			out.append("%s dies" % who)
			continue
		if not state.is_alive(i):
			continue
		if end.hp[i] != state.hp[i]:
			out.append("%s HP %d -> %d" % [who, state.hp[i], end.hp[i]])
		if end.shield.get(i, 0) != state.shield.get(i, 0):
			out.append("%s shield %d -> %d" % [who, state.shield.get(i, 0), end.shield.get(i, 0)])
		if end.burn.get(i, 0) > 0 and state.burn.get(i, 0) == 0:
			out.append("%s burning" % who)
		for flag in end.flags.get(i, {}):
			if not state.flags.get(i, {}).has(flag):
				out.append("%s gain %s" % [who, flag])
		for flag in state.flags.get(i, {}):
			if not end.flags.get(i, {}).has(flag):
				out.append("%s lose %s" % [who, flag])
	return out


static func candidate_ids(brief: Dictionary) -> Array[String]:
	var ids: Array[String] = []
	for c in brief.get("candidates", []):
		ids.append(c["id"])
	return ids


# --- Request / response ------------------------------------------------------------

## The three questions; choice options are the goal ids with a verified plan,
## each described by its plan, utility and predicted outcome.
func questions(brief: Dictionary) -> Dictionary:
	var options := {}
	for c in brief.get("candidates", []):
		options[c["id"]] = "%s in %d boss action(s): %s. Planner utility %.1f (rank %d). Predicted outcome: %s." % [
			c["goal"], c["length"], ", then ".join(c["steps"]), c["utility"], c["planner_rank"],
			", ".join(c["predicted_outcome"]) if not c["predicted_outcome"].is_empty() else "no change"]
	return {
		"goal": {"type": "choice", "instructions": GOAL_QUESTION, "criteria": options},
		"danger": {"type": "noul", "instructions": DANGER_QUESTION, "criteria": _noul_criteria(DANGER_TRUE, DANGER_FALSE)},
		"defend": {"type": "noul", "instructions": DEFEND_QUESTION, "criteria": _noul_criteria(DEFEND_TRUE, DEFEND_FALSE)},
	}


## The monitoring questions: drop the running plan? in danger?
func monitor_questions() -> Dictionary:
	return {
		"rethink": {"type": "noul", "instructions": RETHINK_QUESTION, "criteria": _noul_criteria(RETHINK_TRUE, RETHINK_FALSE)},
		"danger": {"type": "noul", "instructions": DANGER_QUESTION, "criteria": _noul_criteria(DANGER_TRUE, DANGER_FALSE)},
	}


func _noul_criteria(yes: String, no: String) -> Dictionary:
	if backend == Backend.GEMINI:
		return {"true_description": yes, "false_description": no}
	return {"true": yes, "false": no}


## Jev takes the report as a JSON object in "state"; Gemini takes text in
## "input" (its docs: serialize JSON into a text block).
func request_body(brief: Dictionary, qs: Dictionary = {}) -> Dictionary:
	if qs.is_empty():
		qs = questions(brief)
	if backend == Backend.GEMINI:
		return {"model": model_id(), "input": "Situation report (JSON), referred to as state:\n" + JSON.stringify(brief, "  ", false),
			"questions": qs}
	return {"model": model_id(), "state": brief, "questions": qs}


func request_url() -> String:
	return endpoint if endpoint != "" else ENDPOINTS[backend]


func request_headers() -> PackedStringArray:
	var headers := PackedStringArray(["Content-Type: application/json"])
	var key := _key()
	if key != "":
		headers.append(("x-goog-api-key: " if backend == Backend.GEMINI else "Authorization: Bearer ") + key)
	return headers


## Turns a decision-API response (same answer shapes for Jev and Gemini) into
## [Advice]; anything unusable is a failed advice with the reason in
## [member Advice.error]. The stance filter is applied later by [method resolve].
static func parse_response(code: int, text: String, ids: Array[String]) -> Advice:
	var data: Variant = _parse_json(text)
	if code != 200:
		return Advice.failed("HTTP %d%s" % [code, _error_message(data)])
	if not data is Dictionary or not data.get("answers") is Dictionary:
		return Advice.failed("response has no answers")
	var answers: Dictionary = data["answers"]
	var goal: Variant = answers.get("goal")
	if not goal is Dictionary:
		return Advice.failed("no answer to the goal question")
	var choice := str(goal.get("choice", ""))
	if not ids.has(choice):
		return Advice.failed("goal '%s' is not a candidate" % choice)
	var a := Advice.new()
	a.ok = true
	a.model_choice = choice
	a.goal_id = choice
	var probs: Variant = goal.get("probabilities")
	if probs is Dictionary:
		for id in ids:
			a.probabilities[id] = float(probs.get(id, 0.0))
	if a.probabilities.is_empty():
		a.probabilities[choice] = 1.0
	a.confidence = float(goal.get("confidence", a.probabilities[choice]))
	a.danger = _noul(answers.get("danger"))
	a.defend = _noul(answers.get("defend"))
	a.model = str(data.get("model", ""))
	var usage: Variant = data.get("usage")
	if usage is Dictionary:
		a.input_tokens = int(usage.get("input_tokens", usage.get("total_input_tokens", 0)))
	return a


## Monitoring answer: rethink and danger probabilities.
static func parse_monitor_response(code: int, text: String) -> Advice:
	var data: Variant = _parse_json(text)
	if code != 200:
		return Advice.failed("HTTP %d%s" % [code, _error_message(data)])
	if not data is Dictionary or not data.get("answers") is Dictionary:
		return Advice.failed("response has no answers")
	var a := Advice.new()
	a.rethink = _noul(data["answers"].get("rethink"))
	if a.rethink < 0.0:
		return Advice.failed("no answer to the rethink question")
	a.ok = true
	a.danger = _noul(data["answers"].get("danger"))
	a.model = str(data.get("model", ""))
	var usage: Variant = data.get("usage")
	if usage is Dictionary:
		a.input_tokens = int(usage.get("input_tokens", usage.get("total_input_tokens", 0)))
	return a


static func _noul(answer: Variant) -> float:
	if answer is Dictionary and answer.has("noul"):
		return clampf(float(answer["noul"]), 0.0, 1.0)
	return -1.0


## Jev errors are {"detail": ...}, Gemini errors {"error": {"code", "message"}}.
static func _error_message(data: Variant) -> String:
	if not data is Dictionary:
		return ""
	if data.get("error") is Dictionary:
		return ": " + str(data["error"].get("message", data["error"].get("code", "")))
	if data.has("detail"):
		var detail: Variant = data["detail"]
		if detail is Array and not detail.is_empty() and detail[0] is Dictionary:
			return ": " + str(detail[0].get("msg", ""))
		return ": " + str(detail).left(160)
	return ""


## JSON value of [param text], or null; unlike JSON.parse_string it does not
## log an engine error for a malformed reply.
static func _parse_json(text: String) -> Variant:
	var json := JSON.new()
	if text == "" or json.parse(text) != OK:
		return null
	return json.data


## Combines the atomic answers: the defend probability sets the stance, the
## goal is the most probable candidate of that stance (all candidates when
## none matches), and a pick whose probability within the stance is below
## [member min_confidence] is deferred to the planner.
func resolve(advice: Advice, brief: Dictionary) -> void:
	if not advice.ok:
		return
	var kinds := {}
	var names := {}
	for c in brief.get("candidates", []):
		kinds[c["id"]] = c.get("kind", "")
		names[c["id"]] = c.get("goal", "")
	var pool: Array = []
	if advice.defend >= 0.0:
		advice.stance = "defend" if advice.defend >= 0.5 else "attack"
		for id in advice.probabilities:
			if DEFENSIVE_KINDS.has(kinds.get(id, "")) == (advice.stance == "defend"):
				pool.append(id)
	if pool.is_empty():
		pool = advice.probabilities.keys()
	var best := ""
	var total := 0.0
	for id in pool:
		total += advice.probabilities[id]
		if best == "" or advice.probabilities[id] > advice.probabilities[best]:
			best = id
	advice.goal_id = best
	advice.goal_name = names.get(best, "")
	advice.confidence = advice.probabilities[best] / total if total > 0.0 else 0.0
	advice.deferred = advice.confidence < min_confidence


# --- Consultation -----------------------------------------------------------------

## Asks the guide about [param brief]. A coroutine: always call with await.
func advise(brief: Dictionary) -> Advice:
	var advice: Advice
	match backend:
		Backend.HEURISTIC:
			advice = heuristic(brief)
		Backend.JEV, Backend.GEMINI:
			advice = await _ask_api(brief)
		_:
			advice = Advice.failed("guide is off")
	resolve(advice, brief)
	consults += 1
	_record(brief, advice)
	return advice


## Asks whether the running plan should be dropped (brief from
## [method build_monitor_brief]). A coroutine: always call with await.
func monitor(brief: Dictionary) -> Advice:
	var advice: Advice
	match backend:
		Backend.HEURISTIC:
			advice = heuristic_monitor(brief)
		Backend.JEV, Backend.GEMINI:
			var start := Time.get_ticks_usec()
			var response: Dictionary = await _request(request_body(brief, monitor_questions()))
			advice = Advice.failed(str(response["error"])) if response.has("error") \
				else parse_monitor_response(int(response.get("code", 0)), str(response.get("body", "")))
			advice.source = backend_name()
			if advice.model == "":
				advice.model = model_id()
			advice.latency_ms = (Time.get_ticks_usec() - start) / 1000.0
		_:
			advice = Advice.failed("guide is off")
	monitors += 1
	_record(brief, advice)
	return advice


## Synchronous monitoring for backends that need no network (HEURISTIC).
func monitor_now(brief: Dictionary) -> Advice:
	var advice: Advice
	if backend == Backend.HEURISTIC:
		advice = heuristic_monitor(brief)
	else:
		advice = Advice.failed("the %s backend is asynchronous: use monitor()" % backend_name() if is_async() else "guide is off")
	monitors += 1
	_record(brief, advice)
	return advice


## Offline monitoring rule: rethink when the remaining steps (stretched by
## lost stun turns) outlast the boss's rounds to live.
static func heuristic_monitor(brief: Dictionary) -> Advice:
	var me: Dictionary = brief["you"]
	var rtl := int(me["rounds_to_live"])
	var p_stun := float(brief["planner_accuracy"]["stun_rate_per_turn"])
	var n: int = brief["current_plan"]["remaining_steps"].size()
	var a := Advice.new()
	a.ok = true
	a.source = "heuristic"
	a.model = "heuristic"
	a.rethink = 0.9 if n / maxf(0.2, 1.0 - p_stun) > rtl else 0.1
	a.danger = clampf(3.0 / maxf(1.0, rtl), 0.01, 0.99)
	return a


## Synchronous consultation for backends that need no network (HEURISTIC).
func advise_now(brief: Dictionary) -> Advice:
	var advice: Advice
	match backend:
		Backend.HEURISTIC:
			advice = heuristic(brief)
		Backend.JEV, Backend.GEMINI:
			advice = Advice.failed("the %s backend is asynchronous: use advise()" % backend_name())
		_:
			advice = Advice.failed("guide is off")
	resolve(advice, brief)
	consults += 1
	_record(brief, advice)
	return advice


## Offline stand-in (not a model): expected gain per round of each candidate,
## discounted by the chance that the heroes break the plan before it ends
## ((1 - break rate)^(length - 1)), stretched by lost stun turns, and cut to a
## quarter when it outlasts the boss's rounds to live. It asks no stance
## question; its danger is 3 / rounds to live.
static func heuristic(brief: Dictionary) -> Advice:
	var start := Time.get_ticks_usec()
	var me: Dictionary = brief["you"]
	var acc: Dictionary = brief["planner_accuracy"]
	var rtl := int(me["rounds_to_live"])
	var p_break := float(acc["plan_break_rate_per_round"])
	var p_stun := float(acc["stun_rate_per_turn"])
	var per_step: bool = str(brief.get("utility_meaning", "")).contains("per boss action")
	var best: Dictionary = {}
	var best_value := -INF
	for c in brief["candidates"]:
		var n := int(c["length"])
		var finish := pow(1.0 - p_break, n - 1)
		var rounds := n / maxf(0.2, 1.0 - p_stun)
		if rounds > rtl:
			finish *= 0.25
		var gain := float(c["utility"]) * (n if per_step else 1)
		var value := (gain * finish if gain >= 0.0 else gain) / rounds
		if value > best_value:
			best_value = value
			best = c
	if best.is_empty():
		return Advice.failed("no candidate goals")
	var a := Advice.new()
	a.ok = true
	a.source = "heuristic"
	a.model = "heuristic"
	a.model_choice = best["id"]
	a.goal_id = best["id"]
	a.probabilities = {best["id"]: 1.0}
	a.confidence = 1.0
	a.danger = clampf(3.0 / maxf(1.0, rtl), 0.01, 0.99)
	a.latency_ms = (Time.get_ticks_usec() - start) / 1000.0
	return a


func _ask_api(brief: Dictionary) -> Advice:
	var start := Time.get_ticks_usec()
	var response: Dictionary = await _request(request_body(brief))
	var advice: Advice
	if response.has("error"):
		advice = Advice.failed(str(response["error"]))
	else:
		advice = parse_response(int(response.get("code", 0)), str(response.get("body", "")), candidate_ids(brief))
	advice.source = backend_name()
	if advice.model == "":
		advice.model = model_id()
	advice.latency_ms = (Time.get_ticks_usec() - start) / 1000.0
	return advice


## Sends [param body]; on a rate-limit / overload answer waits (Retry-After,
## else retry_base_s doubling, capped) and tries again up to max_retries times.
## Returns {"code", "body"} or {"error"}.
func _request(body: Dictionary) -> Dictionary:
	var problem := credentials_problem()
	if problem != "":
		return {"error": problem}
	var text := JSON.stringify(body)
	var headers := request_headers()
	var response: Dictionary = {}
	for attempt in range(max_retries + 1):
		if transport.is_valid():
			response = await transport.call(text, headers)
		else:
			response = await _post(text, headers)
		if response.has("error") or not RETRY_CODES.has(int(response.get("code", 0))) or attempt == max_retries:
			break
		var wait := float(response.get("retry_after", 0.0))
		if wait <= 0.0:
			wait = retry_base_s * pow(2.0, attempt)
		if http_parent == null or not is_instance_valid(http_parent) or not http_parent.is_inside_tree():
			break
		retries += 1
		await http_parent.get_tree().create_timer(minf(wait, MAX_RETRY_WAIT_S)).timeout
	return response


func _post(body: String, headers: PackedStringArray) -> Dictionary:
	if http_parent == null or not is_instance_valid(http_parent) or not http_parent.is_inside_tree():
		return {"error": "no scene node to send the request from"}
	var http := HTTPRequest.new()
	http.timeout = timeout_s
	http_parent.add_child(http)
	var err := http.request(request_url(), headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		http.queue_free()
		return {"error": "request not sent (error %d)" % err}
	var res: Array = await http.request_completed
	http.queue_free()
	var result: int = res[0]
	if result == HTTPRequest.RESULT_TIMEOUT:
		return {"error": "timed out after %.0f s" % timeout_s}
	if result != HTTPRequest.RESULT_SUCCESS:
		return {"error": "network failure (HTTPRequest result %d)" % result}
	var retry_after := 0.0
	for h in res[2]:
		if String(h).to_lower().begins_with("retry-after:"):
			retry_after = String(h).substr(12).strip_edges().to_float()
	return {"code": res[1], "body": (res[3] as PackedByteArray).get_string_from_utf8(), "retry_after": retry_after}


func _record(brief: Dictionary, advice: Advice) -> void:
	last_brief = brief
	last_advice = advice
	total_latency_ms += advice.latency_ms
	input_tokens += advice.input_tokens
	if not advice.ok:
		failures += 1
		errors[advice.error] = errors.get(advice.error, 0) + 1
	elif advice.deferred:
		deferrals += 1
	if log_path == "":
		return
	var f := FileAccess.open(log_path, FileAccess.READ_WRITE if FileAccess.file_exists(log_path) else FileAccess.WRITE)
	if f == null:
		return
	f.seek_end()
	f.store_line(JSON.stringify({"time": Time.get_datetime_string_from_system(), "backend": backend_name(),
		"model": model_id(), "state": brief, "advice": advice.to_dict()}))
	f.close()


func average_latency_ms() -> float:
	var calls := consults + monitors
	return total_latency_ms / float(calls) if calls > 0 else 0.0


func stats_summary() -> String:
	return "guide %s: %d goal questions, %d monitor checks, %d failed, %d deferred, %d retries, avg %.0f ms, %d input tokens" % [
		backend_name(), consults, monitors, failures, deferrals, retries, average_latency_ms(), input_tokens]
