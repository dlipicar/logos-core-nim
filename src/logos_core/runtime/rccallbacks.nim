## The module callbacks of `connect_remote` bindings: event handlers,
## subscription-end reports and completions of prepared calls (INTERFACE §2.5,
## §2.9.1, §5.2; DECISIONS G710).
##
## A `CbLane` is one thread that runs the callbacks of one consumer attempt, in
## the order they were handed over. An attempt has at most two: one for its
## handlers and reports, one for its completions, so a handler that blocks
## delays neither another consumer nor its own completions.
##
## A `CbGate` stands for one subscription, one subscription-end registration or
## one prepared call. Every callback of it begins through the gate; whoever
## gives the callback's state back shuts the gate and waits until nothing runs.
## The thread that runs the callback never waits for itself.

{.push raises: [], gcsafe.}

import std/[atomics, locks, typedthreads]
import results
import logos_sdk_common/abi/types
import logos_sdk_common/base/[entry, perthread]
import logos_sdk_common/iface/[outcome, provider]
import ./[callside, entryframe]

type
  CbGate* = object
    refs: Atomic[int]
    lock: Lock
    cond: Cond
    shut: bool ## no callback begins from now on
    settled: bool ## a call's completion has returned
    runner: int ## the thread inside the callback; 0: none
    queued: int ## events handed over whose handler has not begun

  CbKind* = enum
    ckEvent
    ckSubEnd
    ckComplete
    ckStop

  CbJob* = object
    kind*: CbKind
    gate*: ptr CbGate
    outer*: ptr CbGate ## an event's binding
    eventFn*: LogosEventHandler
    subEndFn*: LogosSubscriptionEndHandler
    complete*: LogosAsyncCompleteFn
    userData*: pointer
    eventName*: string
    subId*: LogosSubscriptionId
    code*: ErrorCode
    ok*: bool
    bytes*: seq[byte]
    failure*: InvocationFailure

  CbLane* = object
    jobs: Channel[CbJob]
    thread: Thread[ptr CbLane]
    finished: Atomic[bool]
    next*: ptr CbLane ## the owner's list

# Gates --------------------------------------------------------------------------------------

proc newGate*(): ptr CbGate =
  result = createShared(CbGate)
  initLock(result.lock)
  initCond(result.cond)
  result.refs.store(1)

proc retain*(g: ptr CbGate): ptr CbGate {.discardable.} =
  discard g.refs.fetchAdd(1)
  g

proc drop*(g: ptr CbGate) =
  if g != nil and g.refs.fetchSub(1) == 1:
    deinitCond(g.cond)
    deinitLock(g.lock)
    freeShared(g)

proc shut*(g: ptr CbGate) =
  ## [SPEC INTERFACE l.1408, l.1477, l.1484] No callback begins after this; the
  ## ones handed over and not begun are discarded.
  withLock g.lock:
    g.shut = true
    broadcast(g.cond)

proc quiesce*(g: ptr CbGate) =
  ## [SPEC INTERFACE l.1416-1427, l.1484] Waits until no other thread is inside
  ## the callback. Once the gate is shut none can begin.
  let me = getThreadId()
  withLock g.lock:
    while g.runner != 0 and g.runner != me:
      wait(g.cond, g.lock)

proc awaitSettled*(g: ptr CbGate) =
  ## [SPEC INTERFACE l.2038-2046] Waits until the completion has returned, or
  ## was suppressed because its consumer attempt ended.
  let me = getThreadId()
  withLock g.lock:
    while g.runner != me and not (g.settled or (g.shut and g.runner == 0)):
      wait(g.cond, g.lock)

proc admitEvent*(g: ptr CbGate, bound: int): bool =
  ## [SPEC INTERFACE l.1471-1473] Whether one more event may be handed over:
  ## not once `bound` of them wait for their handler.
  withLock g.lock:
    result = not g.shut and g.queued < bound
    if result:
      inc g.queued

proc begun(g: ptr CbGate) =
  ## One event no longer waits for its handler.
  withLock g.lock:
    dec g.queued

proc enter(g: ptr CbGate): bool =
  if g == nil:
    return true
  withLock g.lock:
    result = not g.shut
    if result:
      g.runner = getThreadId()

proc leave(g: ptr CbGate, settled = false) =
  if g == nil:
    return
  withLock g.lock:
    g.runner = 0
    if settled:
      g.settled = true
    broadcast(g.cond)

# Lanes --------------------------------------------------------------------------------------

proc ownerReleaseShared(state: pointer) {.lcnCallback.} =
  if state != nil:
    deallocShared(state)

proc run(j: var CbJob) =
  ## [SPEC INTERFACE l.1411-1414, l.2046-2056] What the callback borrows lives
  ## for the invocation; a completion's response is the module's to free.
  case j.kind
  of ckEvent:
    barrier:
      j.eventFn(
        cstring(j.eventName),
        (
          if j.bytes.len == 0: nil
          else: cast[ptr UncheckedArray[uint8]](addr j.bytes[0])
        ),
        csize_t(j.bytes.len),
        j.userData,
      )
  of ckSubEnd:
    barrier:
      j.subEndFn(j.subId, CErrorCode(ord(j.code)), j.userData)
  of ckComplete:
    if j.ok:
      let n = j.bytes.len
      let buf = cast[ptr UncheckedArray[uint8]](allocShared0(max(n, 1)))
      if n > 0:
        copyMem(buf, addr j.bytes[0], n)
      let owner = LogosResponseOwner(state: buf, release: ownerReleaseShared)
      barrier:
        j.complete(j.userData, LogosResult(), buf, csize_t(n), owner)
    else:
      var msg = j.failure.message.get("")
      var st = LogosResult(code: CErrorCode(ord(j.failure.code)))
      if msg.len > 0:
        st.message = cstring(msg)
      barrier:
        j.complete(j.userData, st, nil, 0, LogosResponseOwner())
  of ckStop:
    discard

proc laneLoop(l: ptr CbLane) =
  while true:
    var j = l.jobs.recv()
    if j.kind == ckStop:
      return
    if j.kind == ckEvent:
      j.gate.begun()
    if j.outer.enter():
      if j.gate.enter():
        j.run()
        j.gate.leave(settled = j.kind == ckComplete)
      j.outer.leave()
    drop(j.outer)
    drop(j.gate)

proc laneMain(l: ptr CbLane) {.thread.} =
  ## A Runtime-owned thread: `wait_for_shutdown` from a callback is NOT_READY,
  ## as from any module code the Runtime runs.
  markRuntimeThread()
  laneLoop(l)
  releasePerThread()
  l.finished.store(true)

proc newLane*(): ptr CbLane =
  ## Nil when the thread cannot start.
  let l = createShared(CbLane)
  l.jobs.open()
  try:
    createThread(l.thread, laneMain, l)
  except ResourceExhaustedError:
    l.jobs.close()
    freeShared(l)
    return nil
  l

proc post*(l: ptr CbLane, job: sink CbJob) =
  ## The job keeps its gates until it ran or was discarded.
  discard retain(job.gate)
  if job.outer != nil:
    discard retain(job.outer)
  l.jobs.send(job)

proc stop*(l: ptr CbLane) =
  ## Its thread ends once the callbacks handed over so far have.
  l.jobs.send(CbJob(kind: ckStop))

proc reap*(l: ptr CbLane): bool =
  ## Frees a stopped lane whose thread is done; false while it still runs.
  if not l.finished.load:
    return false
  joinThread(l.thread)
  l.jobs.close()
  freeShared(l)
  true

{.pop.}
