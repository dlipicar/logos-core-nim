## [RUN-0587; DECISIONS G571] [IMPL] A remote listener process's fold of
## failed handshakes, before they go to logosd as `handshake_failed`
## (`carrier.cddl`). Pure: the caller gives the time, in milliseconds of a
## monotonic clock, and sends what comes back.
##
## A fold key is a failure's (cause, step), and no report merges two keys.
## A key with no open window reports its failure at once, with count 1, and
## opens a window of `FoldWindowMs`; failures in an open window are held, and
## reported together when it ends. A window that held failures opens the next,
## twice as wide, up to `FoldWindowMaxMs`; a quiet window (one that held none)
## closes, so the key's next failure is reported at once and its window is
## back to `FoldWindowMs`. Counts saturate at 2^64 - 1.
##
## The bound: a key reports at most once at its first failure and once per
## window end. There are 15 keys (authentication with steps 0, 1, 2 and 4 to
## 10; enrollment; timeout; tls; local; over_bound), so a listener sends at
## most 15 reports a second, and under a steady flood of every key 15 a
## minute (REMOTE.md).

{.push raises: [].}

import std/[algorithm, tables]
import results
import ../transport/tls/params

export params

const
  FoldWindowMs* = 1_000'i64 ## [G571] a key's first window
  FoldWindowMaxMs* = 60_000'i64 ## [G571] its widest, while it keeps failing

type
  FoldKey = tuple[cause: FailureCause, step: int] ## step -1: none

  Slot = object
    held: uint64 ## failures since the key's last report
    windowMs: int64
    endsAt: int64

  FailFold* = object
    slots: Table[FoldKey, Slot]

  FoldReport* = object
    failure*: HandshakeFailure
    count*: uint64

func keyOf(f: HandshakeFailure): FoldKey =
  (f.cause, f.step.get(-1))

func failureOf(k: FoldKey): HandshakeFailure =
  HandshakeFailure(
    cause: k.cause, step: (if k.step < 0: Opt.none(int) else: Opt.some(k.step))
  )

func report(k: FoldKey, count: uint64): FoldReport =
  FoldReport(failure: failureOf(k), count: count)

proc add*(fold: var FailFold, f: HandshakeFailure, now: int64): Opt[FoldReport] =
  ## One failure at `now`: the report to send at once, for a key with no
  ## window open; none when the failure is held for its window's end.
  let k = keyOf(f)
  fold.slots.withValue(k, slot):
    if slot.held < high(uint64):
      inc slot.held
    return Opt.none(FoldReport)
  fold.slots[k] = Slot(held: 0, windowMs: FoldWindowMs, endsAt: now + FoldWindowMs)
  Opt.some(report(k, 1))

proc due*(fold: FailFold): Opt[int64] =
  ## When the next window ends; none when no window is open.
  for slot in fold.slots.values:
    if result.isNone or slot.endsAt < result.get:
      result = Opt.some(slot.endsAt)

proc sorted(reports: var seq[FoldReport]) =
  reports.sort(
    proc(a, b: FoldReport): int =
      cmp(keyOf(a.failure), keyOf(b.failure))
  )

proc tick*(fold: var FailFold, now: int64): seq[FoldReport] =
  ## The windows that ended by `now`: each that held failures reports them and
  ## opens the next, twice as wide (to `FoldWindowMaxMs`), from `now`; a quiet
  ## one closes. Reports in key order.
  var quiet: seq[FoldKey]
  for k, slot in fold.slots.mpairs:
    if slot.endsAt > now:
      continue
    if slot.held == 0:
      quiet.add(k)
    else:
      result.add(report(k, slot.held))
      slot.held = 0
      slot.windowMs = min(slot.windowMs * 2, FoldWindowMaxMs)
      slot.endsAt = now + slot.windowMs
  for k in quiet:
    fold.slots.del(k)
  result.sorted()

proc flush*(fold: var FailFold): seq[FoldReport] =
  ## At a stop: every held count, in key order; the fold is then empty.
  for k, slot in fold.slots.pairs:
    if slot.held > 0:
      result.add(report(k, slot.held))
  fold.slots.clear()
  result.sorted()

proc windowOf*(fold: FailFold, f: HandshakeFailure): Opt[int64] =
  ## The width of `f`'s key's open window; none when it has none.
  fold.slots.withValue(keyOf(f), slot):
    return Opt.some(slot.windowMs)
  Opt.none(int64)

{.pop.}
