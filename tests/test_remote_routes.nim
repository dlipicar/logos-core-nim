## Remote routes on the target side (Tier 5 step 5-7a-3; DECISIONS G414, G415,
## G417; 5-7a plan §3.10-§3.12; LDR §5.4). In process: the test is the
## embedding host of a Runtime whose remote supervision runs `logos_remote`
## for one tls-tcp listener record, Runtime Control enabled on it, with the
## test's certificate and signer, and exports of the meter and vault providers
## through it. The fake Capability Authority is bound: only one decides a
## consumer of another Runtime (G415). An enrolled source Runtime, played by a
## carrier client (`logos_core/testing/tls_fixtures`), opens Runtime Control as its
## consumer `m1`, establishes a remote-transport route, and opens the provider
## session with the route's ticket on a connection of its own. The listener
## process relays that session to the provider's served endpoint (the local
## leg), where the Runtime judges it, and every call on it, as it judges a
## local session.
##
## - the route and its descriptor (RUNTIME l.2755-2766, l.2879-2904);
## - the provider session (TRANSPORT §8.1.1, §8.4.1): answered through the
##   leg, the forwarded consumer as the provider's caller, the ticket redeemed
##   once, by the route consumer's Runtime only, within its window, and the
##   session bound to the connection's tls-exporter value;
## - marked methods (l.1808, l.2939): INVALID_PARAMS before any ticket;
## - the ends (l.2966, l.3313-3315, l.3337-3340): an export or a listener
##   disable revokes the route and ends its session, expiry ends both, a
##   renewal gives a fresh ticket while the open session keeps its own;
## - the retained observation (l.3140-3156; G570): the Runtime's diagnostics
##   tell each refusal and each end apart, the decision records a deny from an
##   evaluation failure, and every refused ticket gets the one answer;
## - failed handshakes at the listener (l.3144; G571): each recorded by its
##   cause and the TLS verifier's step, folded per key, flushed at a stop, and
##   naming no peer; the fold and the `handshake_failed` report on their own.
##
## Waits that only bound a test scale with `Slow`.

when defined(posix):
  import std/[os, posix, sequtils, strutils]
  from std/times import initDuration
  import unittest2
  import logos_sdk/cbor
  import logos_sdk/crypto/blake3
  import logos_sdk/base/hex
  import logos_sdk/iface/[accept, outcome]
  import logos_sdk/kit/rc_types
  import logos_sdk/pins
  import logos_sdk/testing/[kitbuild, specdata]
  import logos_sdk/testing/fixtures/meter_impl
  import logos_sdk/testing/generated/[meter_module_calls, meter_module_types]
  import ../src/logos_core/runtime/[engine, plumbing, remoterc, remotesup]
  from ../src/logos_core/runtime/authz import
    PolicyChangedName, AuthzAction, AuthzAnswer, AuthzOutcome
  from ../src/logos_core/runtime/forwarded import isForwarded, forwardedParts
  from ../src/logos_core/runtime/remoterecords import addressKey
  from ../src/logos_core/runtime/routes import selectContract, methodRoot
  from ../src/logos_core/runtime/hostsup import nil # compiles hostspawn.c
  import ../src/logos_core/remote/[carrier, failfold]
  import ../src/logos_core/transport/[boundary, envelope, hello]
  import ../src/logos_core/transport/session as tsession
  import
    ../src/logos_core/testing/kit/vault_impl,
    ../src/logos_core/testing/generated/vault_module_calls
  import ./support/fakeca
  import
    ../src/logos_core/testing/[
      kittree, modulehostbuild, remotebuild, sanitizerenv, shortdir, slowdown,
      tls_fixtures,
    ]

  type RcOutcome = outcome.Outcome ## (not `choice.Outcome`)

  const
    AnswerMs = 20_000 * Slow ## a Hello's or a call's answer
    EndMs = 5_000 * Slow ## a session's end reaches its connection
    RcModule = "logos_runtime_control"
    MeterModule = "meter_module"
    VaultModule = "vault_module"
    Consumer = "m1" ## the forwarded consumer's instance on the source Runtime
    MeterId = "meter-1"
    VaultId = "vault-1"
    Ca = "ca"

  let
    repo = currentSourcePath().parentDir.parentDir
    work = repo / "build" / "remote-routes" / kitVariant
  removeDir(work)
  createDir(work)

  let
    srv = newParty(IdB) # this Runtime
    a = newParty(IdA) # the source Runtime
    c = newParty(IdC) # another enrolled Runtime
    snapshot = snapshotMessage(enrolled([a, c])).encode.get
    shortBase = makeShortBase("lcnrr", "/c999/12345678/logos_meter_module.sock")
    rExe = remoteProgram()
    hostProgram = moduleHostProgram()
    meterLib = buildKitLibrary("meter_impl.nim", "rrmeter")
    meterSet = acceptContractSet(mirror("IFC/3.9.1.module.cddl")).tryGet
    meterRoot = meterSet.primary.root
    meterB = boundary(meterSet, meterRoot).tryGet
    vaultSet = acceptContractSet(readFile(coreKitDir / "vault_module.cddl")).tryGet
    vaultRoot = vaultSet.primary.root
    meterStatic = checkStaticRegistration("meter", meterModuleStaticSymbols()).tryGet
    vaultStatic = checkStaticRegistration("vault", vaultModuleStaticSymbols()).tryGet

  proc rcBoundaryOf(): Boundary =
    let docs = rcDocuments()
    let set = acceptContractSet(docs[0], docs[1], docs[2], AcceptOptions(system: true))
      .expect("the Runtime Control contract")
    boundary(set, set.primary.root).expect("a Runtime Control boundary")

  let
    rcB = rcBoundaryOf()
    rcRoot = rcB.selected

  # The host's hooks ----------------------------------------------------------------------

  proc signHook(
      data: pointer, process: uint64, role: TlsRole, alg: uint16, input: seq[byte]
  ): SignResult {.nimcall, gcsafe, raises: [].} =
    ## As a key holder: the server role's CertificateVerify inputs only.
    if role != tlsServer or checkSignInput(role, alg, input).isErr:
      return refused()
    let key {.cursor.} = cast[P256Key](data)
    let sig = signP256(key, input)
    if sig.isErr:
      unavailable()
    else:
      signed(sig.get)

  proc noteHook(data: pointer, text: string) {.nimcall, gcsafe, raises: [].} =
    discard

  let hooks = RemoteHooks(
    certificate: srv.cert,
    sign: signHook,
    signData: cast[pointer](srv.key),
    note: noteHook,
  )

  # The Runtime ---------------------------------------------------------------------------

  proc freePort(): uint16 =
    ## A loopback port nothing listens on now.
    let fd = socket(posix.AF_INET, posix.SOCK_STREAM, 0)
    doAssert fd.cint >= 0
    var sa: Sockaddr_in
    sa.sin_family = TSa_Family(posix.AF_INET)
    sa.sin_addr.s_addr = htonl(0x7f000001'u32)
    doAssert bindSocket(fd, cast[ptr SockAddr](addr sa), SockLen(sizeof(sa))) == 0
    var len = SockLen(sizeof(sa))
    doAssert getsockname(fd, cast[ptr SockAddr](addr sa), addr len) == 0
    result = ntohs(sa.sin_port)
    discard close(fd)

  func tlsAt(port: uint16): LogosNSRuntimeControlRemoteListenerAddress =
    LogosNSRuntimeControlRemoteListenerAddress(
      kind:
        LogosNSRuntimeControlRemoteListenerAddressKind.logos_NS_runtime_control_Tls_tcp_runtime_address,
      arm_logos_NS_runtime_control_Tls_tcp_runtime_address:
        LogosNSRuntimeControlTlsTcpRuntimeAddress(host: "127.0.0.1", port: port),
    )

  func exportOf(
      port: uint16, provider: string, enabled = true
  ): LogosNSRuntimeControlProviderExportRecord =
    LogosNSRuntimeControlProviderExportRecord(
      listener: tlsAt(port),
      provider: LogosNSRuntimeModuleProviderAddress(provider: provider),
      enabled: enabled,
    )

  type Fx = ref object
    e: plumbing.Engine
    sup: RemoteSupervisor
    rrc: RemoteRc
    port: uint16
    other: uint16 ## a second listener exporting nothing; 0: none
    meterP, vaultP: string ## the provider ids `create` gave the meter and the vault

  func providerOf(f: Fx, instance: string): string =
    ## [SPEC RUNTIME l.2862-2871] The provider id of the meter's or the vault's
    ## instance; any other name as it is.
    if instance == MeterId:
      f.meterP
    elif instance == VaultId:
      f.vaultP
    else:
      instance

  var
    cases = 0
    live: Fx ## until `finish`

  proc meterRecord(hosted: bool): ModuleRecord =
    if hosted:
      var h: Blake3Hasher
      h.init()
      let bytes = readFile(meterLib)
      h.update(bytes.toOpenArrayByte(0, bytes.high))
      ModuleRecord(
        module: MeterModule,
        strategy: stHostedDynamic,
        placement: "process",
        artifact: ArtifactRecord(
          id: "meter", localPath: meterLib, hash: h.finish(), hashSuite: HashSuiteId
        ),
        primaryContract: Opt.some(meterRoot),
        stateAssignment: Opt.some("m"),
      )
    else:
      ModuleRecord(
        module: MeterModule,
        strategy: stDirectStatic,
        binding: "meter",
        primaryContract: Opt.some(meterRoot),
      )

  proc startFx(hosted, other: bool, snap = snapshot): Fx =
    ## A started Runtime: the listener serving, the authority, the meter
    ## (`hosted`: in a Module Host) and the vault ready, nothing exported yet
    ## (`newFx` exports); with `other`, a second listener, through which
    ## nothing is exported. `snap`: the trust snapshot of its start.
    inc cases
    resetFake()
    let port = freePort()
    let port2 = (if other: freePort() else: 0'u16)
    doAssert port2 != port
    var cfg = defaultConfig(work / ("c" & $cases))
    cfg.runtimeInstanceId = srv.id
    cfg.stopDeadline = initDuration(seconds = 10 * Slow)
    cfg.statics = @[meterStatic, vaultStatic, fakeCaRegistration()]
    cfg.authority = Opt.some(
      AuthorityPolicy(instance: Ca, evaluationDeadline: initDuration(seconds = 60))
    )
    cfg.endpointDir = shortBase / ("c" & $cases)
    if hosted:
      cfg.stateRoot = Opt.some(cfg.workDir / "state")
      createDir(cfg.stateRoot.get / "m")
      cfg.moduleHost = Opt.some(hostProgram)
      cfg.moduleHostEnv = @SanitizerEnv
      cfg.shutdownGrace = initDuration(seconds = 10 * Slow)
    let sup = newRemoteSupervisor(rExe, cfg.workDir, snap, hooks)
    doAssert sup != nil
    var ls = @[
      LogosNSRuntimeControlRemoteListenerRecord(
        address: tlsAt(port), enabled: true, runtime_control_enabled: true
      )
    ]
    if other:
      ls.add(
        LogosNSRuntimeControlRemoteListenerRecord(
          address: tlsAt(port2), enabled: true, runtime_control_enabled: false
        )
      )
    cfg.remote = Opt.some(RemoteSetup(listeners: ls, driver: sup.driver))
    let e = newEngine(cfg)
    let rrc = newRemoteRc(e, sup, snap)
    doAssert rrc != nil
    result = Fx(e: e, sup: sup, rrc: rrc, port: port, other: port2)
    live = result
    sup.startListener(addressKey(tlsAt(port)), "127.0.0.1", port).tryGet
    if other:
      sup.startListener(addressKey(tlsAt(port2)), "127.0.0.1", port2).tryGet
    discard e.create(fakeCaRecord(), Ca).tryGet
    doAssert e.start(Ca).tryGet.state == msReady
    result.meterP = e.create(meterRecord(hosted), MeterId).tryGet.providerId
    doAssert e.start(MeterId).tryGet.state == msReady
    result.vaultP = e.create(
      ModuleRecord(
        module: VaultModule,
        strategy: stDirectStatic,
        binding: "vault",
        primaryContract: Opt.some(vaultRoot),
      ),
      VaultId,
    ).tryGet.providerId
    doAssert e.start(VaultId).tryGet.state == msReady
    doAssert result.meterP.len > 0 and result.vaultP.len > 0

  proc finish(f: Fx) =
    ## As the embedding host ends: the engine's shutdown, the remote
    ## processes ended and reaped, the inbound side joined, the engine closed.
    f.e.shutdown()
    closeRemoteSupervisor(f.sup)
    closeRemoteRc(f.rrc)
    check f.e.close(initDuration(seconds = 10 * Slow))
    if live == f:
      live = nil

  proc leftover() =
    if live != nil:
      live.finish()

  # The source Runtime --------------------------------------------------------------------

  proc readWithin(s: TlsStream, ms: int): Result[Opt[seq[byte]], string] =
    ## The next frame; none once the connection ended; an error when nothing
    ## came within `ms`.
    let f = s.readFrame()
    if not waitFor f.withTimeout(milliseconds(ms)):
      f.cancelSoon()
      return err("no frame within " & $ms & " ms")
    let r = f.read()
    if r.isErr or r.get.isNone:
      return ok(Opt.none(seq[byte]))
    ok(Opt.some(r.get.get.body))

  type Ending = object
    ended: bool ## the connection ended within the wait
    code: Opt[ErrorCode] ## the ProtocolError's, when one came first

  proc endOf(s: TlsStream, ms = EndMs): Ending =
    ## Reads until the connection ends: a ProtocolError on the way is kept.
    while true:
      let f = s.readWithin(ms)
      if f.isErr:
        return
      if f.get.isNone:
        result.ended = true
        return
      let m = envelope.decodeMessage(f.get.get)
      if m.isOk and m.get.kind == mkProtocolError:
        result.code = Opt.some(m.get.protocolError.code)

  proc dial(f: Fx, p = a, port = 0'u16): TlsStream =
    ## A connection from party `p` to the listener at `port` (0: the first).
    waitFor(
      connect(
        TlsTcpAddress(host: "127.0.0.1", port: (if port == 0: f.port else: port)),
        clientContext(p),
        pinnedCheck([srv]),
        keySigner(p.key, tlsClient),
        tls_fixtures.fastConfig(),
      )
    ).tryGet

  proc opened(s: TlsStream, hello: seq[byte], module: string, root: Digest): ErrorCode =
    ## Sends `hello` and reads the answer: ecOk for a Hello echoing `module`
    ## and `root` with an empty token, else the ProtocolError's code.
    if (waitFor s.writeFrame(hello)).isErr:
      return ecTransport
    let f = s.readWithin(AnswerMs)
    if f.isErr or f.get.isNone:
      return ecTransport
    let r = acceptHelloResponse(Hello(module: module, schema: root), f.get.get)
    if r.isOk: ecOk else: r.error.code

  proc refusal(s: TlsStream, hello: seq[byte]): (ErrorCode, string) =
    ## Sends `hello` and reads the answer: a ProtocolError's code and text,
    ## else (ecOk, "").
    if (waitFor s.writeFrame(hello)).isErr:
      return (ecTransport, "")
    let f = s.readWithin(AnswerMs)
    if f.isErr or f.get.isNone:
      return (ecTransport, "")
    let m = envelope.decodeMessage(f.get.get)
    if m.isOk and m.get.kind == mkProtocolError:
      return (m.get.protocolError.code, m.get.protocolError.message.get(""))
    (ecOk, "")

  type Conn = object
    s: TlsStream
    c: CallerConn

  proc call(k: var Conn, methodName: string, params: CborValue): RcOutcome =
    let q = k.c.request(methodName, params)
    doAssert q.isOk, "local: " & q.error.msg
    let (id, bytes) = q.get
    if (waitFor k.s.writeFrame(bytes)).isErr:
      return RcOutcome(ok: false, failure: InvocationFailure(code: ecTransport))
    while true:
      let f = k.s.readWithin(AnswerMs)
      if f.isErr:
        return RcOutcome(ok: false, failure: InvocationFailure(code: ecTimeout))
      if f.get.isNone:
        return RcOutcome(ok: false, failure: InvocationFailure(code: ecTransport))
      for ev in k.c.receive(f.get.get):
        if ev.kind == ceResponse and ev.id == id:
          return ev.outcome

  func code(o: RcOutcome): ErrorCode =
    if o.ok: ecOk else: o.failure.code

  proc rcOpen(f: Fx, instance = Consumer): Conn =
    ## Runtime Control as the forwarded consumer `instance` of `a`.
    let s = f.dial()
    let token =
      LogosNSRuntimeModuleInstanceAddress(
        runtime_instance_id: a.id, module_instance_id: instance
      ).encode.get
    doAssert opened(s, helloRequest(RcModule, token, rcRoot).tryGet, RcModule, rcRoot) ==
      ecOk
    Conn(s: s, c: callerConn(rcB))

  proc close(k: var Conn) =
    if k.s != nil:
      waitFor k.s.close()
      k.s = nil

  func everything(): LogosNSRuntimeControlRouteAccess =
    LogosNSRuntimeControlRouteAccess()

  proc establish(
      rc: var Conn,
      key: string,
      root = meterRoot,
      provider = MeterId,
      scope = everything(),
  ): (ErrorCode, seq[LogosNSRuntimeControlRouteRecord]) =
    ## A route to `provider`, named by its instance (`providerOf`).
    let o = rc.call(
      "establish_route",
      toCbor(
        LogosNSRuntimeControlEstablishRouteRequest(
          request_key: key,
          contract: SchemaCommitment(schema_root: @root),
          cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
            kind: LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
          ),
          provider: Opt.some(
            LogosNSRuntimeModuleProviderAddress(provider: live.providerOf(provider))
          ),
          access: scope,
        )
      ),
    )
    if not o.ok:
      return (o.code, @[])
    let r =
      LogosNSRuntimeControlEstablishRouteResponse.decode(encodeCbor(o.response)).tryGet
    (ecOk, r.routes)

  proc renew(
      rc: var Conn, key, route: string
  ): (ErrorCode, LogosNSRuntimeControlRouteRecord) =
    let o = rc.call(
      "renew_route",
      toCbor(LogosNSRuntimeControlRenewRouteRequest(request_key: key, route: route)),
    )
    if not o.ok:
      return (o.code, LogosNSRuntimeControlRouteRecord())
    (
      ecOk,
      LogosNSRuntimeControlRenewRouteResponse.decode(encodeCbor(o.response)).tryGet.route,
    )

  proc setExport(
      rc: var Conn, port: uint16, provider: string, enabled: bool
  ): ErrorCode =
    ## The export of `provider`, named by its instance (`providerOf`).
    rc.call(
      "set_provider_export",
      toCbor(
        LogosNSRuntimeControlSetProviderExportRequest(
          `export`: exportOf(port, live.providerOf(provider), enabled)
        )
      ),
    ).code

  proc newFx(
      hosted = false, exports = @[MeterId, VaultId], other = false, snap = snapshot
  ): Fx =
    ## `startFx`, with the instances `exports` exported through the first
    ## listener. A provider id is made at `create`, from a prefix random per
    ## engine start, so no export of it can be in the configuration the
    ## engine starts with: they are set through Runtime Control as the
    ## forwarded consumer, which the fake authority allows.
    result = startFx(hosted, other, snap)
    if exports.len > 0:
      var rc = result.rcOpen()
      for p in exports:
        doAssert rc.setExport(result.port, p, true) == ecOk
      rc.close()

  proc setListener(rc: var Conn, port: uint16, enabled: bool): ErrorCode =
    rc.call(
      "set_remote_listener",
      toCbor(
        LogosNSRuntimeControlSetRemoteListenerRequest(
          listener: LogosNSRuntimeControlRemoteListenerRecord(
            address: tlsAt(port), enabled: enabled, runtime_control_enabled: true
          )
        )
      ),
    ).code

  func ticketOf(rec: LogosNSRuntimeControlRouteRecord): seq[byte] =
    rec.invocation.get.arm_1.ticket

  proc session(
      f: Fx,
      ticket: seq[byte],
      p = a,
      module = MeterModule,
      root = meterRoot,
      port = 0'u16,
  ): (ErrorCode, Conn) =
    ## A provider session opened with `ticket` from party `p`, at the
    ## listener at `port` (0: the first).
    let s = f.dial(p, port)
    let code = opened(s, helloRequest(module, ticket, root).tryGet, module, root)
    (code, Conn(s: s, c: callerConn(meterB)))

  proc read(k: var Conn, channel: uint64): RcOutcome =
    k.call("read", cborMap((cbor("channel"), cbor(channel))))

  proc reading(o: RcOutcome): MeterReadResponse =
    MeterReadResponse.decode(encodeCbor(o.response)).tryGet

  proc listRoutes(rc: var Conn): (ErrorCode, seq[LogosNSRuntimeControlRouteRecord]) =
    let o = rc.call("list_routes", toCbor(LogosNSRuntimeControlListRoutesRequest()))
    if not o.ok:
      return (o.code, @[])
    (
      ecOk,
      LogosNSRuntimeControlListRoutesResponse.decode(encodeCbor(o.response)).tryGet.routes,
    )

  proc narrowing(what: string, alternatives: varargs[RcNarrow]): Rule =
    Rule(what: what, verdict: vAllow, validMs: Everything, narrowControl: @alternatives)

  proc changePolicy(revision: uint64) =
    ## A new script takes effect: the cached decisions go.
    check publish(PolicyChangedName, policyChanged(revision - 1, revision))

  func only(s: varargs[string]): Opt[seq[string]] =
    Opt.some(@s)

  proc routeOf(
      e: plumbing.Engine, route: string
  ): Opt[LogosNSRuntimeControlRouteRecord] =
    for rec in e.routes():
      if rec.route == route:
        return Opt.some(rec)
    Opt.none(LogosNSRuntimeControlRouteRecord)

  proc waitUntil(cond: proc(): bool {.closure.}, ms = EndMs): bool =
    var waited = 0
    while waited < ms:
      if cond():
        return true
      sleep(20)
      waited += 20
    cond()

  proc failureOf(e: plumbing.Engine, route: string): string =
    let r = e.routeOf(route)
    if r.isSome and r.get.failure.isSome: r.get.failure.get.code else: ""

  proc seen(f: Fx, text: string): bool =
    ## [G570] A line of the Runtime's diagnostics holds `text`.
    f.e.diagnostics().anyIt(text in it)

  proc logged(f: Fx, text: string): bool =
    ## `seen`, waiting for an end the Runtime records after the peer saw it.
    waitUntil(
      proc(): bool =
        f.seen(text)
    )

  # Cases ---------------------------------------------------------------------------------

  suite "run.remote-routes: establishment and the descriptor (RUNTIME l.2755-2766, l.2879-2904)":
    teardown:
      leftover()

    test "[RUN-0533] [RUN-0534] [RUN-0537] [RUN-0545] [RUN-1161] [TRN-0397] [DECISIONS G414] a forwarded consumer's route is remote-transport: the descriptor names this Runtime, the provider and the listener with its profile, with a 32-byte ticket, and the route has expires_at":
      let f = newFx()
      var rc = f.rcOpen()
      let (code, routes) = rc.establish("k1")
      check code == ecOk
      check routes.len == 1
      let rec = routes[0]
      check rec.consumer.runtime_instance_id == a.id
      check rec.consumer.module_instance_id == Consumer
      check rec.target_provider.provider == f.meterP
      check rec.expires_at.isSome
      check rec.invocation.isSome
      let inv = rec.invocation.get
      check inv.kind == LogosNSRuntimeControlInvocationDescriptorKind.Case1
      let d = inv.arm_1
      check d.kind == "remote-transport"
      check d.runtime == srv.id
      check d.provider == f.meterP
      check d.ticket.len == 32
      let ep = d.endpoint.arm_logos_NS_runtime_control_Tls_tcp_runtime_address
      check ep.port == f.port
      check ep.profile == Opt.some("logos.remote.tls-tcp")
      # [RUN-0545] The engine's records, as list_routes, carry no ticket.
      let listed = f.e.routeOf(rec.route)
      check listed.isSome and listed.get.invocation.isNone
      check listed.get.expires_at == rec.expires_at
      rc.close()
      f.finish()

    test "[RUN-0514] [RUN-0588] [DECISIONS G414] [DECISIONS G570] a provider with no enabled export is no candidate for a forwarded consumer, which the Runtime's record says":
      let f = newFx(exports = @[VaultId])
      var rc = f.rcOpen()
      let (code, routes) = rc.establish("k1")
      check code in {ecNotReady, ecNotAuthorised}
      check routes.len == 0
      check f.e.routes().len == 0
      check f.seen(
        "no remote route for " & Consumer & " of Runtime " & a.id &
          ": 1 provider(s) of the contract have no enabled export"
      )
      rc.close()
      f.finish()

    test "[RUN-0515] [DECISIONS G415] an enabled export authorizes no consumer: the authority's denial is NOT_AUTHORISED and makes no route":
      let f = newFx()
      setScript(rule(vDeny, "establish-route"))
      var rc = f.rcOpen()
      let (code, routes) = rc.establish("k1")
      check code == ecNotAuthorised
      check routes.len == 0
      check f.e.routes().len == 0
      rc.close()
      f.finish()

    test "[RUN-1163] [TRN-0398] a route whose scope permits a marked method is INVALID_PARAMS before any ticket; one narrowed to unmarked methods is made":
      let f = newFx()
      var rc = f.rcOpen()
      let (code, routes) = rc.establish("k1", vaultRoot, VaultId)
      check code == ecInvalidParams
      check routes.len == 0
      check f.e.routes().len == 0
      # `peek`'s method root, from the contract the engine selects for it.
      let vault = selectContract(
        ModuleBinding(module: VaultModule, primary: Opt.some(vaultSet.primary)),
        vaultRoot,
        vaultSet.context,
      ).get
      let peek = @(vault.methodRoot("peek").get)
      let (code2, routes2) = rc.establish(
        "k2",
        vaultRoot,
        VaultId,
        LogosNSRuntimeControlRouteAccess(methods: Opt.some(@[peek])),
      )
      check code2 == ecOk
      check routes2.len == 1
      rc.close()
      f.finish()

  suite "run.remote-routes: observation (CA l.303-306; RUNTIME l.2914-2919) [IMPL-DECISION G226]":
    teardown:
      leftover()

    test "[TXT-0362] [TXT-0363] [TXT-0365] [RUN-0545] [DECISIONS G417] a forwarded consumer's list_routes matches its remote route on the route's own facts, never on its consumer, and returns it whole, without its descriptor":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      proc listed(rc: var Conn): seq[string] =
        let (code, rs) = rc.listRoutes()
        check code == ecOk
        for r in rs:
          result.add(r.route)

      setScript(narrowing("rc:list_routes", RcNarrow(providers: only(f.meterP))))
      let (code, rs) = rc.listRoutes()
      check code == ecOk
      check rs.len == 1
      if rs.len == 1:
        check rs[0].route == route
        check rs[0].consumer.runtime_instance_id == a.id
        check rs[0].consumer.module_instance_id == Consumer
        check rs[0].target_provider.provider == f.meterP
        check rs[0].expires_at.isSome
        check rs[0].invocation.isNone
      setScript(narrowing("rc:list_routes", RcNarrow(instances: only(MeterId))))
      changePolicy(1)
      check rc.listed() == @[route]
      setScript(narrowing("rc:list_routes", RcNarrow(modules: only(MeterModule))))
      changePolicy(2)
      check rc.listed() == @[route]
      # The consumer is not a fact of the route record.
      setScript(narrowing("rc:list_routes", RcNarrow(instances: only(Consumer))))
      changePolicy(3)
      check rc.listed().len == 0
      rc.close()
      f.finish()

  suite "run.remote-routes: the provider session (TRANSPORT §8.1.1, §8.4.1; LDR §5.4)":
    teardown:
      leftover()

    for hosted in [false, true]:
      let where = if hosted: "a hosted provider" else: "a direct provider"
      test "[RUN-0511] [RUN-0519] [RUN-0520] [RUN-0521] [RUN-0522] [RUN-0525] [TRN-0207] [TRN-0208] [TRN-0213] [LDR-0055] [LDR-0056] [DECISIONS G414] " &
        where &
        " answers the session's Hello through the local leg and sees the forwarded consumer, of its own Runtime, as its caller":
        let f = newFx(hosted = hosted)
        var rc = f.rcOpen()
        let (code, routes) = rc.establish("k1")
        check code == ecOk
        let (opened, s) = f.session(routes[0].ticketOf)
        check opened == ecOk
        var k = s
        let r = k.read(18)
        check r.ok
        if r.ok:
          let who = r.reading
          check who.label == Consumer
          check who.reading.label == Opt.some(a.id)
        let plain = k.read(5)
        check plain.ok and plain.reading.reading.value == 50
        k.close()
        rc.close()
        f.finish()

    test "[RUN-0512] [RUN-0552] [TRN-0174] [TRN-0176] [TRN-0177] [TRN-0210] [TRN-0212] [TRN-0214] the ticket is redeemed once, by the route consumer's Runtime with the route's contract; a token that is no live ticket is refused":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let t = routes[0].ticketOf
      # A token that is no live ticket: refused before any dispatch.
      var junk = newSeq[byte](32)
      junk[0] = 1
      let (byJunk, sj) = f.session(junk)
      check byJunk == ecNotAuthorised
      var kj = sj
      check kj.s.endOf().ended
      # Another enrolled Runtime presenting it, or its consumer with another
      # contract: refused, and it stays live.
      let (byC, sc) = f.session(t, c)
      check byC == ecNotAuthorised
      var kc = sc
      check kc.s.endOf().ended
      let (wrong, sw) = f.session(t, root = vaultRoot)
      check wrong != ecOk
      var kw = sw
      check kw.s.endOf().ended
      let (first, s1) = f.session(t)
      check first == ecOk
      let (again, s2) = f.session(t)
      check again == ecNotAuthorised
      var k2 = s2
      check k2.s.endOf().ended
      var k1 = s1
      check k1.read(3).ok
      k1.close()
      rc.close()
      f.finish()

    test "[TRN-0211] [TRN-0213] [RUN-0539] a ticket presented at another listener of this Runtime is refused, and stays live for its own":
      let f = newFx(other = true)
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let t = routes[0].ticketOf
      let ep = routes[0].invocation.get.arm_1.endpoint
      check ep.arm_logos_NS_runtime_control_Tls_tcp_runtime_address.port == f.port
      let (there, s) = f.session(t, port = f.other)
      check there == ecNotAuthorised
      var k = s
      check k.s.endOf().ended
      let (here, s2) = f.session(t)
      check here == ecOk
      var k2 = s2
      check k2.read(4).ok
      k2.close()
      rc.close()
      f.finish()

    test "[TRN-0172] [RUN-0625] a ticket past its window is refused; a renewal's fresh ticket opens the session":
      let f = newFx()
      var rc = f.rcOpen()
      check f.e.setRemoteTicketLifeForTests(200).isOk
      let (_, routes) = rc.establish("k1")
      sleep(400 * Slow)
      let (late, s) = f.session(routes[0].ticketOf)
      check late == ecNotAuthorised
      var k = s
      check k.s.endOf().ended
      check f.e.setRemoteTicketLifeForTests(0).isOk
      # A renewal's fresh ticket opens the session.
      let (rcode, renewed) = rc.renew("k2", routes[0].route)
      check rcode == ecOk
      let (ok2, s2) = f.session(renewed.ticketOf)
      check ok2 == ecOk
      var k2 = s2
      k2.close()
      rc.close()
      f.finish()

    test "[RUN-0539] [RUN-0591] [TRN-0207] [TRN-0230] [DECISIONS G570] the session is bound to its connection's tls-exporter value, one session per connection, and its loss is recorded as such":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      let (code, s) = f.session(routes[0].ticketOf)
      check code == ecOk
      var k = s
      let mine = k.s.takeChannelBinding()
      check mine.isOk
      let held = f.e.remoteSessionsForTests(route)
      check held.len == 1
      if held.len == 1 and mine.isOk:
        check held[0] == mine.get
      k.close()
      check waitUntil(
        proc(): bool =
          f.e.remoteSessionsForTests(route).len == 0
      )
      # [G570] A connection's loss: the listener's report or the leg's close,
      # whichever reaches the Runtime first; never a route's end.
      let ended = " of route " & route & " ended: its "
      check f.seen(ended & "connection closed") or f.seen(ended & "local leg closed")
      check not f.seen(ended & "route ended")
      rc.close()
      f.finish()

  suite "run.remote-routes: the route's end (RUNTIME l.2966, l.3313-3315, l.3337-3340)":
    teardown:
      leftover()

    test "[RUN-0525] [RUN-0591] [RUN-0619] [RUN-0620] [TRN-0232] [DECISIONS G414] [DECISIONS G570] disabling the export revokes the route with export-disabled and ends its session NOT_AUTHORISED, for that end":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      let (code, s) = f.session(routes[0].ticketOf)
      check code == ecOk
      var k = s
      check k.read(1).ok
      check rc.setExport(f.port, MeterId, false) == ecOk
      let ending = k.s.endOf()
      check ending.ended
      check ending.code == Opt.some(ecNotAuthorised)
      check f.e.failureOf(route) == "export-disabled"
      check f.e.remoteSessionsForTests(route).len == 0
      check f.logged(
        " of route " & route & " ended: its route ended (revoked, export-disabled)"
      )
      rc.close()
      f.finish()

    test "[RUN-0619] [RUN-0620] [DECISIONS G414] disabling the listener revokes its routes with listener-disabled":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      discard rc.setListener(f.port, false) # its own connection ends with it
      check waitUntil(
        proc(): bool =
          f.e.failureOf(route) == "listener-disabled"
      )
      rc.close()
      f.finish()

    test "[RUN-0525] [RUN-0550] [RUN-0591] [RUN-1164] [TRN-0232] [DECISIONS G570] at expires_at the route is revoked with authority-expired and its session ends, for that end":
      let f = newFx()
      setScript(allow("establish-route", validMs = 1500 * Slow))
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      let (code, s) = f.session(routes[0].ticketOf)
      check code == ecOk
      var k = s
      check k.read(1).ok
      let ending = k.s.endOf(1500 * Slow + EndMs)
      check ending.ended
      check ending.code == Opt.some(ecNotAuthorised)
      check f.e.failureOf(route) == "authority-expired"
      check f.logged(" of route " & route & " ended: its route ended (")
      check f.seen("authority-expired)")
      rc.close()
      f.finish()

    test "[RUN-0625] a renewal gives a fresh ticket and expires_at; the open session keeps its own expiry":
      let f = newFx()
      setScript(allow("establish-route", validMs = 2000 * Slow))
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let route = routes[0].route
      let (code, s) = f.session(routes[0].ticketOf)
      check code == ecOk
      var k = s
      setScript(allow("renew-route", validMs = 600_000))
      let (rcode, renewed) = rc.renew("k2", route)
      check rcode == ecOk
      check renewed.ticketOf != routes[0].ticketOf
      check renewed.expires_at.get > routes[0].expires_at.get
      # The first session ends at its own redemption's expiry...
      let ending = k.s.endOf(2000 * Slow + EndMs)
      check ending.ended
      # ...while the route stays ready and the renewed ticket opens another.
      let rec = f.e.routeOf(route)
      check rec.isSome and rec.get.failure.isNone
      let (ok2, s2) = f.session(renewed.ticketOf)
      check ok2 == ecOk
      var k2 = s2
      check k2.read(2).ok
      k2.close()
      rc.close()
      f.finish()

  suite "run.remote-routes: the retained observation (RUNTIME l.3140-3156; TRANSPORT l.993-997)":
    teardown:
      leftover()

    proc tryHello(f: Fx, ticket: seq[byte], p = a): (ErrorCode, string) =
      ## A provider session's Hello with `ticket` from party `p`, refused or
      ## not, then the connection's end.
      let s = f.dial(p)
      result = s.refusal(helloRequest(MeterModule, ticket, meterRoot).tryGet)
      discard s.endOf()

    test "[RUN-0585] [RUN-0586] [RUN-0590] [RUN-0594] [RUN-0597] [TRN-0166] [TRN-0167] [DECISIONS G417] [DECISIONS G570] every refused ticket gets the same NOT_AUTHORISED, with no message; the Runtime's record names its cause and the authenticated source Runtime, and no route it did not validate":
      let f = newFx()
      var rc = f.rcOpen()
      let (_, routes) = rc.establish("k1")
      let t = routes[0].ticketOf
      var answers: seq[(ErrorCode, string)]
      let refused = "a remote session Hello from Runtime "
      # Invalid: not 32 bytes. Missing: no such ticket.
      answers.add(f.tryHello(t[0 .. 30]))
      check f.seen(refused & a.id & " was refused (hrTicket: malformed)")
      var junk = newSeq[byte](32)
      junk[0] = 1
      answers.add(f.tryHello(junk))
      check f.seen(refused & a.id & " was refused (hrTicket: unknown)")
      # Incorrectly bound: another enrolled Runtime presents it. The record
      # names that Runtime, which the handshake authenticated, and neither the
      # route nor its consumer, which this attempt did not validate
      # (l.3150-3154; RUN-0594).
      answers.add(f.tryHello(t, c))
      let bound = f.e.diagnostics().filterIt("(hrTicket: wrongly bound)" in it)
      check bound.len == 1
      if bound.len == 1:
        check bound[0] == refused & c.id & " was refused (hrTicket: wrongly bound)"
        check routes[0].route notin bound[0]
        check a.id notin bound[0]
        check (Consumer & " of Runtime") notin bound[0]
      # Replayed: the first redemption consumed it.
      let (first, s1) = f.session(t)
      check first == ecOk
      let unknownBefore = f.e.diagnostics().countIt(
          (refused & a.id & " was refused (hrTicket: unknown)") in it
        )
      answers.add(f.tryHello(t))
      check f.e.diagnostics().countIt(
        (refused & a.id & " was refused (hrTicket: unknown)") in it
      ) == unknownBefore + 1
      var k1 = s1
      k1.close()
      # Expired: refused as expired when found at lookup, then deleted; as
      # unknown once the Runtime's sweep took it first.
      check f.e.setRemoteTicketLifeForTests(200).isOk
      let (_, short) = rc.establish("k2")
      check f.e.setRemoteTicketLifeForTests(0).isOk
      sleep(400 * Slow)
      answers.add(f.tryHello(short[0].ticketOf))
      check f.seen(refused & a.id & " was refused (hrTicket: expired)") or
        f.e.diagnostics().countIt(
          (refused & a.id & " was refused (hrTicket: unknown)") in it
        ) == unknownBefore + 2
      # Revoked: the export's disable revokes the route and deletes its ticket.
      let (_, more) = rc.establish("k3")
      check rc.setExport(f.port, MeterId, false) == ecOk
      check waitUntil(
        proc(): bool =
          f.e.failureOf(more[0].route) == "export-disabled"
      )
      answers.add(f.tryHello(more[0].ticketOf))
      check answers.len == 6
      # [TRANSPORT l.993-997] One answer: the listener process relays a refused
      # Hello's code alone, without message or detail (`remoterc.protocolError`).
      for x in answers:
        check x == (ecNotAuthorised, "")
      # Never a ticket in the record, and a refusal names a route only past its
      # ticket's validation.
      let d = f.e.diagnostics()
      check not d.anyIt("was refused (hrTicket" in it and " for route " in it)
      for x in [t, short[0].ticketOf, more[0].ticketOf]:
        check not d.anyIt(toHex(x) in it.toLowerAscii)
      rc.close()
      f.finish()

    test "[RUN-0589] [RUN-0597] [DECISIONS G417] [DECISIONS G570] a forwarded consumer's route decision is kept as a deny or as an evaluation failure, naming that consumer and its Runtime":
      let f = newFx()
      setScript(rule(vDeny, "establish-route"))
      var rc = f.rcOpen()
      let (denied, _) = rc.establish("k1")
      check denied == ecNotAuthorised
      setScript(rule(vError, "establish-route"))
      changePolicy(1)
      let (failed, none) = rc.establish("k2")
      check failed != ecOk
      check none.len == 0
      let mine = f.e.answers().filterIt(
          it.request.consumer.isForwarded and
            it.request.consumer.forwardedParts.runtime == a.id and
            it.request.consumer.forwardedParts.instance == Consumer and
            it.request.action == AuthzAction.aaRoute
        )
      check mine.anyIt(it.outcome == AuthzOutcome.azDeny)
      check mine.anyIt(it.outcome == AuthzOutcome.azEvaluationFailed)
      check f.e.routes().len == 0
      rc.close()
      f.finish()

  # Failed handshakes (RUNTIME l.3144; G571) ----------------------------------------------

  let
    expired = newParty(
      "2f1e0d9c-8b7a-4695-a483-726150493a04",
      notBefore = nowPosix() - 2 * 86400,
      notAfter = nowPosix() - 86400,
    )
    revoked = newParty("3a2b1c0d-9e8f-4a7b-8c6d-5e4f3a2b1c05")
    stranger = newParty("4b3c2d1e-0f9a-4b8c-9d7e-6f5a4b3c2d06") # enrolled nowhere
    failSnapshot = snapshotMessage(
      snapshotOf(
        [a, c, expired],
        [
          activeRecord(a),
          activeRecord(c),
          activeRecord(expired),
          EnrollmentRecord(runtime: revoked.id, revision: 2, status: rsRevoked),
        ],
      )
    ).encode.get

  func failure(cause: FailureCause, step = -1): HandshakeFailure =
    HandshakeFailure(
      cause: cause, step: (if step < 0: Opt.none(int) else: Opt.some(step))
    )

  proc failureLines(f: Fx): seq[string] =
    ## [G571] The first listener's failed-handshake lines.
    let head = "remote listener 127.0.0.1:" & $f.port & ": "
    for line in f.e.diagnostics():
      let i = line.find(head)
      if i >= 0:
        result.add(line[i .. ^1])

  proc linesOf(f: Fx, cause: FailureCause, step = -1): seq[uint64] =
    ## [G571] The counts of the lines for the fold key (cause, step), in order.
    let name = "127.0.0.1:" & $f.port
    let head = "remote listener " & name & ": "
    for line in f.failureLines():
      var n = 0'u64
      var j = head.len
      while j < line.len and line[j] in {'0' .. '9'}:
        n = n * 10 + uint64(ord(line[j]) - ord('0'))
        inc j
      if n > 0 and line == failedText(name, failure(cause, step), n):
        result.add(n)

  proc failedCount(f: Fx, cause: FailureCause, step = -1): uint64 =
    for n in f.linesOf(cause, step):
      result += n

  proc reaches(f: Fx, cause: FailureCause, step: int, n: uint64): bool =
    waitUntil(
      proc(): bool =
        f.failedCount(cause, step) >= n
    )

  proc refusedDial(f: Fx, ctx: TlsContext, signer: Signer) =
    ## A handshake the listener refuses. A TLS 1.3 client may finish its side
    ## first and learn of the refusal from the alert, so a stream is closed.
    let r = waitFor connect(
      TlsTcpAddress(host: "127.0.0.1", port: f.port),
      ctx,
      pinnedCheck([srv]),
      signer,
      tls_fixtures.fastConfig(),
    )
    if r.isOk:
      discard r.get.readWithin(EndMs)
      waitFor r.get.close()

  proc tcpTo(f: Fx): StreamTransport =
    ## A plain TCP connection to the first listener.
    waitFor connect(initTAddress("127.0.0.1", Port(f.port)))

  proc readOne(t: StreamTransport): int =
    ## The bytes of one read; 0 once the listener closed the connection.
    var buf: array[64, byte]
    try:
      waitFor t.readOnce(addr buf[0], buf.len)
    except CatchableError:
      0

  suite "run.remote-routes: failed handshakes at the listener (RUNTIME l.3144; TRANSPORT l.1237-1238) [IMPL-DECISION G571]":
    teardown:
      leftover()

    test "[RUN-0587] [DECISIONS G571] each failed handshake is recorded by its cause and the verifier's step, with no peer's identity, key, certificate or address, and the listener serves on":
      let f = newFx(exports = @[], snap = failSnapshot)
      # enrollment, step 3: a key no Runtime holds, and a revoked Runtime's
      f.refusedDial(clientContext(stranger), keySigner(stranger.key, tlsClient))
      check f.reaches(fcEnrollment, EnrollmentStep, 1)
      f.refusedDial(clientContext(revoked), keySigner(revoked.key, tlsClient))
      # authentication, step 6: an enrolled certificate past its notAfter
      f.refusedDial(clientContext(expired), keySigner(expired.key, tlsClient))
      check f.reaches(fcAuthentication, 6, 1)
      # authentication, step 5: an enrolled key under a certificate that is not
      # the enrollment's anchor
      let notAnchor = newTlsContext(tlsClient, withCriticalExtension(a)).get
      f.refusedDial(notAnchor, keySigner(a.key, tlsClient))
      notAnchor.free()
      check f.reaches(fcAuthentication, 5, 1)
      # authentication, step 10: an enrolled certificate, the CertificateVerify
      # signed with another key
      f.refusedDial(clientContext(a), keySigner(c.key, tlsClient))
      check f.reaches(fcAuthentication, AfterCheckStep, 1)
      # authentication, step 0: no client certificate
      let bare = newTlsContextForTests(tlsClient, @[], withCertificate = false).get
      f.refusedDial(bare, keySigner(a.key, tlsClient))
      bare.free()
      check f.reaches(fcAuthentication, NoCertificateStep, 1)
      # tls: no TLS at all, as a scanner or a health check
      let t = f.tcpTo()
      let scanner = t.localAddress().port
      discard waitFor t.write("GET / HTTP/1.0\r\n\r\n")
      while t.readOne() > 0:
        discard
      waitFor t.closeWait()
      check f.reaches(fcTls, -1, 1)
      # The two refusals of one key reach the record, at once or at their
      # window's end.
      check f.reaches(fcEnrollment, EnrollmentStep, 2)
      # Nothing of a peer: no handshake that fails authenticates one, and an
      # address is no identity (TRANSPORT l.1254).
      let lines = f.failureLines()
      check lines.len >= 7
      for line in lines:
        check line.count("127.0.0.1") == 1
        check ":" & $scanner notin line
        for p in [a, c, expired, revoked, stranger]:
          check p.id notin line
          check toHex(p.spki) notin line.toLowerAscii
          check toHex(p.cert) notin line.toLowerAscii
        check "authenticated" notin line
      # No other effect: an enrolled peer still opens Runtime Control.
      var rc = f.rcOpen()
      rc.close()
      f.finish()

    test "[DECISIONS G571] a connection over the handshake bound is closed unread and recorded as over_bound; a burst of one key's failures is folded into at most two lines that count them all":
      let f = newFx(exports = @[])
      let bound = defaultTlsConfig().maxHandshakes
      var open: seq[StreamTransport]
      for i in 0 ..< bound:
        open.add(f.tcpTo()) # each a handshake in progress, accepted in order
      let over = f.tcpTo()
      check over.readOne() == 0 # closed, unread
      waitFor over.closeWait()
      check f.reaches(fcOverBound, -1, 1)
      check f.linesOf(fcOverBound) == @[1'u64]
      check f.linesOf(fcTls).len == 0
      # Every held handshake ends at once: one key's burst.
      for t in open:
        waitFor t.closeWait()
      check f.reaches(fcTls, -1, uint64(bound))
      let tls = f.linesOf(fcTls)
      check tls.len in 1 .. 2
      check tls[0] == 1
      check f.failedCount(fcTls) == uint64(bound)
      f.finish()

    test "[RUN-0587] [DECISIONS G571] a stopping listener sends the failures it held; a handshake its stop ended is not recorded":
      let f = newFx(exports = @[], snap = failSnapshot)
      f.refusedDial(clientContext(stranger), keySigner(stranger.key, tlsClient))
      f.refusedDial(clientContext(stranger), keySigner(stranger.key, tlsClient))
      let pending = f.tcpTo() # a handshake in progress at the stop
      var rc = f.rcOpen()
      discard rc.setListener(f.port, false) # its own connection ends with it
      rc.close()
      check f.reaches(fcEnrollment, EnrollmentStep, 2)
      check f.failedCount(fcEnrollment, EnrollmentStep) == 2
      check f.linesOf(fcTls).len == 0
      check f.linesOf(fcTimeout).len == 0
      waitFor pending.closeWait()
      f.finish()

  suite "run.remote-routes: the failed-handshake fold and report (G571) [IMPL-DECISION G571]":
    test "[DECISIONS G571] a key's first failure is reported at once and the rest of its window at the window's end; the window doubles to 60 s while the key keeps failing, and is 1 s again after a quiet one":
      var fold: FailFold
      let k = failure(fcEnrollment, EnrollmentStep)
      # 50 failures in under a second: two reports, counting all 50.
      check fold.add(k, 0) == Opt.some(FoldReport(failure: k, count: 1))
      for i in 1 .. 49:
        check fold.add(k, int64(i) * 10).isNone
      check fold.due() == Opt.some(FoldWindowMs)
      check fold.tick(FoldWindowMs - 1).len == 0
      check fold.tick(FoldWindowMs) == @[FoldReport(failure: k, count: 49)]
      # While it keeps failing, each window twice the last, to 60 s.
      var now = FoldWindowMs
      var width = 2 * FoldWindowMs
      var widths: seq[int64]
      for round in 0 ..< 8:
        check fold.windowOf(k) == Opt.some(width)
        widths.add(width)
        check fold.add(k, now + 1).isNone
        now += width
        check fold.tick(now) == @[FoldReport(failure: k, count: 1)]
        width = min(width * 2, FoldWindowMaxMs)
      check widths == @[2_000'i64, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
      # A quiet window closes the key: its next failure is at once, in 1 s.
      now += fold.windowOf(k).get
      check fold.tick(now).len == 0
      check fold.windowOf(k).isNone
      check fold.due().isNone
      check fold.add(k, now + 5) == Opt.some(FoldReport(failure: k, count: 1))
      check fold.windowOf(k) == Opt.some(FoldWindowMs)

    test "[DECISIONS G571] keys are folded apart; a stop flushes what is held, in key order":
      var fold: FailFold
      let keys = [
        failure(fcAuthentication, 6),
        failure(fcAuthentication, NoCertificateStep),
        failure(fcEnrollment, EnrollmentStep),
        failure(fcTimeout),
        failure(fcTls),
        failure(fcLocal),
        failure(fcOverBound),
      ]
      for k in keys:
        check fold.add(k, 0).isSome # each its own key: each at once
      for i, k in keys:
        for n in 0 .. i:
          check fold.add(k, 10).isNone
      check fold.due() == Opt.some(FoldWindowMs)
      let flushed = fold.flush()
      check flushed.mapIt(it.failure) ==
        @[
          failure(fcAuthentication, NoCertificateStep),
          failure(fcAuthentication, 6),
          failure(fcEnrollment, EnrollmentStep),
          failure(fcTimeout),
          failure(fcTls),
          failure(fcLocal),
          failure(fcOverBound),
        ]
      check flushed.mapIt(it.count) == @[2'u64, 1, 3, 4, 5, 6, 7]
      check fold.due().isNone
      check fold.flush().len == 0

    test "[DECISIONS G571] a handshake_failed report carries its key and count; a count of 0, or a step its cause does not take, lacks or allows, is malformed, which ends the process":
      # The 15 keys of the bound: authentication with steps 0, 1, 2 and 4 to 10,
      # enrollment with 3, and the four causes without a step.
      var keys: seq[HandshakeFailure]
      for cause in FailureCause:
        for step in -1 .. 255:
          let k = failure(cause, step)
          if k.stepOk:
            keys.add(k)
      check keys.len == 15
      for k in keys:
        let back = carrier.decodeMessage(handshakeFailed(k, 7).encode.get).get
        check back.kind == LcnRchMessageKind.lcn_Rch_handshake_failed
        let r = failureOf(back.arm_lcn_Rch_handshake_failed)
        check r.isOk
        check r.get.failure == k
        check r.get.count == 7
      let saturated = carrier.decodeMessage(
        handshakeFailed(failure(fcTls), high(uint64)).encode.get
      ).get
      check failureOf(saturated.arm_lcn_Rch_handshake_failed).get.count == high(uint64)
      for (k, count) in [
        (failure(fcTls), 0'u64),
        (failure(fcTimeout, 1), 1'u64),
        (failure(fcOverBound, 0), 1'u64),
        (failure(fcAuthentication), 1'u64),
        (failure(fcAuthentication, EnrollmentStep), 1'u64),
        (failure(fcAuthentication, 11), 1'u64),
        (failure(fcAuthentication, 255), 1'u64),
        (failure(fcEnrollment), 1'u64),
        (failure(fcEnrollment, 4), 1'u64),
      ]:
        let m = carrier.decodeMessage(handshakeFailed(k, count).encode.get).get
        check failureOf(m.arm_lcn_Rch_handshake_failed).isErr
      check failedText("h:1", failure(fcEnrollment, 3), 1) ==
        "remote listener h:1: 1 TLS handshake failed (enrollment, step 3)"
      check failedText("h:1", failure(fcTimeout), 2) ==
        "remote listener h:1: 2 TLS handshakes failed (timeout)"
      check failedText("h:1", failure(fcOverBound), 1) ==
        "remote listener h:1: 1 connection closed unread over the handshake or connection bound"
