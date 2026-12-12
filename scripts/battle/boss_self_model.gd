class_name BossSelfModel
extends RefCounted
## SELF-AWARENESS of the boss: what it knows about its own condition and about
## how wrong its planning model has been in this battle.
##
## [PlanModel] assumes the heroes pass between boss actions. After every boss
## decision the brain stores what that relaxed model predicts for the next boss
## turn ([method expect]); at the next decision [method observe] compares the
## prediction with the real state. The differences are the heroes' doing:
## damage to the boss, heals and shields on heroes (or a boss miss), a stun.
## From these SURPRISES it keeps running estimates (damage taken per round,
## rounds left to live, how often a running plan is broken, who undoes plans)
## that the [LlmGuide] reads, and it tells the brain when the boss's own status
## has changed enough to rethink the current plan (self-check replanning). It
## also keeps the decision model's latest self-assessment (probability of
## falling within 3 rounds, of defending being better) for later reports.

## Rounds averaged by [method damage_rate].
const WINDOW := 3
## Rounds of damage history kept.
const HISTORY := 8
## Reported as "rounds to live" while the boss takes no damage.
const SAFE_ROUNDS := 99
## Prior of [method plan_break_rate]: PRIOR_BREAKS broken plans in PRIOR_ROUNDS rounds.
const PRIOR_BREAKS := 0.5
const PRIOR_ROUNDS := 4.0

var actor := -1
var rounds := 0                          ## boss decisions observed
var damage_history: Array[int] = []      ## unpredicted loss of HP + shield per round, latest last
var stuns := 0                           ## boss turns lost to a stun
var hero_gains: Dictionary = {}          ## hero index -> HP + shield gained beyond the model's prediction
var last_surprises: Array[String] = []   ## readable surprises of the latest round
var plans_finished := 0                  ## plans that ran to the end or reached their goal
var plans_broken := 0                    ## plans dropped because the heroes made them stale
var plans_rethought := 0                 ## plans dropped by a self-check
var plan_rounds := 0                     ## hero turns a running plan was exposed to
## Latest self-assessment from the guide: {"danger": p, "defend": p, "boss_turn": n}
## (a probability is -1 when that question was not asked).
var assessment: Dictionary = {}

var _predicted: PlanModel.PlanState = null
var _status_at_plan: Dictionary = {}


# --- Observation ------------------------------------------------------------------

## Start of a boss decision: compares the real [param state] with the
## prediction made after the previous boss action.
func observe(state: PlanModel.PlanState) -> void:
	actor = state.actor
	rounds += 1
	last_surprises.clear()
	if _predicted != null and actor >= 0:
		var lost := _effective(_predicted, actor) - _effective(state, actor)
		damage_history.append(maxi(0, lost))
		if damage_history.size() > HISTORY:
			damage_history.pop_front()
		if lost > 0:
			last_surprises.append("I lost %d HP/shield that my model did not predict" % lost)
		for h in state.alive_units(BattleSim.other(state.side_of(actor))):
			var gain := _effective(state, h) - _effective(_predicted, h)
			if gain > 0:
				hero_gains[h] = hero_gains.get(h, 0) + gain
				last_surprises.append("%s has %d more HP/shield than my model predicted (healed, shielded, or I missed)" % [
					state.sim.units[h].display_name(), gain])
	if actor >= 0 and state.actor_stunned:
		stuns += 1
		last_surprises.append("I am stunned and lose this turn")
	_predicted = null


## End of a boss decision: what the relaxed model expects at the next boss turn
## if the heroes pass after [param action] (null or a pass = stunned turn).
func expect(state: PlanModel.PlanState, action: BattleAction) -> void:
	if state.actor < 0 or not state.is_alive(state.actor):
		_predicted = null
	elif action == null or action.is_pass():
		_predicted = PlanModel.apply_pass(state)
	elif action.unit == state.actor:
		_predicted = PlanModel.apply(state, PlanModel.PlanAction.make(action.unit, action.skill, action.targets))
	else:
		_predicted = null


static func _effective(state: PlanModel.PlanState, i: int) -> int:
	return state.hp.get(i, 0) + state.shield.get(i, 0)


# --- Plan bookkeeping (called by the brain) ---------------------------------------

## A new plan starts now: remember the boss's status for [method status_change].
func plan_started(state: PlanModel.PlanState) -> void:
	_status_at_plan = {"low_hp": state.has_flag(state.actor, "low_hp"), "phase2": state.has_flag(state.actor, "phase2")}


## Self-check: a change in the boss's own status since the plan was made that
## opens goals the plan never weighed ("" = none). Falling below 50 % HP
## unlocks Regrow and the Recover goal; phase 2 unlocks Thorn Storm.
func status_change(state: PlanModel.PlanState) -> String:
	if _status_at_plan.is_empty():
		return ""
	if state.has_flag(state.actor, "low_hp") and not _status_at_plan.get("low_hp", false):
		return "I fell below 50% HP"
	if state.has_flag(state.actor, "phase2") and not _status_at_plan.get("phase2", false):
		return "phase 2 began"
	return ""


## Keeps the guide's self-assessment (probabilities from its yes/no
## questions); a probability below 0 (not asked) leaves the old value.
func record_assessment(danger: float, defend: float) -> void:
	if danger < 0.0 and defend < 0.0:
		return
	if danger >= 0.0:
		assessment["danger"] = snappedf(danger, 0.01)
	if defend >= 0.0:
		assessment["defend"] = snappedf(defend, 0.01)
	assessment["boss_turn"] = rounds


# --- Estimates ----------------------------------------------------------------------

## Average unpredicted loss of HP + shield per round over the last [constant WINDOW] rounds.
func damage_rate() -> float:
	if damage_history.is_empty():
		return 0.0
	var recent := damage_history.slice(maxi(0, damage_history.size() - WINDOW))
	var total := 0
	for x in recent:
		total += x
	return float(total) / float(recent.size())


## Boss turns left at the current damage rate ([constant SAFE_ROUNDS] when unhurt).
func rounds_to_live(state: PlanModel.PlanState) -> int:
	var rate := damage_rate()
	if rate < 0.5:
		return SAFE_ROUNDS
	return mini(SAFE_ROUNDS, ceili(float(_effective(state, state.actor)) / rate))


## Chance that the heroes break a running plan in one round. Starts from a
## prior of 0.5 breaks in 4 rounds (12.5 %, about the rate the default planner
## measures in the Tahap 4 experiments) so the first rounds are not read as
## "never" or "always".
func plan_break_rate() -> float:
	return (plans_broken + PRIOR_BREAKS) / (plan_rounds + PRIOR_ROUNDS)


## Share of boss turns lost to stuns so far.
func stun_rate() -> float:
	return float(stuns) / float(rounds) if rounds > 0 else 0.0


# --- Reports ------------------------------------------------------------------------

## The boss's view of itself, for the guide's brief.
func summary(state: PlanModel.PlanState) -> Dictionary:
	var a := state.actor
	var statuses: Array[String] = []
	for flag in state.flags.get(a, {}).keys():
		statuses.append("%s already used" % String(flag).trim_prefix("used_") if String(flag).begins_with("used_") else String(flag))
	if state.has_flag(a, "low_hp"):
		statuses.append("below 50% HP")
	return {
		"hp": state.hp.get(a, 0),
		"max_hp": state.max_hp(a),
		"shield": state.shield.get(a, 0),
		"burning_turns": state.burn.get(a, 0),
		"statuses": statuses,
		"ultimate_charge_pct": roundi(100.0 * state.ult / BattleSim.ULT_MAX),
		"potions": state.potions,
		"damage_taken_per_round": snappedf(damage_rate(), 0.1),
		"rounds_to_live": rounds_to_live(state),
		"turns_lost_to_stun": stuns,
		"boss_turns_so_far": rounds,
		"last_self_assessment": assessment.duplicate() if not assessment.is_empty() else "none yet",
	}


## How the battle departed from the planner's predictions, for the guide's brief.
func accuracy(state: PlanModel.PlanState) -> Dictionary:
	var gains := {}
	for h in hero_gains:
		gains[state.sim.units[h].display_name()] = hero_gains[h]
	return {
		"last_round_surprises": last_surprises.duplicate(),
		"plans_finished": plans_finished,
		"plans_broken_by_heroes": plans_broken,
		"plans_dropped_by_self_check": plans_rethought,
		"plan_break_rate_per_round": snappedf(plan_break_rate(), 0.01),
		"stun_rate_per_turn": snappedf(stun_rate(), 0.01),
		"hero_recovery_beyond_model": gains,
	}


## One line for the debug overlay.
func describe(state: PlanModel.PlanState) -> String:
	var rtl := rounds_to_live(state)
	return "HP %d/%d +%d shield, taking %.1f/round, %s to live, plans broken %d/%d rounds, stunned %d" % [
		state.hp.get(state.actor, 0), state.max_hp(state.actor), state.shield.get(state.actor, 0), damage_rate(),
		"safe" if rtl >= SAFE_ROUNDS else "~%d rounds" % rtl, plans_broken, plan_rounds, stuns]
