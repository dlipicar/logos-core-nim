## A native module written with the lcn-gen kit for `stopper_module`
## (`tests/kit/stopper_module.cddl`): the provider the preparation tests call
## (Tier 5 wave 3 step W3-S; DECISIONS G562-G564).
##
## Instances `stopper-0` to `stopper-7` map to fixed slots of atomics, so
## nothing the garbage collector owns is shared between the test thread and
## the Runtime's workers. Each instance learns its id from `get_self` during
## `_MODULE_init`. Per slot:
##
## - `prepares`, `resumes`: the calls of `prepare` and `resume`, with the
##   monotonic time (ns) each began;
## - `prepare {hold_ms}` holds that long, or until the invocation is cancelled
##   (`cancelled` counts those), and fails with MODULE_ERROR when `fail`;
## - `count` answers `prepares`;
## - destroy records its time and the `prepares` it saw, and holds while
##   `destroyGate` is set.

{.used.} # imported by the tests for the C symbols it exports
import std/[atomics, monotimes, os, strutils, times]
import ../generated/stopper_module_kit
import logos_sdk/kit/rcclient

const
  StopperSlots* = 8
  StopperTimes* = 16

type StopperSlot* = object
  prepares*: Atomic[int]
  prepareNs*: array[StopperTimes, Atomic[int64]]
  resumes*: Atomic[int]
  resumeNs*: array[StopperTimes, Atomic[int64]]
  cancelled*: Atomic[int] ## holds that saw their invocation cancelled
  holding*: Atomic[int] ## `prepare` calls holding now
  destroys*: Atomic[int]
  destroyNs*: Atomic[int64]
  destroySaw*: Atomic[int] ## `prepares` when destroy began
  destroyGate*: Atomic[bool]

var stopper*: array[StopperSlots, StopperSlot]

type Stopper* = ref object
  slot: int
  services: ModuleServices

proc stopperInstance*(slot: int): string =
  "stopper-" & $slot

proc slotOf(instance: string): int =
  if not instance.startsWith("stopper-"):
    return -1
  try:
    let n = parseInt(instance[8 .. ^1])
    if n >= 0 and n < StopperSlots: n else: -1
  except ValueError:
    -1

proc resetStopper*() =
  ## Every slot back to its initial values; call in each test's setup.
  for i in 0 ..< StopperSlots:
    stopper[i].prepares.store(0)
    stopper[i].resumes.store(0)
    stopper[i].cancelled.store(0)
    stopper[i].holding.store(0)
    stopper[i].destroys.store(0)
    stopper[i].destroyNs.store(0)
    stopper[i].destroySaw.store(0)
    stopper[i].destroyGate.store(false)
    for k in 0 ..< StopperTimes:
      stopper[i].prepareNs[k].store(0)
      stopper[i].resumeNs[k].store(0)

proc prepareTimesNs*(slot: int): seq[int64] =
  for k in 0 ..< min(stopper[slot].prepares.load, StopperTimes):
    result.add(stopper[slot].prepareNs[k].load)

proc resumeTimesNs*(slot: int): seq[int64] =
  for k in 0 ..< min(stopper[slot].resumes.load, StopperTimes):
    result.add(stopper[slot].resumeNs[k].load)

proc initModule(_: type Stopper, init: ModuleInit): Result[Stopper, InvocationFailure] =
  let me = call(
    init.services.runtimeControl,
    "get_self",
    LogosNSRuntimeControlGetSelfRequest(),
    LogosNSRuntimeControlGetSelfResponse,
  ).valueOr:
    return err(failure(ecModule, "stopper: get_self: " & $error))
  let i = slotOf(me.consumer.module_instance_id)
  if i < 0:
    return err(failure(ecModule, "stopper: not a stopper-<n> instance"))
  ok(Stopper(slot: i, services: init.services))

proc destroyModule(m: Stopper) =
  let s = addr stopper[m.slot]
  s.destroySaw.store(s.prepares.load)
  s.destroyNs.store(getMonoTime().ticks)
  while s.destroyGate.load:
    sleep(2)
  s.destroys += 1

proc `prepare`(
    m: Stopper, request: StopperPrepareRequest
): Result[StopperPrepareResponse, InvocationFailure] =
  let s = addr stopper[m.slot]
  let k = s.prepares.fetchAdd(1)
  if k < StopperTimes:
    s.prepareNs[k].store(getMonoTime().ticks)
  let hold = int64(request.hold_ms.get(0))
  if hold > 0:
    s.holding += 1
    let until = getMonoTime() + initDuration(milliseconds = hold)
    while getMonoTime() < until and not m.services.isCancelled:
      sleep(1)
    if m.services.isCancelled:
      s.cancelled += 1
    s.holding -= 1
  if request.fail.get(false):
    return err(failure(ecModule, "stopper: this preparation fails"))
  ok(StopperPrepareResponse(calls: uint32(s.prepares.load)))

proc `resume`(
    m: Stopper, request: StopperResumeRequest
): Result[StopperResumeResponse, InvocationFailure] =
  let s = addr stopper[m.slot]
  let k = s.resumes.fetchAdd(1)
  if k < StopperTimes:
    s.resumeNs[k].store(getMonoTime().ticks)
  ok(StopperResumeResponse(calls: uint32(s.resumes.load)))

proc `count`(
    m: Stopper, request: StopperCountRequest
): Result[StopperCountResponse, InvocationFailure] =
  ok(StopperCountResponse(calls: uint32(stopper[m.slot].prepares.load)))

proc `secret`(
    m: Stopper, request: StopperSecretRequest
): Result[StopperSecretResponse, InvocationFailure] =
  ok(StopperSecretResponse(calls: 0))

exportStopperModule(Stopper)
