// SnapshotAccumulator (mac/Packages/ChessCore/Sources/ChessCore/SnapshotAccumulator.swift).
// State mapping: pending = the [multipv: UCIInfo] dictionary reduced to multipv -> depth, pendingDepth = 0 for nil,
// lastPrimary = 0 for nil, expected = expectedPVs. Action mapping: one `accumulate(info)` call per step, where info
// is (multipv, depth, isBound); infos without a score or PV return nil before any state change and are not modelled.
// The published snapshot is recorded in pub* variables (pubDepths = the depths of its PVs).
module SnapshotAccumulator {
  pure val MaxPV = 3
  pure val MaxDepth = 4

  type Acc = { pending: int -> int, pendingDepth: int, lastPrimary: int, expected: int }
  type Out = { acc: Acc, published: bool, pubKeys: Set[int], pubDepths: Set[int], depth: int }

  pure def contiguous(p: int -> int): bool = 1.to(p.keys().size()).forall(k => p.keys().contains(k))

  pure def complete(a: Acc, multipv: int, depth: int): Out =
    if (a.pending.keys().size() >= a.expected and 1.to(a.expected).forall(k => a.pending.keys().contains(k)))
      val lineKeys = 1.to(a.expected)
      val depths = lineKeys.map(k => a.pending.get(k))
      { acc: { ...a, pending: Map(), pendingDepth: 0 }, published: true, pubKeys: lineKeys, pubDepths: depths,
        depth: depths.fold(MaxDepth + 1, (m, d) => if (d < m) d else m) }
    else { acc: a, published: false, pubKeys: Set(), pubDepths: Set(), depth: 0 }

  pure def none(a: Acc): Out = { acc: a, published: false, pubKeys: Set(), pubDepths: Set(), depth: 0 }

  // guardSecondaries = false is the design without the "same depth" guard on secondary lines.
  pure def accumulate(a: Acc, multipv: int, depth: int, isBound: bool, guardSecondaries: bool): Out =
    if (multipv == 1)
      if (isBound) none(a)
      else if (a.lastPrimary > 0 and depth <= a.lastPrimary) none(a)
      else
        val learned =
          if (a.pendingDepth > 0 and a.pending.keys().size() > 0 and a.pending.keys().size() < a.expected and contiguous(a.pending))
            a.pending.keys().size()
          else a.expected
        complete({ pending: Map(1 -> depth), pendingDepth: depth, lastPrimary: depth, expected: learned }, multipv, depth)
    else if (guardSecondaries and a.pendingDepth != depth) none(a)
    else if (not(guardSecondaries) and a.pendingDepth == 0) none(a)
    else
      val e = if (multipv > a.expected) multipv else a.expected
      complete({ ...a, pending: a.pending.put(multipv, depth), expected: e }, multipv, depth)

  var acc: Acc
  var published: bool
  var pubKeys: Set[int]
  var pubDepths: Set[int]
  var pubDepth: int
  var lastPubDepth: int
  var prevPubDepth: int
  // The accumulate() argument of the last step, so traces can be replayed through the Swift type.
  var input: { multipv: int, depth: int, isBound: bool }

  action initWith(expected: int): bool = all {
    acc' = { pending: Map(), pendingDepth: 0, lastPrimary: 0, expected: expected },
    published' = false, pubKeys' = Set(), pubDepths' = Set(), pubDepth' = 0, lastPubDepth' = 0, prevPubDepth' = 0,
    input' = { multipv: 0, depth: 0, isBound: false },
  }

  action stepWith(guardSecondaries: bool): bool = {
    nondet multipv = 1.to(MaxPV).oneOf()
    nondet depth = 1.to(MaxDepth).oneOf()
    nondet isBound = Set(false, true).oneOf()
    val o = accumulate(acc, multipv, depth, isBound, guardSecondaries)
    all {
      acc' = o.acc,
      published' = o.published,
      pubKeys' = o.pubKeys,
      pubDepths' = o.pubDepths,
      pubDepth' = o.depth,
      prevPubDepth' = if (o.published) lastPubDepth else prevPubDepth,
      lastPubDepth' = if (o.published) o.depth else lastPubDepth,
      input' = { multipv: multipv, depth: depth, isBound: isBound },
    }
  }

  // A published snapshot never mixes depths.
  val noMixedDepths = published implies pubDepths.size() == 1
  // A published snapshot carries every line 1..expectedPVs.
  val completeLines = published implies (pubKeys == 1.to(acc.expected) and pubKeys.size() >= 1)
  // Published depths strictly increase.
  val depthIncreases = published implies pubDepth > prevPubDepth
  val snapshotInvariant = noMixedDepths and completeLines and depthIncreases
}

module Accumulator {
  import SnapshotAccumulator.* from "./SnapshotAccumulator"
  action init = { nondet e = 1.to(MaxPV).oneOf() initWith(e) }
  action step = stepWith(true)
}

// The design without the depth guard on secondary lines: a late multipv 2 from the previous depth is mixed in.
module AccumulatorBefore {
  import SnapshotAccumulator.* from "./SnapshotAccumulator"
  action init = { nondet e = 1.to(MaxPV).oneOf() initWith(e) }
  action step = stepWith(false)
}
