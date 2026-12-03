## Dedicated system-service isolation under saturated output pools and host
## workers (Tier 5 pre-close; DECISIONS G504; PKG-0559; PM §15.1 l.1769).
##
## Runs with the default Runtime call-worker pool (64 + 64) and Module Host
## dispatch pool (64) so the acceptance case can hold BOTH transport output
## pools (`io.outputPool` and `lp.pendingOut`) at their ordinary caps across 8
## stalled ordinary connections AND saturate all 64 ordinary host workers while
## ordinary reader `get_runtime_handoff` calls queue behind them, then verify
## that a Runtime system-service `get_runtime_handoff` still completes cleanly
## well below `writeStallTimeout` (30 s).

import std/[monotimes, os, times]
import unittest2
import logos_sdk_common/testing/repopaths
import ../src/logos_core/runtime/engine
import logos_sdk_common/abi/types
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, outcome]
import logos_sdk_common/codegen/common_types
import logos_sdk_common/pins
import logos_sdk_common/base/clock
import logos_sdk_common/testing/[kitruntime, specdata, testdirs]
import logos_sdk/testing/kitbuild
import logos_sdk/testing/fixtures/[meter_impl, fetch_fake_impl]
import logos_sdk/testing/generated/meter_module_calls
import logos_sdk_common/contracts/generated/lcn_storage_fetch_root
import ../src/logos_core/pins as core_pins

let
  repo = repoRoot(1)
  work = scratchBase(repo / "build") / "system-isolation" / kitVariant
  cfgTypesDoc = mirror("CFG/9.configuration-types.cddl")
removeDir(work)
createDir(work)

include ./support/routefixture

# [DECISIONS G107] Every case is POSIX only: a Module Host is reached over the
# local transport, which fails closed on Windows until step 5-9 builds G329-G333.
when defined(posix):
  import logos_sdk_common/crypto/blake3
  import std/posix except Time, Clock
  import
    ./support/lgxbuild,
    ../src/logos_core/testing/
      [modulehostbuild, pmbuild, pmfixture, sanitizerenv, shortdir],
    ../src/logos_core/pm/input_types,
    ../src/logos_core/transport/[boundary, envelope, framing, hello, limits, session],
    ../src/logos_core/transport/io/[api, sock]
  import ./support/trnowner except Provider, now, binding, issue, live, release, gate
  from logos_sdk/testing/generated/fetch_fake_module_calls import
    invoke, FetchFakeSetReadinessRequest, FetchFakeSetReadinessRequestReadinessChoice,
    FetchFakeSetReadinessRequestReadinessChoiceKind

  const
    MiB = 1024 * 1024
    Answer = 60 * Slow ## seconds: bounds a wait for the Package Manager
    Wait = 1000 * Answer ## ms
    PmModule = "logos_package_manager"
    RuntimeId = "9d41c6f2-7b38-4e05-a1c9-3f62d8e0b417"
    StalledCount = 8
    PadBytes = 2 * MiB ## ~2 MiB per handoff reply
    Hosts = [
      ("linux-x86_64", "linux", "x86_64"),
      ("linux-aarch64", "linux", "aarch64"),
      ("darwin-aarch64", "darwin", "aarch64"),
      ("darwin-x86_64", "darwin", "x86_64"),
    ]

  let
    hostProgram = moduleHostProgram()
    fakeLib = buildKitLibrary("fetch_fake_impl.nim", "sisfake")
    pmLib = pmLibrary()
    shortBase = makeShortBase("lcnsi", "/e999/12345678/logos_fetch_fake_module.sock")
    contractDoc = readFile(sdkContractDir / "lcn_storage_fetch.cddl")
    fakeSet = acceptContractSet(
      readFile(fixtureDir / "fetch_fake_module.cddl"), [contractDoc]
    ).tryGet
    fakeRoot = fakeSet.primary.root
    fakeSchema = encodeCbor(schemaResponse(fakeSet, fakeRoot).tryGet)
    pmSet = acceptContractSet(
      core_pins.PackageManagerContractDocument,
      [],
      [core_pins.PackageManifestDocument, cfgTypesDoc],
      AcceptOptions(system: true),
    ).tryGet
    pmRoot = pmSet.primary.root
    pmSchema = encodeCbor(schemaResponse(pmSet, pmRoot).tryGet)
    pmBoundary = boundary(pmSet, pmRoot).tryGet

  proc digestOf(path: string): array[32, byte] =
    let bytes = readFile(path)
    blake3(bytes.toOpenArrayByte(0, bytes.high))

  let
    fakeDigest = digestOf(fakeLib)
    pmDigest = digestOf(pmLib)
    (orgKey, orgPub) = testKey(1)
    bigPkg = modulePackage(
        name = "logos.big",
        version = "1.0.0",
        config = Opt.some(tunerSpec(default = Opt.some(tunerValue(pad = PadBytes)))),
        allHosts = true,
      )
      .packed("org", orgKey)
    trust = trustOf([anchorOf("org", ["logos.big"], orgPub)]).trustBytes
    document = catalogBytes(
      @[entryOf("logos.big", "1.0.0", locator = "fetch-fake/state/logos.big-1.0.0")]
    )

  proc readerNames(): seq[string] =
    result = @["c"]
    for i in 0 ..< StalledCount:
      result.add("r" & $i)

  proc pmInputBytes(): seq[byte] =
    var v = pmValue(
      trust,
      document,
      bindings = [("main", "hf")],
      catalogLocator = "fetch-fake/state/catalog",
    )
    v.readers = Opt.some(readerNames())
    v.runtime_instance_id = Opt.some(RuntimeId)
    v.encode.tryGet

  proc hostedConfig(): EngineConfig =
    result = config()
    result.stateRoot = Opt.some(result.workDir / "state")
    result.moduleHost = Opt.some(hostProgram)
    result.moduleHostEnv = @SanitizerEnv
    result.runtimeInstanceId = RuntimeId
    result.endpointDir = shortBase / ("e" & $engines)
    var t = fastConfig()
    t.helloTimeout = int64(Answer) * 1000 * Ms
    t.admissionTimeout = int64(Answer) * 1000 * Ms
    t.writeStallTimeout = 30_000 * Ms * Slow
    # Reserve 16 MiB + 4 in outputPool and 16 MiB in pendingOut for system-service
    # sessions; ordinary caps are 24 MiB - 4 and 4 MiB respectively.
    t.connOutputBytes = 2 * int(MinFrameLimit) + 64 * 1024
    t.maxOutputBytes = 40 * MiB
    t.maxPendingOutputBytes = 20 * MiB
    result.transport = Opt.some(t)
    result.shutdownGrace = initDuration(seconds = 10 * Slow)
    result.protectedInputs = @[("pm", pmInputBytes())]
    result.packageManager = Opt.some("pm")
    result.clock = systemClock()

  proc stateDir(cfg: EngineConfig, state: string): string =
    result = cfg.stateRoot.get / state
    createDir(result)

  proc stock(cfg: EngineConfig) =
    let dir = cfg.stateDir("f") / "objects"
    createDir(dir)
    writeFile(dir / "catalog", textOf(document))
    writeFile(dir / "logos.big-1.0.0", textOf(bigPkg))

  proc fakeRecord(): ModuleRecord =
    ModuleRecord(
      module: "fetch_fake_module",
      strategy: stHostedDynamic,
      placement: "process",
      artifact: ArtifactRecord(
        id: "fetchfake", localPath: fakeLib, hash: fakeDigest, hashSuite: HashSuiteId
      ),
      primaryContract: Opt.some(fakeRoot),
      implements: @[LcnStorageFetchRoot],
      stateAssignment: Opt.some("f"),
    )

  proc pmRecord(): ModuleRecord =
    ModuleRecord(
      module: PmModule,
      strategy: stHostedDynamic,
      placement: "process",
      artifact: ArtifactRecord(
        id: PmModule, localPath: pmLib, hash: pmDigest, hashSuite: HashSuiteId
      ),
      primaryContract: Opt.some(pmRoot),
      stateAssignment: Opt.some("p"),
    )

  var driver, pm: LogosRouteHandle
  var opened = 0

  proc open(
      rc: ptr LogosRuntimeControlBinding, root: Digest, schema: seq[byte]
  ): LogosRouteHandle =
    inc opened
    let made = rc.establish("k" & $opened, root)
    check made.code == ecOk
    if made.code != ecOk:
      return
    let (code, h) = rc.materialize(made.routesOf.routes[0].route, root, schema)
    check code == ecOk
    h

  proc releaseAll() =
    for h in [addr driver, addr pm]:
      if h[].vtable != nil:
        h[].release()
      h[] = LogosRouteHandle()

  proc drive(to: FetchFakeSetReadinessRequestReadinessChoiceKind): bool =
    invoke(
      addr driver,
      FetchFakeSetReadinessRequest(
        readiness: FetchFakeSetReadinessRequestReadinessChoice(kind: to)
      ),
    ).isOk

  func identity(package, version: string): CborValue =
    cborMap((cbor("package"), cbor(package)), (cbor("version"), cbor(version)))

  proc call(h: var LogosRouteHandle, meth: string, request: CborValue): RcResult =
    raw(h, meth, encodeCbor(request))

  proc valueOf(r: RcResult): CborValue =
    result = cborMap()
    check r.code == ecOk
    checkpoint r.message
    let v = decodeCbor(r.response)
    if v.isOk:
      result = v.get

  func field(v: CborValue, names: varargs[string]): CborValue =
    result = v
    for n in names:
      let x = result.lookup(n)
      if x.isNone:
        return cborMap()
      result = x.get

  proc acquired(): bool =
    waitUntil(
      proc(): bool =
        let r = pm.call("inspect_package", identity("logos.big", "1.0.0"))
        r.code == ecOk and decodeCbor(r.response).isOk and
          decodeCbor(r.response).get.lookup("inspection").isSome,
      Answer,
    )

  proc bindingReady(e: Engine): bool =
    waitUntil(
      proc(): bool =
        let v = e.systemBindingForTests()
        v.state == "bsReady" and v.established,
      Answer,
    )

  # Raw non-reading ordinary sessions -----------------------------------------------------

  type StalledConn = object
    fd: cint
    caller: CallerConn

  proc setBlocking(fd: cint) =
    let fl = fcntl(fd, F_GETFL)
    discard fcntl(fd, F_SETFL, fl and not O_NONBLOCK)

  proc rawConnect(path: string): cint =
    result = unixSocket()
    doAssert result >= 0
    let r = sockConnect(result, cstring(path))
    if -r == sock.EINPROGRESS:
      var p = TPollfd(fd: result, events: POLLOUT)
      doAssert posix.poll(addr p, 1, 5000) == 1
      doAssert connectResult(result) == 0
    else:
      doAssert r == 0, "connect: " & errText(r)
    setBlocking(result)

  proc sendAll(fd: cint, data: openArray[byte]): bool =
    var off = 0
    while off < data.len:
      let n = sockSend(fd, unsafeAddr data[off], csize_t(data.len - off))
      if n < 0:
        return false
      off += int(n)
    true

  proc readHello(fd: cint, timeoutMs = Wait): bool =
    var reader = newFrameReader()
    var buf: array[4096, byte]
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while getMonoTime() < deadline:
      var p = TPollfd(fd: fd, events: POLLIN)
      let pr = posix.poll(addr p, 1, 20)
      if pr <= 0:
        continue
      let n = posix.read(fd, addr buf[0], buf.len)
      if n <= 0:
        return false
      let fed = reader.feed(buf.toOpenArray(0, n - 1))
      if fed.isErr:
        return false
      for body in fed.get:
        let m = decodeMessage(body)
        if m.isOk and m.get.kind == mkHello:
          return true
    false

  proc openStalled(rc: ptr LogosRuntimeControlBinding): StalledConn =
    inc opened
    let made = rc.establish("s" & $opened, pmRoot)
    doAssert made.code == ecOk, made.message
    let d = made.routesOf.routes[0].invocation
    doAssert d.isSome and
      d.get.kind == LogosNSRuntimeControlInvocationDescriptorKind.Case0
    let path = d.get.arm_0.path
    let tbytes = d.get.arm_0.ticket
    doAssert tbytes.len == TicketBytes
    let fd = rawConnect(path)
    let hello = Hello(module: PmModule, token: tbytes, schema: pmRoot)
    let hbody = encodeCbor(toCbor(Message(kind: mkHello, hello: hello)))
    doAssert sendAll(fd, frame(hbody).tryGet)
    doAssert readHello(fd), "Hello response did not arrive on stalled reader session"
    StalledConn(fd: fd, caller: callerConn(pmBoundary))

  proc sendHandoffReq(sc: var StalledConn): bool =
    let params = cborMap(
      (cbor("module"), cbor("alpha_module")),
      (cbor("package"), identity("logos.big", "1.0.0")),
    )
    let req = sc.caller.request("get_runtime_handoff", params).tryGet
    sendAll(sc.fd, frame(req[1]).tryGet)

  proc stillOpenAndBuffered(fd: cint): bool =
    var p = TPollfd(fd: fd, events: POLLIN)
    let r = posix.poll(addr p, 1, 0)
    r == 1 and (p.revents and POLLIN) != 0 and (p.revents and (POLLHUP or POLLERR)) == 0

  suite "system-service output and worker isolation (DECISIONS G504; PM §15.1)":
    teardown:
      releaseAll()
      leftover()

    test "[PKG-0559] [IMPL-DECISION G504] with 8 stalled ordinary connections holding both output pools full and ordinary reader handoffs queued behind them, a Runtime system-service get_runtime_handoff still completes cleanly well below writeStallTimeout":
      let cfg = hostedConfig()
      cfg.stock()
      discard cfg.stateDir("p")
      let e = fixtureEngine(cfg)
      discard e.started(fakeRecord(), "hf")
      check e.started(pmRecord(), "pm").state == msReady
      let rc = e.startClient("c")[1]
      driver = rc.open(fakeRoot, fakeSchema)
      pm = rc.open(pmRoot, pmSchema)
      check drive(FetchFakeSetReadinessRequestReadinessChoiceKind.Ready)
      check acquired()
      check e.bindingReady()

      # Install the ~512 KiB module package so every handoff reply is large.
      let inst = pm.call("install_package", identity("logos.big", "1.0.0")).valueOf
      check inst.field("installed", "identity") == identity("logos.big", "1.0.0")

      # Open 8 ordinary reader sessions on raw sockets and stop reading after Hello.
      var stalled: seq[StalledConn]
      defer:
        for sc in stalled:
          if sc.fd >= 0:
            discard fdClose(sc.fd)
      for i in 0 ..< StalledCount:
        let rrc = e.startClient("r" & $i)[1]
        stalled.add(openStalled(rrc))

      # Wave 1: 8 x ~2 MiB = ~16 MiB across all 8 stalled ordinary connections
      # (1 per reader, within PagesAggregate = 8 so none is refused, and below
      # io.outputPool's 24 MiB ordinary cap so every one of the 8 connections
      # commits bytes into io.outputPool and fills its OS socket buffer).
      for i in 0 ..< StalledCount:
        check stalled[i].sendHandoffReq()
      check waitUntil(
        proc(): bool =
          for i in 0 ..< StalledCount:
            if not stillOpenAndBuffered(stalled[i].fd):
              return false
          true,
        Answer,
      )
      # Wave 2: another 8 x ~2 MiB = ~16 MiB (cumulative ~32 MiB) finishes
      # filling io.outputPool's remaining ~8 MiB ordinary cap, fills
      # lp.pendingOut's 4 MiB ordinary cap, and blocks ordinary host workers
      # on sbBusy.
      for i in 0 ..< StalledCount:
        check stalled[i].sendHandoffReq()
      sleep(500 * Slow)
      # Wave 3: queue another 8 ordinary reader get_runtime_handoff calls
      # directly behind the saturated pools and blocked host workers.
      for i in 0 ..< StalledCount:
        check stalled[i].sendHandoffReq()
      sleep(100 * Slow)

      # All 8 ordinary connections are still open with unread bytes buffered.
      for i in 0 ..< StalledCount:
        check stillOpenAndBuffered(stalled[i].fd)

      # Runtime system-service get_runtime_handoff must complete cleanly well
      # below the 30 s writeStallTimeout.
      let started = getMonoTime()
      let id = e.requestHandoffForTests("logos.big", "1.0.0", "alpha_module", Wait)
      discard waitUntil(
        proc(): bool =
          e.handoffOutcomeForTests(id).done,
        15 * Slow,
      )
      let elapsedMs = (getMonoTime() - started).inMilliseconds
      let r = e.handoffOutcomeForTests(id)
      check r.done and r.ok
      checkpoint("system-service get_runtime_handoff elapsedMs=" & $elapsedMs)
      check elapsedMs < 10_000 * Slow
      if r.done and r.ok:
        let v = decodeCbor(r.result).tryGet
        let h = v.field("handoff")
        check h.field("module") == cbor("alpha_module")
        check h.field("package") == identity("logos.big", "1.0.0")
        let defVal = h.field("configuration", "default_value")
        check defVal.kind == ckBytes and defVal.bytes.len >= PadBytes

      # The 8 stalled ordinary connections are still open (none timed out).
      for i in 0 ..< StalledCount:
        check stillOpenAndBuffered(stalled[i].fd)

      # Close the stalled peers so the host drains and tears down promptly.
      for i in 0 ..< stalled.len:
        discard fdClose(stalled[i].fd)
        stalled[i].fd = -1
      releaseAll()
      e.finish()
else:
  suite "system-service output and worker isolation (POSIX only)":
    test "[IMPL] the isolation case needs a Module Host on local stream sockets and std/posix":
      skip()
