## INTERFACE §2.5, §2.9, §5.2; RUNTIME §3.4, §4.1, §6.4, §7.3, §7.5, §9.3: the
## native bindings the engine gives module code.
##
## Each execution attempt gets one Runtime Control binding, the engine's
## publish callback and one invocation-access closure (`AttemptServices`),
## passed in its initialization input. `materialize_route` makes route handles
## (`HandleState`). Both live on the shared heap and hold plain values only, so
## any thread may use them.
##
## Every operation runs on its caller's thread. What depends on Runtime-owned
## state (bindings, routes, subscriptions, authorization, provider readiness)
## is decided by one round trip to the Runtime thread, which orders it with
## every other change. What only needs the selected contract (validation,
## payload commitments, copies) stays on the caller's thread, which loads its
## own copy of the schemas it needs (`base/perthread`).
##
## The call paths are in `invoke.nim`, events in `events.nim`, Runtime
## Control subscriptions in `rcevents.nim`, asynchronous calls in
## `asynccall.nim`; this module wires them into the vtables.

{.push raises: [], gcsafe.}

import std/[atomics, locks]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/base/[entrymarks, ptrset]
import logos_sdk_common/cbor/utf8
import logos_sdk_common/hash/hashinput
import logos_sdk_common/iface/[accept, outcome, payload, surface]
import logos_sdk_common/contracts/rc_types
import
  ./[
    asynccall, callside, events, hostsup, invoke, plumbing, rcaddress, rcevents, subend
  ]
import ./transported

export callside.AttemptServices

# The Runtime Control binding --------------------------------------------------------

proc servicesOf(b: ptr LogosRuntimeControlBinding): ptr AttemptServices =
  cast[ptr AttemptServices](b.state)

proc rcCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §5.2; RUNTIME §9, §9.3]
  bindingEnter()
  if outBuf == nil or outLen == nil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method` == nil or (params == nil and paramsLen != 0):
    return status(ecInvalidParams, "null method or request")
  let s = servicesOf(binding)
  let bytes =
    if params == nil:
      newSeq[byte]()
    else:
      view(params, paramsLen)
  let r = rcInvoke(s.engine, $s.instance, $s.attempt, $`method`, bytes)
  if r.isErr:
    return status(r.error)
  give(r.get, outBuf, outLen)

proc rcReleaseResponseOp(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    responseLen: csize_t,
) {.cdecl, lcnNoNimHeap: "releaseGiven: zeroes and frees a C allocation".} =
  releaseGiven(response) # [DECISIONS G276]

proc rcSubscribeOp(
    binding: ptr LogosRuntimeControlBinding,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE l.3868; G178] `rcevents.rcSubscribe`.
  bindingEnter()
  let s = servicesOf(binding)
  rcSubscribe(s.engine, $s.instance, $s.attempt, eventName, handler, userData, outId)

proc rcUnsubscribeOp(
    binding: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE l.3868; G178] `rcevents.rcUnsubscribe`.
  bindingEnter()
  let s = servicesOf(binding)
  rcUnsubscribe(s.engine, $s.instance, $s.attempt, id)

proc rcConnectRemoteOp(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    expectedRoot: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
): LogosResult {.cdecl.} =
  bindingEnter()
  if outBinding != nil:
    outBinding.vtable = nil
    outBinding.state = nil
  checkConnectRemoteInput(endpoint, endpointLen, expectedRoot).isOkOr:
    return status(error)
  # [SPEC INTERFACE l.3877; IFC-0940] Decoding and schema failures carry
  # their validation detail.
  let v = decodePayload(view(endpoint, endpointLen)).valueOr:
    return status(toFailure(error))
  rcSchema().checkPath("logos.runtime_control.runtime_endpoint", v).isOkOr:
    return status(
      InvocationFailure(
        code: ecInvalidParams,
        detail: Opt.some(invalidParamsDetail(iprSchemaMismatch, Opt.some(error))),
      )
    )
  # [SPEC INTERFACE l.3874-3876; IFC-0939] A schema-valid endpoint that
  # omits the Runtime identity, selects a non-remote address or names this
  # Runtime is INVALID_PARAMS without validation detail, in that order; after
  # those three, so is a remote address whose `profile` or `alpn`
  # contradicts its transport [reading: RUNTIME l.2704, Fable synthesis
  # §14.2]. All before anything that can answer NOT_AUTHORISED.
  let ep = fromChecked(LogosNSRuntimeControlRuntimeEndpoint, v)
  let remote = ep.address.remoteAddress
  if ep.runtime_instance_id.isNone:
    return status(ecInvalidParams, "the endpoint names no Runtime")
  if remote.isNone:
    return status(ecInvalidParams, "the endpoint's address is not remote")
  let s = servicesOf(binding)
  if ep.runtime_instance_id.get == s.engine.call(Request(kind: rqIdentity)).id:
    return status(ecInvalidParams, "the endpoint names this Runtime")
  if remote.get.mismatching:
    return status(
      ecInvalidParams, "the address does not match the profile its transport selects"
    )
  # [SPEC RUNTIME l.1682-1683] A valid endpoint names no enrolled Runtime:
  # this Runtime has no enrollments yet. [IFC-0941 deferred] Authentication
  # and transport failures keep their codes once a connect path exists.
  status(ecNotAuthorised, "not authorised")

proc rcReleaseOp(
    binding: ptr LogosRuntimeControlBinding
) {.cdecl, lcnNoNimHeap: "does nothing".} =
  ## [SPEC INTERFACE §5.2 l.3899] The initialization input's binding is
  ## borrowed and never released by the module; a release is ignored [IMPL].
  discard

proc rcPrepareCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.9, §2.9.1; RUNTIME §7.5 l.1282-1293]
  bindingEnter()
  let s = servicesOf(binding)
  prepare(
    s.engine,
    rc = true,
    s.instance,
    s.attempt,
    FixedText(),
    0,
    nil,
    `method`,
    params,
    paramsLen,
    options,
    callbacks,
    outCall,
  )

# Route handles ------------------------------------------------------------------------

var routeVtable: LogosRouteVtable

proc deadHandle(op: string): LogosResult =
  writeDiagnostic(
    "[logos-core] route-handle misuse: " & op & " on released or invalid handle"
  )
  status(ecInvalidParams, "route handle is released or invalid")

proc routeCallOp(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §5.2; RUNTIME §4.1, §6.4, §7.5] (`invoke.nim`)
  bindingEnter()
  if outBuf == nil or outLen == nil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method` == nil or params == nil or paramsLen == 0:
    return status(ecInvalidParams, "null method or empty request")
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    return deadHandle("call")
  defer:
    dropHandle(h)
  # [DECISIONS G276] The request copy, the response and a failure's
  # diagnostics are zeroed once handed on, on every exit.
  var request = view(params, paramsLen)
  var r =
    if h.conn != 0:
      # [I90] A transported handle: the Request goes on its link.
      linkCall(h, $`method`, request)
    else:
      routeCall(h, $`method`, request)
  wipe(request)
  result =
    if r.isErr:
      status(r.error)
    else:
      give(r.get, outBuf, outLen)
  wipe(r)

proc routeReleaseResponseOp(
    route: ptr LogosRouteHandle, response: ptr UncheckedArray[uint8], len: csize_t
) {.cdecl, lcnNoNimHeap: "releaseGiven: zeroes and frees a C allocation".} =
  ## The Runtime's copy: the provider's buffer is long released. It is zeroed
  ## to the size it was given with, before it is freed [DECISIONS G276].
  releaseGiven(response)

proc routeSubscribeOp(
    route: ptr LogosRouteHandle,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.5; RUNTIME §4.4] (`events.nim`); [I90] through the
  ## handle's link when it is transported.
  bindingEnter()
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    return deadHandle("subscribe")
  defer:
    dropHandle(h)
  if h.conn != 0:
    return linkSubscribe(h, eventName, handler, userData, outId)
  subscribe(h, eventName, handler, userData, outId)

proc routeUnsubscribeOp(
    route: ptr LogosRouteHandle, id: LogosSubscriptionId
): LogosResult {.cdecl.} =
  bindingEnter()
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    return deadHandle("unsubscribe")
  defer:
    dropHandle(h)
  if h.conn != 0:
    return linkUnsubscribe(h, id)
  unsubscribe(h, id)

proc routePrepareCallOp(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.9.1; RUNTIME §4.1 l.827-831] The call keeps the
  ## handle's consumer, route, path generation and contract (`asynccall.nim`).
  bindingEnter()
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    if outCall != nil:
      outCall.vtable = nil
      outCall.state = nil
    return deadHandle("prepare_call")
  defer:
    dropHandle(h)
  prepare(
    h.engine,
    rc = false,
    h.consumer,
    h.attempt,
    h.route,
    h.generation,
    h.blob,
    `method`,
    params,
    paramsLen,
    options,
    callbacks,
    outCall,
    link = h.conn,
  )

proc routeObserveEndOp(
    route: ptr LogosRouteHandle, handler: LogosRouteEndHandler, userData: pointer
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.5 l.1442-1465] Installation is ordered with
  ## termination on the Runtime thread; an already terminal handle returns its
  ## retained code and installs nothing.
  bindingEnter()
  if handler.isNil:
    return status(ecInvalidParams, "a null handler")
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    return deadHandle("observe_end")
  defer:
    dropHandle(h)
  let reply = h.engine.call(
    Request(
      kind: rqObserveEnd,
      origin: moduleOrigin($h.consumer),
      route: $h.route,
      handle: h,
      handler: handler,
      userData: userData,
    )
  )
  if reply.error.isSome:
    return status(reply.error.get)
  LogosResult()

proc routeReleaseOp(route: ptr LogosRouteHandle) {.cdecl.} =
  ## [SPEC INTERFACE §2.5 l.1461-1468, l.1484, l.1484-1487, §5.2 l.3895-3897,
  ## l.3926-3930] The handle's subscriptions are deactivated and no callback
  ## begins after release; a handler, terminal callback or subscription-end
  ## report already running on another thread is waited for (G225). The
  ## logical route and the calls prepared through the handle stay as they
  ## are.
  bindingEnter()
  let h = claimLiveHandle(route, addr routeVtable)
  if h == nil:
    writeDiagnostic(
      "[logos-core] route-handle misuse: release of already-released or invalid handle"
    )
    return
  let me = getThreadId()
  h.subEnd.suppress()
  let reply = h.engine.call(
    Request(
      kind: rqReleaseHandle,
      origin: moduleOrigin($h.consumer),
      route: $h.route,
      handle: h,
      generation: h.generation,
    )
  )
  quiesce(reply.subs)
  var selfEnd, selfSubEnd = false
  withLock h.lock:
    if h.cb == cbScheduled:
      h.cb = cbSuppressed
    if h.cb == cbRunning and h.cbRunner == me and me != 0:
      selfEnd = true
    if h.subEnd.runningOn(me):
      selfSubEnd = true
    while (h.cb == cbRunning and h.cbRunner != me) or h.subEnd.busyOther(me):
      wait(h.cond, h.lock)
  if selfEnd:
    writeDiagnostic(
      "[logos-core] route-handle misuse: route handle released from its own observe_end callback"
    )
  if selfSubEnd:
    writeDiagnostic(
      "[logos-core] route-handle misuse: route handle released from its own observe_subscription_end callback"
    )
  dropHandle(h)

proc routeObserveSubscriptionEndOp(
    route: ptr LogosRouteHandle, handler: LogosSubscriptionEndHandler, userData: pointer
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The handle's one registration
  ## (`subend`), with `observe_end`'s rules: a null handler is INVALID_PARAMS,
  ## and a terminal handle returns its retained code and installs nothing
  ## (l.1459; DECISIONS I105).
  bindingEnter()
  if handler.isNil:
    return status(ecInvalidParams, "a null subscription-end handler")
  let h = borrowLiveHandle(route, addr routeVtable)
  if h == nil:
    return deadHandle("observe_subscription_end")
  defer:
    dropHandle(h)
  let reply = h.engine.call(
    Request(
      kind: rqSubEndAdmit, origin: moduleOrigin($h.consumer), route: $h.route, handle: h
    )
  )
  if reply.error.isSome:
    return status(reply.error.get)
  h.subEnd.register(handler, userData)

routeVtable = LogosRouteVtable(
  abiVersion: RouteVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRouteVtable)),
  call: routeCallOp,
  releaseResponse: routeReleaseResponseOp,
  subscribe: routeSubscribeOp,
  unsubscribe: routeUnsubscribeOp,
  release: routeReleaseOp,
  prepareCall: routePrepareCallOp,
  observeEnd: routeObserveEndOp,
  observeSubscriptionEnd: routeObserveSubscriptionEndOp,
)

proc rcMaterializeOp(
    binding: ptr LogosRuntimeControlBinding,
    routeId: cstring,
    expectedRoot: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
    outRoute: ptr LogosRouteHandle,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §5.2 l.3901-3924; RUNTIME §4.1] Input and construction
  ## input are checked here; ownership, readiness and the recorded contract
  ## on the Runtime thread, which reports a root mismatch only after them.
  ## [G177] Each handle is its own invocation-path generation.
  bindingEnter()
  if outRoute == nil:
    return status(ecInvalidParams, "null route output")
  outRoute.vtable = nil
  outRoute.state = nil
  checkMaterializeInput(routeId, expectedRoot, schema, schemaLen).isOkOr:
    return status(error)
  let id = $routeId
  if id.len == 0 or id.len > 128 or not isValidUtf8(id):
    return status(ecInvalidParams, "a route id has 1 to 128 UTF-8 bytes")
  let root: Digest = expectedRoot[]
  # [SPEC INTERFACE §5.2 l.3917-3918] Malformed or invalid construction input
  # is INVALID_PARAMS without detail [IMPL: detail is only permitted].
  let set = acceptSchemaResponse(
    schema.toOpenArray(0, int(schemaLen) - 1), AcceptOptions(system: true)
  ).valueOr:
    return status(ecInvalidParams, "invalid construction input: " & error)
  let s = binding.servicesOf
  let h = createShared(HandleState)
  h.engine = s.engine
  h.consumer = s.instance
  h.attempt = s.attempt
  h.route = fixed(id)
  h.root = root
  h.blob = newBlob(root, schema, int(schemaLen), s.engine.payloadDepth)
  h.generation = nextGeneration()
  h.refs.store(1)
  initLock(h.lock)
  initCond(h.cond)
  let reply = s.engine.call(
    Request(
      kind: rqMaterialize,
      origin: moduleOrigin($s.instance),
      attempt: $s.attempt,
      route: id,
      root: root,
      rebuilt: set.primary.root == root,
      handle: h,
    )
  )
  if reply.error.isSome:
    freeHandle(h)
    return status(reply.error.get)
  h.conn = reply.conn
  if set.primary.root == root:
    cacheSelected(root, set, s.engine.payloadDepth)
  registerLiveHandle(h)
  outRoute.vtable = addr routeVtable
  outRoute.state = h
  LogosResult()

proc rcObserveSubscriptionEndOp(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    userData: pointer,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one registration (`subend`).
  bindingEnter()
  servicesOf(binding).subEnd.register(handler, userData)

var rcVtable = LogosRuntimeControlVtable(
  abiVersion: RuntimeControlVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
  call: rcCallOp,
  releaseResponse: rcReleaseResponseOp,
  subscribe: rcSubscribeOp,
  unsubscribe: rcUnsubscribeOp,
  materializeRoute: rcMaterializeOp,
  connectRemote: rcConnectRemoteOp,
  release: rcReleaseOp,
  prepareCall: rcPrepareCallOp,
  observeSubscriptionEnd: rcObserveSubscriptionEndOp,
)

# What the engine uses ----------------------------------------------------------------

proc newAttemptServices*(e: Engine, instance, attempt: string): ptr AttemptServices =
  ## The Runtime Control binding, publish state and invocation-access state of
  ## one attempt.
  result = createShared(AttemptServices)
  result.engine = e
  result.instance = fixed(instance)
  result.attempt = fixed(attempt)
  result.binding = LogosRuntimeControlBinding(vtable: addr rcVtable, state: result)

proc adoptHost*(s: ptr AttemptServices, h: Host) =
  ## [plan §2.6] The attempt's Module Host; the services keep its reference.
  s.host = h

proc freeAttemptServices*(s: ptr AttemptServices) =
  ## Once the attempt's context is destroyed, or its initialization made none.
  ## A hosted attempt's go with its host, which may still be reaped.
  if s == nil:
    return
  # [SPEC INTERFACE l.1954] No subscription-end report of the binding begins
  # now; a direct binding's report jobs have all ended (`rcHandlers`, and no
  # job before `_MODULE_init` returned), and a hosted binding's ends go to
  # its host with no job (`engine.endRc`).
  s.subEnd.suppress()
  freeContracts(s)
  if s.host != nil:
    let h = cast[Host](s.host)
    s.host = nil
    h.freeWith(s)
    dropHost(h)
  else:
    freeShared(s)

func attemptOf*(s: ptr AttemptServices): string =
  $s.attempt

proc declareContractOp(
    publishUserData: pointer,
    root: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
) {.
    cdecl,
    lcnOwnRuntime: "the realizer calls it on its own thread, before _MODULE_init (I106)"
.} =
  ## [SPEC INTERFACE l.3351; DECISIONS I106] `InitServices.declareContract`:
  ## the realizer, before `_MODULE_init`.
  let s = cast[ptr AttemptServices](publishUserData)
  if s == nil or root == nil or schema == nil:
    return
  s.declareContract(
    Digest(root[]), schema.toOpenArray(0, int(schemaLen) - 1), s.engine.payloadDepth
  )

proc fill*(services: var InitServices, s: ptr AttemptServices) =
  ## [SPEC RUNTIME §7.4 l.1224-1241] The attempt's Runtime Control binding, the
  ## engine's publish callback and invocation access: every attempt gets the
  ## same non-null callback, with its own user data.
  services.runtimeControl = addr s.binding
  services.publish = publishOp
  services.publishUserData = s
  services.invocationAccess = LogosInvocationAccess(state: s, current: currentOp)
  services.declareContract = declareContractOp

func linkOf*(handle: pointer): uint64 =
  ## [I90] Runtime thread: a handle's link; 0 for a direct handle.
  cast[ptr HandleState](handle).conn

proc blobOfHandle*(handle: pointer): ptr SchemaBlob =
  cast[ptr HandleState](handle).blob

proc installEnd*(handle: pointer, handler: LogosRouteEndHandler, userData: pointer) =
  ## Runtime thread: the handle's one terminal observer.
  let h = cast[ptr HandleState](handle)
  withLock h.lock:
    h.handler = handler
    h.userData = userData

proc scheduleEnd*(handle: pointer, code: ErrorCode) =
  ## Runtime thread: the handle's path became terminal and a worker will run
  ## its observer (`runEnd`), which holds a reference until it is done.
  let h = cast[ptr HandleState](handle)
  discard h.refs.fetchAdd(1)
  withLock h.lock:
    h.code = CErrorCode(ord(code))
    h.cb = cbScheduled

proc runEnd*(handle: pointer) =
  ## Worker thread: the terminal callback, once, unless release suppressed it.
  let h = cast[ptr HandleState](handle)
  var run = false
  withLock h.lock:
    if h.cb == cbScheduled:
      h.cb = cbRunning
      h.cbRunner = getThreadId()
      run = true
  if run:
    h.handler(h.code, h.userData)
    withLock h.lock:
      h.cbRunner = 0
      h.cb = cbDone
      broadcast(h.cond)
  dropHandle(h)

when defined(lcnTestHooks):
  proc endKeyForTests*(handle: pointer): pointer =
    ## [DECISIONS G466] Test hook: the terminal callback `runEnd` runs.
    let h = cast[ptr HandleState](handle)
    withLock h.lock:
      result = cast[pointer](h.handler)
