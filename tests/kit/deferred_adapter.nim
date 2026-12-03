## A deferred provider for `meter_module` (INTERFACE §2.9.2): the meter kit
## module's symbols plus `_MODULE_async_api`, whose `submit` answers with the
## kit's own `_MODULE_dispatch`. In `dmInline` it completes and releases
## inside `submit`; in `dmHold` it parks the invocation for the test, which
## completes it from its own thread (`settle`). `request_cancel` is counted,
## and can be held at a gate or settle the invocation as CANCELLED.
## In every mode three channels of `read` are deferred to a thread of their own,
## for a test that cannot reach this library's variables (a Module Host):
## `AfterFull`, `UntilHook` and `AfterHook`.
##
## Its `_MODULE_init` keeps the invocation access of the initialization input,
## so `submit` and `request_cancel` can check that `current` returns the
## context the invocation carries (INTERFACE l.2125-2126).

{.used.}
import std/[atomics, os]
when defined(posix):
  from std/posix import Pthread, pthread_detach
import logos_sdk_common/abi/types
import logos_sdk_common/iface/outcome
from logos_sdk_common/base/entry import lcnCallback, lcnNoNimHeap
from logos_sdk/codegen/kitrt import kitEnter
import logos_sdk/testing/fixtures/meter_impl

type DeferredMode* = enum
  dmInline ## complete and release inside `submit`
  dmHold ## park the invocation for `settle`

const
  MaxHeld = 64
  HostWorkers* = 64 ## the Module Host's dispatch workers (`host/endpoint.nim`)
  AfterFull* = 40'u32
    ## settled once `HostWorkers` calls besides the deferred ones entered `submit`
  UntilHook* = 41'u32 ## settled once `request_cancel` ran
  AfterHook* = 42'u32 ## the same, so a consumer sees that it ran

var
  mode*: Atomic[int] ## a `DeferredMode`
  submits*, hooks*, ownerReleases*: Atomic[int]
  submitSawContext*, hookSawContext*: Atomic[int] ## `current` was the invocation's
  hookGate*: Atomic[bool] ## `request_cancel` waits while it is true
  inHook*: Atomic[int]
  settleOnCancel*: Atomic[bool] ## `request_cancel` completes CANCELLED and releases
  held: array[MaxHeld, Atomic[pointer]]
  modules: array[MaxHeld, Atomic[pointer]]
  accessState: Atomic[pointer]
  accessCurrent: Atomic[pointer]
  publishFn, publishData: Atomic[pointer] ## the latest initialization's
  publishes*: Atomic[int] ## initializations given a non-null publish callback

let Filling = cast[pointer](1) ## a slot being filled or taken: no invocation yet
let kit = meterModuleStaticSymbols()

proc symbol(suffix: string): pointer =
  for (name, p) in kit:
    if name == "logos_meter_module_MODULE_" & suffix:
      return p
  nil

let
  kitInit = cast[ModuleInitFn](symbol("init"))
  kitDispatch = cast[ModuleDispatchFn](symbol("dispatch"))
  kitFree = cast[ModuleFreeFn](symbol("free"))

proc resetDeferred*() =
  mode.store(ord(dmInline))
  submits.store(0)
  hooks.store(0)
  ownerReleases.store(0)
  publishes.store(0)
  submitSawContext.store(0)
  hookSawContext.store(0)
  hookGate.store(false)
  settleOnCancel.store(false)
  for i in 0 ..< MaxHeld:
    held[i].store(nil)
    modules[i].store(nil)

proc current(): ptr LogosInvocationContext =
  let f = cast[proc(state: pointer): ptr LogosInvocationContext {.
    cdecl, gcsafe, raises: []
  .}](accessCurrent.load)
  if f.isNil:
    nil
  else:
    f(accessState.load)

# The response owner: the kit's buffer, freed with its `_MODULE_free`.

type Owned = object
  module: ptr LogosModuleContext
  buf: ptr UncheckedArray[uint8]

proc releaseOwned(state: pointer) {.lcnCallback.} =
  let o = cast[ptr Owned](state)
  if o.buf != nil:
    kitFree(o.module, o.buf)
  deallocShared(o)
  ownerReleases += 1

proc settle*(
    module: ptr LogosModuleContext,
    inv: ptr LogosProviderInvocation,
    release = true,
    invalid = false,
) {.gcsafe.} =
  ## Completes `inv` with the kit's answer (with `invalid`: LOGOS_OK and no
  ## response, which breaks §2.9.2), then releases execution.
  var buf: ptr UncheckedArray[uint8] = nil
  var len: csize_t = 0
  let r = kitDispatch(
    module, inv.`method`, inv.paramsCbor, inv.paramsCborLen, addr buf, addr len
  )
  let o = cast[ptr Owned](allocShared0(sizeof(Owned)))
  o.module = module
  o.buf = buf
  let owner = LogosResponseOwner(state: o, release: releaseOwned)
  if invalid:
    inv.complete(inv, LogosResult(), nil, 0, owner)
  elif r.code == 0:
    inv.complete(inv, r, buf, len, owner)
  else:
    inv.complete(inv, r, nil, 0, owner)
  if release:
    inv.executionRelease(inv)

type Later = tuple[module, inv: pointer, channel: uint32]

var laterThreads: array[AfterFull .. AfterHook, Thread[Later]]

proc later(l: Later) {.thread.} =
  const Deferred = 3
  while (
    if l.channel == AfterFull: submits.load < HostWorkers + Deferred
    else: hooks.load == 0
  )
  :
    sleep(1)
  settle(
    cast[ptr LogosModuleContext](l.module), cast[ptr LogosProviderInvocation](l.inv)
  )

func channelOf(inv: ptr LogosProviderInvocation): uint32 =
  ## Of a `read` whose channel takes one CBOR byte after its head, else 0: the
  ## params are `{"channel": c}`.
  let n = int(inv.paramsCborLen)
  if n >= 2 and inv.paramsCbor[n - 2] == 0x18:
    uint32(inv.paramsCbor[n - 1])
  else:
    0

proc submit(
    module: ptr LogosModuleContext, inv: ptr LogosProviderInvocation
) {.cdecl, gcsafe, raises: [].} =
  kitEnter()
  submits += 1
  if current() == inv.context:
    submitSawContext += 1
  let channel = channelOf(inv)
  if channel in AfterFull .. AfterHook:
    try:
      createThread(
        laterThreads[channel], later, (pointer(module), pointer(inv), channel)
      )
    except ResourceExhaustedError:
      doAssert false, "no thread for a deferred call"
    when defined(posix):
      # Nobody joins it, and ThreadSanitizer reports an ended thread that is
      # neither joined nor detached when its host exits.
      discard pthread_detach(cast[Pthread](laterThreads[channel].handle))
    return
  if DeferredMode(mode.load) == dmInline:
    settle(module, inv)
    return
  for i in 0 ..< MaxHeld:
    var expected: pointer = nil
    if held[i].compareExchange(expected, Filling):
      modules[i].store(module)
      held[i].store(inv) # published last: the test takes it at once
      return
  doAssert false, "too many held invocations"

proc requestCancel(
    module: ptr LogosModuleContext, inv: ptr LogosProviderInvocation
) {.cdecl, gcsafe, raises: [].} =
  kitEnter()
  hooks += 1
  inHook += 1
  if current() == inv.context:
    hookSawContext += 1
  while hookGate.load:
    sleep(1)
  if settleOnCancel.load:
    for i in 0 ..< MaxHeld:
      if held[i].load == inv:
        modules[i].store(nil)
        held[i].store(nil) # last: the slot is free again
    inv.complete(
      inv,
      LogosResult(code: CErrorCode(ord(ecCancelled)), message: "cancelled"),
      nil,
      0,
      LogosResponseOwner(),
    )
    inv.executionRelease(inv)
  inHook -= 1

proc takeHeld*(
    seconds = 10
): (ptr LogosModuleContext, ptr LogosProviderInvocation) {.gcsafe.} =
  ## The oldest parked invocation, once there is one.
  var waited = 0
  while waited < seconds * 1000:
    for i in 0 ..< MaxHeld:
      let p = held[i].load
      if p != nil and p != Filling:
        var expected = p
        if held[i].compareExchange(expected, Filling):
          result = (
            cast[ptr LogosModuleContext](modules[i].load),
            cast[ptr LogosProviderInvocation](p),
          )
          held[i].store(nil)
          return
    sleep(1)
    inc waited
  (nil, nil)

proc heldCount*(): int =
  for i in 0 ..< MaxHeld:
    let p = held[i].load
    if p != nil and p != Filling:
      inc result

var api = LogosAsyncProviderApi(
  abiVersion: AsyncProviderAbiVersion,
  structSize: csize_t(sizeof(LogosAsyncProviderApi)),
  submit: submit,
  requestCancel: requestCancel,
)

proc asyncApi(): ptr LogosAsyncProviderApi {.
    cdecl, gcsafe, raises: [], lcnNoNimHeap: "a static descriptor"
.} =
  addr api

when compileOption("app", "lib"):
  # The library's own symbol: `deferredMeterSymbols` is the static table only.
  proc asyncApiSymbol(): ptr LogosAsyncProviderApi {.
      exportc: "logos_meter_module_MODULE_async_api",
      dynlib,
      cdecl,
      gcsafe,
      raises: [],
      lcnNoNimHeap: "a static descriptor"
  .} =
    addr api

proc init(
    input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.cdecl, gcsafe, raises: [].} =
  kitEnter()
  accessState.store(input.invocationAccess.state)
  accessCurrent.store(cast[pointer](input.invocationAccess.current))
  publishFn.store(cast[pointer](input.publish))
  publishData.store(input.publishUserData)
  if not input.publish.isNil:
    publishes += 1
  kitInit(input, outContext)

proc publishRaw*(name: cstring, payload: openArray[byte]): CErrorCode {.discardable.} =
  ## The module's own publish callback, as its code would call it, and the
  ## status it returns.
  let f = cast[LogosPublishFn](publishFn.load)
  f(
    publishData.load,
    name,
    (
      if payload.len == 0: nil
      else: cast[ptr UncheckedArray[uint8]](unsafeAddr payload[0])
    ),
    csize_t(payload.len),
  )

proc deferredMeterSymbols*(): seq[(string, pointer)] =
  ## The meter's table with this `_MODULE_init` and a `_MODULE_async_api`.
  for (name, p) in kit:
    if name == "logos_meter_module_MODULE_init":
      result.add((name, cast[pointer](init)))
    else:
      result.add((name, p))
  result.add(("logos_meter_module_MODULE_async_api", cast[pointer](asyncApi)))
