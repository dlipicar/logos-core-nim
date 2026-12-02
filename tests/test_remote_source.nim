## Remote routes on the source side (Step 5-7a-4; DECISIONS G416, G572, G574,
## G575; RUNTIME §4.4, §9.3; INTERFACE §5.2; TRANSPORT §8.1.1, §8.4.1).
##
## Covers both an honest two-Runtime pair (`support/remotepair.nim`, real built-in
## Capability Authority on target and optional real CA on source) and a scripted
## TLS target (`support/scriptedtarget.nim`) for adversarial Hello, peer identity,
## descriptor validation, ticket offer counting, marked-method refusal, dial-side
## handshake failure folding, and G575 stop-deadline enforcement.

when defined(posix) or defined(windows):
  import std/[atomics, monotimes, os, times, typedthreads]
  import unittest2
  import results
  import logos_sdk_common/abi/types
  import logos_sdk_common/cbor
  import logos_sdk_common/contracts/rc_types
  import logos_sdk_common/iface/[accept, outcome]
  import logos_sdk_common/testing/specdata
  import logos_sdk/testing/generated/[meter_module_calls, meter_module_types]
  import ../src/logos_core/runtime/[authz, engine, plumbing, remotesup]
  import ../src/logos_core/testing/[shortdir, slowdown, tls_fixtures]
  import ./support/[remotepair, scriptedtarget]

  let
    repo = currentSourcePath().parentDir.parentDir
    work = repo / "build" / "remote-source"
  removeDir(work)
  createDir(work)

  let
    shortBase = makeShortBase("lcnrs", "/c999/src/logos_remote_12345678.sock")
    partyA = newParty(IdA)
    partyB = newParty(IdB)
    partyC = newParty(IdC)

  var caseNum = 0

  proc nextCaseDir(): (string, string) =
    inc caseNum
    let w = work / ("c" & $caseNum)
    let s = shortBase / ("c" & $caseNum)
    createDir(w)
    createDir(s)
    (w, s)

  proc rcCall(
      rc: ptr LogosRuntimeControlBinding, meth: string, params: seq[byte]
  ): tuple[code: ErrorCode, bytes: seq[byte], msg: string] =
    var outBuf: ptr UncheckedArray[uint8]
    var outLen: csize_t
    let p =
      if params.len == 0:
        nil
      else:
        cast[ptr UncheckedArray[uint8]](unsafeAddr params[0])
    let r = rc.vtable.call(
      rc, cstring(meth), p, csize_t(params.len), addr outBuf, addr outLen
    )
    result.code = ErrorCode(r.code)
    if r.message != nil:
      result.msg = $r.message
    if result.code == ecOk and outBuf != nil and outLen > 0:
      result.bytes = newSeq[byte](int(outLen))
      copyMem(addr result.bytes[0], outBuf, int(outLen))
      rc.vtable.releaseResponse(rc, outBuf, outLen)

  proc connectRem(
      rc: ptr LogosRuntimeControlBinding,
      runtimeId: string,
      port: uint16,
      rcRoot: Digest,
      outB: var LogosRuntimeControlBinding,
  ): tuple[code: ErrorCode, msg: string] =
    let ep = endpointBytes(runtimeId, port)
    var root = ContractRoot(rcRoot)
    let r = rc.vtable.connectRemote(
      rc,
      cast[ptr UncheckedArray[uint8]](unsafeAddr ep[0]),
      csize_t(ep.len),
      addr root,
      addr outB,
    )
    (ErrorCode(r.code), (if r.message == nil: "" else: $r.message))

  proc establishOn(
      rb: ptr LogosRuntimeControlBinding,
      key: string,
      root: Digest,
      provider: string,
      access = LogosNSRuntimeControlRouteAccess(),
  ): tuple[code: ErrorCode, routes: seq[LogosNSRuntimeControlRouteRecord], msg: string] =
    let req = encode(
      LogosNSRuntimeControlEstablishRouteRequest(
        request_key: key,
        contract: SchemaCommitment(schema_root: @root),
        cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
          kind: LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
        ),
        provider: Opt.some(LogosNSRuntimeModuleProviderAddress(provider: provider)),
        access: access,
      )
    ).tryGet
    let r = rcCall(rb, "establish_route", req)
    if r.code != ecOk:
      return (r.code, @[], r.msg)
    let resp = LogosNSRuntimeControlEstablishRouteResponse.decode(r.bytes).tryGet
    (ecOk, resp.routes, "")

  proc materializeOn(
      rb: ptr LogosRuntimeControlBinding,
      routeId: string,
      root: Digest,
      schema: seq[byte],
      outH: var LogosRouteHandle,
  ): tuple[code: ErrorCode, msg: string] =
    var cr = ContractRoot(root)
    let r = rb.vtable.materializeRoute(
      rb,
      cstring(routeId),
      addr cr,
      cast[ptr UncheckedArray[uint8]](unsafeAddr schema[0]),
      csize_t(schema.len),
      addr outH,
    )
    (ErrorCode(r.code), (if r.message == nil: "" else: $r.message))

  proc callRoute(
      h: ptr LogosRouteHandle, meth: string, params: seq[byte]
  ): tuple[code: ErrorCode, bytes: seq[byte], msg: string] =
    var outBuf: ptr UncheckedArray[uint8]
    var outLen: csize_t
    let p =
      if params.len == 0:
        nil
      else:
        cast[ptr UncheckedArray[uint8]](unsafeAddr params[0])
    let r =
      h.vtable.call(h, cstring(meth), p, csize_t(params.len), addr outBuf, addr outLen)
    result.code = ErrorCode(r.code)
    if r.message != nil:
      result.msg = $r.message
    if result.code == ecOk and outBuf != nil and outLen > 0:
      result.bytes = newSeq[byte](int(outLen))
      copyMem(addr result.bytes[0], outBuf, int(outLen))
      h.vtable.releaseResponse(h, outBuf, outLen)

  proc waitUntil(cond: proc(): bool {.gcsafe.}, ms = 5_000 * Slow): bool =
    let dl = getMonoTime() + initDuration(milliseconds = ms)
    while getMonoTime() < dl:
      if cond():
        return true
      sleep(10)
    cond()

  var
    asyncDoneFlag: Atomic[bool]
    asyncDoneCode: Atomic[int]
    evCount: Atomic[int]

  proc onAsyncDone(
      userData: pointer,
      res: LogosResult,
      buf: ptr UncheckedArray[uint8],
      len: csize_t,
      owner: LogosResponseOwner,
  ) {.cdecl, gcsafe, raises: [].} =
    asyncDoneCode.store(int(res.code))
    if owner.release != nil:
      owner.release(owner.state)
    asyncDoneFlag.store(true)

  proc onMeterEvent(
      name: cstring, data: ptr UncheckedArray[uint8], len: csize_t, userData: pointer
  ) {.cdecl, gcsafe, raises: [].} =
    discard evCount.fetchAdd(1)

  # Helpers for G575 unresponsive-target thread test
  type HangArgs = object
    rb: ptr LogosRuntimeControlBinding
    done: ptr Atomic[bool]
    code: ptr Atomic[int]

  proc hangThread(a: HangArgs) {.thread.} =
    let r = rcCall(a.rb, "get_self", @[0xA0'u8])
    a.code[].store(ord(r.code))
    a.done[].store(true)

  suite "run.remote_source: honest two-Runtime pair (G416, G572, G574)":
    test "[RUN-0043] [RUN-0044] [RUN-0337] [RUN-0339] [RUN-0341] [IFC-0493] [IFC-0494] [IFC-0495] [IFC-0496] [IFC-0498] [IFC-0499] [IFC-0500] [IFC-0502] [TRN-0209] [TRN-0231] connect_remote, establish, materialize, call, async RC, subscribe, and release leaving sessions open":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()

      var rb: LogosRuntimeControlBinding
      let cr = connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb)
      if cr.code != ecOk:
        echo "connectRem FAILED: code=", cr.code, " msg=", cr.msg
      require cr.code == ecOk
      require rb.vtable != nil

      # [IFC-0494] connect_remote on acquired remote binding -> INVALID_PARAMS
      var rb2: LogosRuntimeControlBinding
      let nested = connectRem(addr rb, partyB.id, p.dstPort, p.rcRoot, rb2)
      check nested.code == ecInvalidParams
      check rb2.vtable == nil

      # Async call on remote binding (`list_routes` or `get_readiness`)
      asyncDoneFlag.store(false)
      asyncDoneCode.store(-1)
      let empty = @[0xA0'u8]
      var opts = LogosAsyncOptions(
        abiVersion: AsyncCallAbiVersion, structSize: csize_t(sizeof(LogosAsyncOptions))
      )
      var cbs = LogosAsyncCallbacks(
        abiVersion: AsyncCallAbiVersion,
        structSize: csize_t(sizeof(LogosAsyncCallbacks)),
        complete: onAsyncDone,
      )
      var ac: LogosAsyncCall
      let pr = rb.vtable.prepareCall(
        addr rb,
        "list_routes",
        cast[ptr UncheckedArray[uint8]](unsafeAddr empty[0]),
        csize_t(empty.len),
        addr opts,
        addr cbs,
        addr ac,
      )
      check ErrorCode(pr.code) == ecOk
      ac.vtable.submit(addr ac)
      check waitUntil(
        proc(): bool =
          asyncDoneFlag.load
      )
      check ErrorCode(asyncDoneCode.load) == ecOk
      ac.vtable.release(addr ac)

      # Establish remote route to meter-1
      let est = establishOn(addr rb, "k1", p.meterRoot, p.meterP)
      check est.code == ecOk
      check est.routes.len == 1
      let routeId = est.routes[0].route
      check est.routes[0].consumer.runtime_instance_id == partyA.id
      check est.routes[0].consumer.module_instance_id == "c1"

      # Materialize through remote binding
      var h: LogosRouteHandle
      let mat = materializeOn(addr rb, routeId, p.meterRoot, p.meterSchema, h)
      if mat.code != ecOk:
        echo "materialize FAILED: code=", mat.code, " msg=", mat.msg
      require mat.code == ecOk
      require h.vtable != nil

      # [RUN-0341] [IFC-0502] Releasing the remote binding closes the RC
      # connection while leaving established routes and open sessions usable.
      rb.vtable.release(addr rb)

      # Call meter_module.read over the remote provider session
      let readReq = encode(MeterReadRequest(channel: 1)).tryGet
      let readRes = callRoute(addr h, "read", readReq)
      check readRes.code == ecOk
      let reading = MeterReadResponse.decode(readRes.bytes).tryGet
      check reading.label.len > 0

      # Subscribe to meter event over remote provider session (channel 15 publishes meter.changed_event)
      evCount.store(0)
      var subId: LogosSubscriptionId
      let sr =
        h.vtable.subscribe(addr h, "meter.changed_event", onMeterEvent, nil, addr subId)
      check ErrorCode(sr.code) == ecOk
      let pubReq = encode(MeterReadRequest(channel: 15)).tryGet
      let pubRes = callRoute(addr h, "read", pubReq)
      check pubRes.code == ecOk
      check waitUntil(
        proc(): bool =
          evCount.load >= 1
      )
      check ErrorCode(h.vtable.unsubscribe(addr h, subId).code) == ecOk

      h.vtable.release(addr h)

    test "[RUN-0535] [RUN-1125] [TXT-0163] single-use ticket local refusal, local renew_route/close_route forwarding via G572 once-only connection, and consumer isolation":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(
        w,
        s,
        partyA,
        partyB,
        partyC,
        PairOpts(dstAllowVault: true, withSecondConsumer: true),
      )
      defer:
        p.finish()

      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      let est = establishOn(addr rb, "k-once", p.meterRoot, p.meterP)
      check est.code == ecOk
      let routeId = est.routes[0].route

      # First materialize spends the one-time ticket
      var h1: LogosRouteHandle
      check materializeOn(addr rb, routeId, p.meterRoot, p.meterSchema, h1).code == ecOk
      # Second materialize without renew_route fails locally with NOT_AUTHORISED
      var h2: LogosRouteHandle
      check materializeOn(addr rb, routeId, p.meterRoot, p.meterSchema, h2).code ==
        ecNotAuthorised

      # Release the remote binding so renew_route/close_route must use G572 once-only conn
      rb.vtable.release(addr rb)

      # [RUN-1125] c2 naming c1's remote route gets NOT_AUTHORISED
      let renOther = rcCall(
        p.c2Rc,
        "renew_route",
        encode(
          LogosNSRuntimeControlRenewRouteRequest(request_key: "r-other", route: routeId)
        ).tryGet,
      )
      check renOther.code == ecNotAuthorised

      # [TXT-0163] [G572] c1 renews its remote route through its LOCAL binding
      let renOk = rcCall(
        p.c1Rc,
        "renew_route",
        encode(
          LogosNSRuntimeControlRenewRouteRequest(request_key: "r-c1", route: routeId)
        ).tryGet,
      )
      check renOk.code == ecOk

      # Materializing the locally-renewed remote route through LOCAL binding succeeds!
      var h3: LogosRouteHandle
      check materializeOn(p.c1Rc, routeId, p.meterRoot, p.meterSchema, h3).code == ecOk
      let readReq = encode(MeterReadRequest(channel: 2)).tryGet
      let r3 = callRoute(addr h3, "read", readReq)
      check r3.code == ecOk

      # [G572] c1 closes its remote route through its LOCAL binding
      let clsOk = rcCall(
        p.c1Rc,
        "close_route",
        encode(LogosNSRuntimeControlCloseRouteRequest(route: routeId)).tryGet,
      )
      check clsOk.code == ecOk

      # Subsequent call on h3 fails NOT_READY
      check callRoute(addr h3, "read", readReq).code == ecNotReady

      h1.vtable.release(addr h1)
      h3.vtable.release(addr h3)

    test "[SPEC RUNTIME l.3072-3081] an establish_route or renew_route replay over a remote binding returns its retained record, without `invocation`":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()
      var rb: LogosRuntimeControlBinding
      require connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      defer:
        rb.vtable.release(addr rb)
      let first = establishOn(addr rb, "k-replay", p.meterRoot, p.meterP)
      require first.code == ecOk
      check first.routes[0].invocation.isSome
      let again = establishOn(addr rb, "k-replay", p.meterRoot, p.meterP)
      require again.code == ecOk
      require again.routes.len == 1
      check again.routes[0].route == first.routes[0].route
      check again.routes[0].invocation.isNone
      # The replay took nothing from the route: its ticket is still there.
      let route = first.routes[0].route
      var h: LogosRouteHandle
      require materializeOn(addr rb, route, p.meterRoot, p.meterSchema, h).code == ecOk
      let readReq = encode(MeterReadRequest(channel: 1)).tryGet
      check callRoute(addr h, "read", readReq).code == ecOk
      h.vtable.release(addr h)
      # A replayed route gets its next descriptor through `renew_route` (l.3081),
      # whose own replay has none either.
      proc renewed(): LogosNSRuntimeControlRenewRouteResponse =
        let r = rcCall(
          addr rb,
          "renew_route",
          encode(
            LogosNSRuntimeControlRenewRouteRequest(request_key: "k-ren", route: route)
          ).tryGet,
        )
        check r.code == ecOk
        if r.code == ecOk:
          result = LogosNSRuntimeControlRenewRouteResponse.decode(r.bytes).tryGet

      check renewed().route.invocation.isSome
      check renewed().route.invocation.isNone
      require materializeOn(addr rb, route, p.meterRoot, p.meterSchema, h).code == ecOk
      check callRoute(addr h, "read", readReq).code == ecOk
      h.vtable.release(addr h)

    test "[SPEC RUNTIME l.3079-3082] a replayed route this Runtime has no record of is renewed for its next descriptor":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()
      # The first answer is lost with its connection: the target keeps the result.
      let st = startScriptedTarget(
        ScriptConfig(
          server: partyB,
          client: partyA,
          mode: smGoodDescRejectSession,
          providerName: MeterModule,
          providerRoot: p.meterRoot,
          routeId: "route-replayed",
          replayed: true,
        )
      )
      defer:
        stopScriptedTarget(st)
      var rb: LogosRuntimeControlBinding
      require connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
      defer:
        rb.vtable.release(addr rb)
      let est = establishOn(addr rb, "k-lost", p.meterRoot, "p-scripted")
      require est.code == ecOk
      check est.routes[0].invocation.isNone
      var h: LogosRouteHandle
      check materializeOn(addr rb, "route-replayed", p.meterRoot, p.meterSchema, h).code ==
        ecNotAuthorised
      check st.ticketOffers.load == 0
      # Through the local binding: forwarded to the Runtime that owns the route.
      check rcCall(
        p.c1Rc,
        "renew_route",
        encode(
          LogosNSRuntimeControlRenewRouteRequest(
            request_key: "k-lost-ren", route: "route-replayed"
          )
        ).tryGet,
      ).code == ecOk
      check materializeOn(addr rb, "route-replayed", p.meterRoot, p.meterSchema, h).code ==
        ecNotAuthorised
      check st.ticketOffers.load == 1

    test "[RUN-1093] [SPEC RUNTIME l.588, l.3341] a remote route its consumer's stop closed is not revived for the consumer's next attempt":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()
      var rb: LogosRuntimeControlBinding
      require connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      let est = establishOn(addr rb, "k-stop", p.meterRoot, p.meterP)
      require est.code == ecOk
      let route = est.routes[0].route
      var h: LogosRouteHandle
      require materializeOn(addr rb, route, p.meterRoot, p.meterSchema, h).code == ecOk
      h.vtable.release(addr h)
      require p.src.stop("c1").tryGet.state == msUnloaded
      rb.vtable.release(addr rb)
      require p.src.start("c1").tryGet.state == msReady
      let rc = lastClientRc()
      var rb2: LogosRuntimeControlBinding
      require connectRem(rc, partyB.id, p.dstPort, p.rcRoot, rb2).code == ecOk
      defer:
        rb2.vtable.release(addr rb2)

      # The stop closed it at the Runtime that owns it too.
      proc readyThere(): bool =
        let r = rcCall(
          addr rb2,
          "list_routes",
          encode(LogosNSRuntimeControlListRoutesRequest()).tryGet,
        )
        doAssert r.code == ecOk
        for rec in LogosNSRuntimeControlListRoutesResponse.decode(r.bytes).tryGet.routes:
          if rec.route == route and
              rec.state.kind == LogosNSRuntimeControlRouteStateKind.Ready:
            return true

      check waitUntil(
        proc(): bool =
          {.cast(gcsafe).}:
            not readyThere()
      )
      check rcCall(
        addr rb2,
        "renew_route",
        encode(
          LogosNSRuntimeControlRenewRouteRequest(
            request_key: "k-stop-ren", route: route
          )
        ).tryGet,
      ).code == ecNotReady
      # The same key is a replay: the retained record, and no live route (l.3082).
      let replayed = establishOn(addr rb2, "k-stop", p.meterRoot, p.meterP)
      require replayed.code == ecOk
      check replayed.routes[0].route == route
      check replayed.routes[0].invocation.isNone
      var h2: LogosRouteHandle
      check materializeOn(addr rb2, route, p.meterRoot, p.meterSchema, h2).code ==
        ecNotReady
      # A new key gives a new route.
      let est2 = establishOn(addr rb2, "k-stop-2", p.meterRoot, p.meterP)
      require est2.code == ecOk
      require materializeOn(
        addr rb2, est2.routes[0].route, p.meterRoot, p.meterSchema, h2
      ).code == ecOk
      h2.vtable.release(addr h2)

    test "[RUN-0045] killing target process fails binding TRANSPORT_ERROR with no replay, failed binding releases cleanly, and fresh connect spawns a new target":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()

      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      check rcCall(addr rb, "list_routes", @[0xA0'u8]).code == ecOk

      # Kill the target process
      p.srcSup.killTargetForTest(partyB.id)

      # Next call on the dead binding fails TRANSPORT_ERROR
      check waitUntil(
        proc(): bool =
          rcCall(addr rb, "list_routes", @[0xA0'u8]).code == ecTransport
      )
      # Failed binding still releases cleanly once
      rb.vtable.release(addr rb)

      # Fresh connect_remote spawns a new target process and works
      var rbNew: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rbNew).code == ecOk
      check rcCall(addr rbNew, "list_routes", @[0xA0'u8]).code == ecOk
      rbNew.vtable.release(addr rbNew)

    test "[RUN-0577] [RUN-0578] target denies meter while source allows -> refused with no route; target allow recorded":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(
        w, s, partyA, partyB, partyC, PairOpts(dstDenyMeter: true, dstAllowVault: true)
      )
      defer:
        p.finish()

      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      let denied = establishOn(addr rb, "k-deny", p.meterRoot, p.meterP)
      check denied.code == ecNotAuthorised
      check denied.routes.len == 0
      rb.vtable.release(addr rb)

      # Target allows meter -> succeeds and target CA records allow decision
      let (w2, s2) = nextCaseDir()
      let p2 = newRemotePair(
        w2,
        s2,
        partyA,
        partyB,
        partyC,
        PairOpts(dstDenyMeter: false, dstAllowVault: true),
      )
      defer:
        p2.finish()
      var rb2: LogosRuntimeControlBinding
      check connectRem(p2.c1Rc, partyB.id, p2.dstPort, p2.rcRoot, rb2).code == ecOk
      let allowed = establishOn(addr rb2, "k-allow", p2.meterRoot, p2.meterP)
      check allowed.code == ecOk
      check allowed.routes.len == 1
      check allowed.routes[0].decision_id.isSome
      rb2.vtable.release(addr rb2)

    test "[IMPL-DECISION G574] source CA denies provider-access locally while allowing remote runtime-control; target allows -> succeeds; narrowed remote runtime-control is refused":
      let (w, s) = nextCaseDir()
      let meterSet = acceptContractSet(mirror("IFC/3.9.1.module.cddl")).tryGet
      let meterRoot = meterSet.primary.root
      let srcPol = buildSourcePolicy(
        partyB.id, allowRemoteRc = true, denyProviderRoot = Opt.some(meterRoot)
      )
      let p = newRemotePair(
        w,
        s,
        partyA,
        partyB,
        partyC,
        PairOpts(srcCaPolicy: Opt.some(srcPol), dstAllowVault: true),
      )
      defer:
        p.finish()

      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      let est = establishOn(addr rb, "k-g574", p.meterRoot, p.meterP)
      check est.code == ecOk
      var h: LogosRouteHandle
      check materializeOn(addr rb, est.routes[0].route, p.meterRoot, p.meterSchema, h).code ==
        ecOk
      let readReq = encode(MeterReadRequest(channel: 3)).tryGet
      let res = callRoute(addr h, "read", readReq)
      check res.code == ecOk
      h.vtable.release(addr h)
      rb.vtable.release(addr rb)

      # Narrowed remote runtime-control allow is refused by source
      let (w2, s2) = nextCaseDir()
      let narrowPol =
        buildSourcePolicy(partyB.id, allowRemoteRc = true, narrowRemoteRc = true)
      let p2 = newRemotePair(
        w2,
        s2,
        partyA,
        partyB,
        partyC,
        PairOpts(srcCaPolicy: Opt.some(narrowPol), dstAllowVault: true),
      )
      defer:
        p2.finish()
      var rbNarrow: LogosRuntimeControlBinding
      check connectRem(p2.c1Rc, partyB.id, p2.dstPort, p2.rcRoot, rbNarrow).code ==
        ecNotAuthorised
      check rbNarrow.vtable == nil

    test "[RUN-0113] stopping consumer invalidates its remote bindings":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()
      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, p.dstPort, p.rcRoot, rb).code == ecOk
      doAssert p.src.stop("c1").tryGet.state == msUnloaded
      check rcCall(addr rb, "list_routes", @[0xA0'u8]).code == ecNotReady
      rb.vtable.release(addr rb)

  suite "run.remote_source: scripted TLS target (RUN-0508, RUN-0532, RUN-0535, RUN-0538, RUN-0587, TRN-0222, IFC-0497, IFC-0941, G575)":
    test "[RUN-0508] [IFC-0497] [IFC-0941] malformed Hello responses (wrong module, non-empty token, wrong root) fail connect_remote cleanly":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()
      for mode in [smBadHelloModule, smBadHelloToken, smBadHelloRoot]:
        checkpoint $mode
        let st =
          startScriptedTarget(ScriptConfig(server: partyB, client: partyA, mode: mode))
        defer:
          stopScriptedTarget(st)
        var rb: LogosRuntimeControlBinding
        let cr = connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb)
        check cr.code != ecOk
        check rb.vtable == nil
        check st.hellos.load >= 1

    test "[RUN-0508] [TRN-0222] [RUN-0044] [RUN-0587] wrong enrolled peer fails handshake with dial-side diagnostic; unenrolled Runtime and source-denied connect make 0 accepts":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(
        w,
        s,
        partyA,
        partyB,
        partyC,
        PairOpts(
          srcEnrolled: @[partyB, partyC],
          srcPolicy: denying(
            deny(
              action = Opt.some(aaRuntimeControl),
              operation = "connect_remote",
              target = partyC.id,
            )
          ),
        ),
      )
      defer:
        p.finish()

      # Scripted target presents partyC while endpoint names partyB -> TLS peer auth mismatch
      # [IFC-0941] Authentication failure keeps NOT_AUTHORISED (not collapsed to TRANSPORT_ERROR).
      let stWrong =
        startScriptedTarget(ScriptConfig(server: partyC, client: partyA, mode: smOkRc))
      defer:
        stopScriptedTarget(stWrong)
      var rb: LogosRuntimeControlBinding
      let cr = connectRem(p.c1Rc, partyB.id, stWrong.port, p.rcRoot, rb)
      check cr.code == ecNotAuthorised
      check rb.vtable == nil

      # [IFC-0941] Transport failure (unbound port) keeps TRANSPORT_ERROR.
      let closedPort = freePort()
      var rbClosed: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, closedPort, p.rcRoot, rbClosed).code ==
        ecTransport
      check rbClosed.vtable == nil

      # Source authority denies connect_remote to partyC -> NOT_AUTHORISED with 0 accepts!
      let stDenied =
        startScriptedTarget(ScriptConfig(server: partyC, client: partyA, mode: smOkRc))
      defer:
        stopScriptedTarget(stDenied)
      var rbD: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyC.id, stDenied.port, p.rcRoot, rbD).code ==
        ecNotAuthorised
      check stDenied.accepts.load == 0

      # Unenrolled Runtime id -> NOT_AUTHORISED with 0 accepts!
      const UnenrolledId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
      var rbU: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, UnenrolledId, stDenied.port, p.rcRoot, rbU).code ==
        ecNotAuthorised
      check stDenied.accepts.load == 0

    test "[RUN-0532] [RUN-0538] [RUN-0535] scripted bad descriptors (wrong runtime, unsupported quic profile), marked scope local refusal (0 offers), and single-use ticket offer counter":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(w, s, partyA, partyB, partyC)
      defer:
        p.finish()

      # 1. Wrong runtime in descriptor -> NOT_AUTHORISED (RUN-0532)
      block:
        let st = startScriptedTarget(
          ScriptConfig(
            server: partyB,
            client: partyA,
            mode: smBadDescWrongRuntime,
            wrongRuntimeId: partyC.id,
            providerName: MeterModule,
            providerRoot: p.meterRoot,
          )
        )
        defer:
          stopScriptedTarget(st)
        var rb: LogosRuntimeControlBinding
        check connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
        check establishOn(addr rb, "k-wr", p.meterRoot, "p-scripted").code ==
          ecNotAuthorised
        rb.vtable.release(addr rb)

      # 2. Unsupported quic profile in descriptor -> INVALID_PARAMS (RUN-0538)
      block:
        let st = startScriptedTarget(
          ScriptConfig(
            server: partyB,
            client: partyA,
            mode: smBadDescQuic,
            providerName: MeterModule,
            providerRoot: p.meterRoot,
          )
        )
        defer:
          stopScriptedTarget(st)
        var rb: LogosRuntimeControlBinding
        check connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
        check establishOn(addr rb, "k-q", p.meterRoot, "p-scripted").code ==
          ecInvalidParams
        rb.vtable.release(addr rb)

      # 3. Marked method in scope (vault_module) -> refused locally with 0 ticket offers!
      block:
        let st = startScriptedTarget(
          ScriptConfig(
            server: partyB,
            client: partyA,
            mode: smBadDescMarked,
            providerName: VaultModule,
            providerRoot: p.vaultRoot,
            routeId: "route-marked-1",
          )
        )
        defer:
          stopScriptedTarget(st)
        var rb: LogosRuntimeControlBinding
        check connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
        let est = establishOn(addr rb, "k-m", p.vaultRoot, "p-scripted")
        check est.code == ecOk
        var h: LogosRouteHandle
        check materializeOn(addr rb, "route-marked-1", p.vaultRoot, p.vaultSchema, h).code ==
          ecInvalidParams
        check st.ticketOffers.load == 0
        rb.vtable.release(addr rb)

      # 4. Valid descriptor rejected by target -> ticket offered ONCE, retry refused locally (RUN-0535)
      block:
        let st = startScriptedTarget(
          ScriptConfig(
            server: partyB,
            client: partyA,
            mode: smGoodDescRejectSession,
            providerName: MeterModule,
            providerRoot: p.meterRoot,
            routeId: "route-once-1",
          )
        )
        defer:
          stopScriptedTarget(st)
        var rb: LogosRuntimeControlBinding
        check connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
        let est = establishOn(addr rb, "k-o", p.meterRoot, "p-scripted")
        check est.code == ecOk
        var h1, h2: LogosRouteHandle
        check materializeOn(addr rb, "route-once-1", p.meterRoot, p.meterSchema, h1).code ==
          ecNotAuthorised
        check st.ticketOffers.load == 1
        check materializeOn(addr rb, "route-once-1", p.meterRoot, p.meterSchema, h2).code ==
          ecNotAuthorised
        check st.ticketOffers.load == 1
        rb.vtable.release(addr rb)

    test "[IMPL-DECISION G575] unresponsive target synchronous RC call is bounded by consumer stop deadline":
      let (w, s) = nextCaseDir()
      let p = newRemotePair(
        w, s, partyA, partyB, partyC, PairOpts(srcStopDeadlineMs: 500 * Slow)
      )
      defer:
        p.finish()
      let st = startScriptedTarget(
        ScriptConfig(server: partyB, client: partyA, mode: smUnresponsiveRc)
      )
      defer:
        stopScriptedTarget(st)
      var rb: LogosRuntimeControlBinding
      check connectRem(p.c1Rc, partyB.id, st.port, p.rcRoot, rb).code == ecOk
      var done: Atomic[bool]
      var code: Atomic[int]
      done.store(false)
      code.store(-1)
      var thr: Thread[HangArgs]
      clientDestroyWait = addr done
      defer:
        clientDestroyWait = nil
      createThread(
        thr, hangThread, HangArgs(rb: addr rb, done: addr done, code: addr code)
      )
      check waitUntil(
        proc(): bool =
          st.rcRequests.load >= 1
      )
      # Stop c1 -> c1's destroy waits for hangThread; G575 enforces stop deadline
      # and unblocks the synchronous call with TRANSPORT_ERROR before teardown hangs.
      doAssert p.src.stop("c1").tryGet.state == msUnloaded
      check waitUntil(
        proc(): bool =
          done.load,
        ms = 5_000 * Slow,
      )
      joinThread(thr)
      check ErrorCode(code.load) == ecTransport
      rb.vtable.release(addr rb)

  for p in [partyA, partyB, partyC]:
    p.free()
