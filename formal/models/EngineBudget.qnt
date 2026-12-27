// EngineBudgetLedger (mac/Packages/ChessCore/Sources/ChessCore/EngineBudget.swift), as used by
// EngineController.analyze: time is recorded per position key, so revisiting a position resumes its budget.
// State mapping: spent/extended/unlimited mirror the ledger's dictionaries for two keys, with whole seconds and
// epsilon 0. Actions: think (record one second for the shown key), visit (analyze another position),
// keepThinking (extend), reset (new game / settings reset). The 2000-key eviction is outside this model.
module EngineBudget {
  pure val Keys = Set("a", "b")
  pure val Budget = 2

  var spent: str -> int
  var extended: str -> int
  var unlimited: Set[str]
  // Ghost state: the key was exhausted and nothing that legitimately grants time has happened since.
  var wasExhausted: Set[str]

  pure def cap(ext: str -> int, k: str): int = if (ext.get(k) > Budget) ext.get(k) else Budget
  def exhausted(k: str): bool = not(unlimited.contains(k)) and cap(extended, k) - spent.get(k) <= 0

  action init = all {
    spent' = Keys.mapBy(k => 0), extended' = Keys.mapBy(k => 0), unlimited' = Set(), wasExhausted' = Set(),
  }

  // Live analysis runs only while the key is not exhausted (EngineController pauses with reason .budget).
  action think(guarded: bool, k: str): bool = all {
    not(guarded) or not(exhausted(k)),
    spent.get(k) < 3 * Budget, // model bound
    spent' = spent.set(k, spent.get(k) + 1),
    extended' = extended, unlimited' = unlimited,
    val nowExhausted = not(unlimited.contains(k)) and cap(extended, k) - (spent.get(k) + 1) <= 0
    wasExhausted' = if (nowExhausted) wasExhausted.union(Set(k)) else wasExhausted,
  }

  // Model bound: at most a few extensions per key keeps the state space finite.
  action keepThinking(k: str): bool = all {
    spent.get(k) < 2 * Budget,
    extended' = extended.set(k, spent.get(k) + Budget),
    spent' = spent, unlimited' = unlimited,
    wasExhausted' = wasExhausted.exclude(Set(k)),
  }

  action reset: bool = all {
    spent' = Keys.mapBy(k => 0), extended' = Keys.mapBy(k => 0), unlimited' = Set(), wasExhausted' = Set(),
  }

  action visitWith(restartsBudget: bool, k: str): bool = all {
    spent' = if (restartsBudget) spent.set(k, 0) else spent,
    extended' = extended, unlimited' = unlimited, wasExhausted' = wasExhausted,
  }

  action stepWith(restartsBudget: bool, guarded: bool): bool = {
    nondet k = Keys.oneOf()
    any { think(guarded, k), keepThinking(k), reset, visitWith(restartsBudget, k) }
  }

  // Bouncing between positions never restarts a spent budget: only Keep thinking or a reset grants more time.
  val budgetSticky = Keys.forall(k => wasExhausted.contains(k) implies exhausted(k))
  // Keep thinking grants at most one more budget period from the moment it is pressed.
  val boundedSpend = Keys.forall(k => spent.get(k) <= cap(extended, k))
}

module Ledger {
  import EngineBudget.* from "./EngineBudget"
  action step = stepWith(false, true)
}

// A ledger keyed by visit instead of by position: going back to a position starts a full budget again.
module LedgerBefore {
  import EngineBudget.* from "./EngineBudget"
  action step = stepWith(true, true)
}

// A controller that keeps searching after the budget is spent.
module LedgerUnguarded {
  import EngineBudget.* from "./EngineBudget"
  action step = stepWith(false, false)
}
