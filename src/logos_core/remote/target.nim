## The target role of `logos_remote` (Tier 5 step 5-7a-4; DECISIONS G411,
## G416, G572; 5-7a plan §3.1, §3.13) [IMPL]. One process per remote Runtime
## this node holds a binding or route to. It runs no module code and holds no
## engine state (owner decision B1): it dials TLS 1.3 to the addresses logosd
## gives it, authenticates the peer as its one named target Runtime against
## the trust snapshot of logosd's start (`expectRuntime`), carries outbound
## Runtime Control frames on the control channel, and serves local legs on
## fd 4 (the unix-stream listener logosd created and validated, G416) for
## remote provider sessions. No module payload crosses the control channel
## (plan §3.16).
##
## Descriptors (`hostspawn.c`): fd 3 the control channel (a socket pair), fd 4
## the unix-stream local-leg listener logosd bound, fd 5 the restart lock,
## into which the process writes its pid. Arguments:
## `target --parent=<logosd's pid>`, and `--allow-core-dumps` when the
## configuration allows them (G795).
##
## Messages, in order: `snapshot`, `test_key` (tests only: `-d:logosTestSigning`
## and `-d:lcnTestHooks`), `target_init`; the process adopts fd 4, begins
## accepting local legs, and answers `target_ready`. Then:
## - `open_rc`: opens one TLS connection per consumer (`RUN-0341`), sends the
##   consumer's Hello (`RUN-0339`), validates the Hello response (`RUN-0508`,
##   `IFC-0497`), and answers `rc_opened` or `open_failed` (`IFC-0941`).
## - `open_session`: opens one TLS connection per route session (`TRN-0209`),
##   obtains RFC 9266 `tls-exporter` (`TRN-0231`), sends the remote Hello
##   carrying the one-time route ticket (`RUN-0535`), validates the response,
##   binds `local_ticket` (by BLAKE3 digest) to that TLS connection and its
##   channel binding, and answers `session_ready` or `open_failed`.
## - `rc_out` / `rc_in`: relays Runtime Control frames on open RC connections.
## - `close_conn` / `conn_closed`: ends one connection and its leg.
## - `handshake_failed`: folds dial-side TLS failures (`RUN-0587`, `G571`),
##   naming no peer.
## - `stop`: orderly end, flushing folded failures before exiting.

{.push raises: [].}

import std/[monotimes, tables]
from std/cmdline import commandLineParams
when defined(posix):
  from std/posix import nil
elif defined(windows):
  from std/os import getCurrentProcessId
  import std/[strutils, winlean]
  import ../transport/io/[watch, winasync]
  from ../transport/io/winhandoff import disableBackupPrivileges, ignoreConsoleSignals
import chronos
import results
import logos_sdk_common/base/[parentwatch, testhooks, wipe]
import logos_sdk_common/cbor
import logos_sdk_common/crypto/blake3
import logos_sdk_common/iface/outcome
import ../transport/[envelope, hello, limits]
import ../transport/io/[endpoint, sock]
import ../transport/tls/[engine, params, signing, stream, trust, verify]
import ./[carrier, failfold, leg]

const TestKey = defined(logosTestSigning) and defined(lcnTestHooks)

when TestKey:
  import ../transport/tls/[p256, testsigner]

testHooksMarker("remote_target")

const
  ControlFd* = cint(3)
  ListenFd* = cint(4)
  LockFd* = cint(5)
  RoleTarget* = "target"
  ExitUsage = 2
  ExitLost = 70
  RuntimeControlModule = "logos_runtime_control"
  PendingLegTtlMs = 60_000 ## [IMPL] pending local leg ticket redemption window
  RefusalMs = 500 ## [IMPL] for the ProtocolError that answers a bad Hello response

type
  Phase = enum
    phSnapshot
    phInit
    phServing

  PendingLeg = ref object
    id: uint64
    s: TlsStream
    provider: string
    expectedRoot: Digest
    channelBinding: seq[byte]
      ## [SPEC TRANSPORT l.1265-1273; TRN-0231] RFC 9266 `tls-exporter` bound
      ## to this local leg; wiped on session end
    helloResp: seq[byte]
    digest: Digest
    timer: TimerCallback

  Conn = ref object
    id: uint64
    s: TlsStream
    isSession: bool
    once: bool
    pendingDigest: Opt[Digest]
    legConn: LegTransport
    channelBinding: seq[byte]
    ended: bool

  Target = ref object
    ctl: LegTransport
    listenFd: cint
    reader: FrameReader
    phase: Phase
    trust: TrustSnapshot
    runtime: string ## the one target Runtime this process serves
    cfg: TlsConfig
    ctx: TlsContext
    client: SignClient
    signer: Signer
    legLimit: uint32
    closeWaitMs: int
    conns: Table[uint64, Conn]
    pending: Table[Digest, PendingLeg]
    streams: StreamRegistry
    fold: FailFold
    foldTimer: TimerCallback
    foldAt: int64
    lastWrite: Future[int].Raising([TransportError, CancelledError])
    closing: bool
    acceptTask: Future[void].Raising([])
    when TestKey:
      key: P256Key

when defined(posix):
  var targetWatcher: Thread[ParentWatch]
elif defined(windows):
  var targetWinWatcher: Thread[uint]
  proc cExit(code: cint) {.importc: "_exit", header: "<stdlib.h>", noreturn.}
  proc winGetProcessId(
    hProcess: Handle
  ): DWORD {.stdcall, dynlib: "kernel32", importc: "GetProcessId".}

proc say(msg: string) =
  try:
    stderr.writeLine("logos_remote: " & msg)
  except IOError:
    discard

proc ended(msg: string, code: int) {.noreturn.} =
  if msg.len > 0:
    say(msg)
  quit(code)

proc lost(msg: string) {.noreturn.} =
  if msg.len > 0:
    say(msg)
  when defined(posix):
    posix.exitnow(ExitLost)
  elif defined(windows):
    cExit(ExitLost)
  else:
    quit(ExitLost)

when defined(posix):
  proc watcherMain(w: ParentWatch) {.thread.} =
    waitParentEnd(w, ControlFd)
    posix.exitnow(ExitLost)

  proc writePid(fd: cint) =
    let text = $posix.getpid() & "\n"
    discard posix.ftruncate(fd, 0)
    discard posix.pwrite(fd, unsafeAddr text[0], text.len, 0)

elif defined(windows):
  proc winWatcherMain(parentH: uint) {.thread.} =
    var code: uint32 = 0
    discard winWaitProcess(parentH, 0xFFFFFFFF'u32, addr code)
    cExit(ExitLost)

  proc writePidWin(lockH: uint) =
    let text = $getCurrentProcessId() & "\n"
    var written: int32 = 0
    discard
      writeFile(Handle(lockH), unsafeAddr text[0], int32(text.len), addr written, nil)

  proc parseUintFlag(args: seq[string], prefix: string): Opt[uint] =
    for a in args:
      if a.startsWith(prefix):
        try:
          return Opt.some(uint(parseBiggestUInt(a[prefix.len .. ^1])))
        except ValueError:
          return Opt.none(uint)
    Opt.none(uint)

proc send(r: Target, m: LcnRchMessage) =
  let f = frameOf(m).valueOr:
    lost(error)
  let w = r.ctl.write(f)
  r.lastWrite = w
  w.addCallback(
    proc(udata: pointer) {.gcsafe, raises: [].} =
      if w.failed:
        lost("the control channel failed")
  )

proc nowMs(): int64 =
  getMonoTime().ticks div 1_000_000

proc sendReports(r: Target, reports: openArray[FoldReport]) =
  for x in reports:
    r.send(handshakeFailed(x.failure, x.count))

proc armFold(r: Target) {.gcsafe.} =
  let due = r.fold.due()
  if due.isNone:
    return
  if r.foldTimer != nil:
    if r.foldAt <= due.get:
      return
    clearTimer(r.foldTimer)
    r.foldTimer = nil
  r.foldAt = due.get
  r.foldTimer = setTimer(
    Moment.fromNow(milliseconds(max(due.get - nowMs(), 0))),
    proc(udata: pointer) {.gcsafe, raises: [].} =
      r.foldTimer = nil
      r.sendReports(r.fold.tick(nowMs()))
      r.armFold(),
  )

proc failed(r: Target, f: HandshakeFailure) =
  ## [RUN-0587; G571] Dial-side failed handshake fold; names no peer.
  let now = r.fold.add(f, nowMs())
  if now.isSome:
    r.sendReports([now.get])
  r.armFold()

func protocolError(code: ErrorCode): seq[byte] =
  encodeCbor(
    toCbor(Message(kind: mkProtocolError, protocolError: InvocationFailure(code: code)))
  )

func toDigest(b: openArray[byte]): Digest =
  for i in 0 ..< min(b.len, result.len):
    result[i] = b[i]

func clipErr(s: string): string =
  if s.len <= 512:
    s
  else:
    s[0 ..< 512]

func dialErrorCode(f: Opt[HandshakeFailure]): ErrorCode =
  ## [IFC-0941, RUN-0508, TRN-0222] Preserve authentication/enrollment vs transport.
  ## [IMPL] NOT_AUTHORISED for our own failed check of the target: the spec
  ## prescribes no code for it (the remark is in the comments document).
  if f.isSome and f.get.cause in {fcAuthentication, fcEnrollment}:
    ecNotAuthorised
  else:
    ecTransport

proc finishConn(r: Target, id: uint64) =
  let c = r.conns.getOrDefault(id)
  if c == nil:
    return
  if c.pendingDigest.isSome:
    let d = c.pendingDigest.get
    if d in r.pending:
      let p = r.pending.getOrDefault(d)
      if p != nil:
        if p.timer != nil:
          clearTimer(p.timer)
          p.timer = nil
        wipe(p.channelBinding)
      r.pending.del(d)
    c.pendingDigest = Opt.none(Digest)
  wipe(c.channelBinding)
  r.conns.del(id)
  if not r.closing:
    r.send(toMessage(LcnRchConnClosed(id: id)))

proc sendOpenFailed(r: Target, id: uint64, code: ErrorCode, msg: string) =
  if not r.closing:
    r.send(
      toMessage(LcnRchOpenFailed(id: id, code: uint8(ord(code)), message: clipErr(msg)))
    )

proc tlsLimits(r: Target): TransportLimits =
  defaultLimits()

proc dialAndHello(
    r: Target,
    host: string,
    port: uint16,
    moduleName: string,
    expectedRoot: Digest,
    hello: seq[byte],
): Future[
    Result[
      tuple[s: TlsStream, cb: seq[byte], resp: seq[byte]],
      tuple[code: ErrorCode, msg: string],
    ]
] {.async: (raises: [CancelledError]).} =
  var lastFail = Opt.none(HandshakeFailure)
  let onFail = proc(f: HandshakeFailure) {.gcsafe, raises: [].} =
    lastFail = Opt.some(f)
    if not r.closing:
      r.failed(f)
  let addrObj = TlsTcpAddress(host: host, port: port)
  let sr = await connect(
    addrObj,
    r.ctx,
    expectRuntime(r.trust, r.runtime),
    r.signer,
    r.cfg,
    r.streams,
    onFailure = onFail,
  )
  if sr.isErr:
    return err((dialErrorCode(lastFail), sr.error))
  let s = sr.get
  let cb = s.takeChannelBinding().valueOr:
    await s.close()
    return err((ecTransport, "missing tls-exporter channel binding"))
  let sent = await s.writeFrame(hello)
  if sent.isErr:
    var tmpCb = cb
    wipe(tmpCb)
    await s.close()
    return err((ecTransport, sent.error))
  var first = Result[Opt[TlsFrame], string].err("timeout")
  try:
    first = await s.readFrame().wait(milliseconds(r.cfg.handshakeTimeoutMs))
  except AsyncTimeoutError:
    var tmpCb = cb
    wipe(tmpCb)
    await s.close()
    # [G697] logosd answers its consumer TRANSPORT_ERROR; the code tells it that
    # the authenticated peer did not answer.
    return err((ecTimeout, "timed out waiting for remote Hello response"))
  if first.isErr or first.get.isNone:
    var tmpCb = cb
    wipe(tmpCb)
    await s.close()
    let why = if first.isErr: first.error else: "peer closed before Hello response"
    return err((ecTransport, why))
  let body = first.get.get.body
  let check = acceptHelloResponse(
    Hello(module: moduleName, schema: expectedRoot), body, r.tlsLimits()
  )
  if check.isErr:
    var tmpCb = cb
    wipe(tmpCb)
    if not check.error.peer:
      # [SPEC TRANSPORT l.503-517 (TRN-0277)] The failing check's code
      # goes back while the connection is writable. A peer that reads nothing
      # holds the dial no longer than `RefusalMs`.
      try:
        discard await s.writeFrame(protocolError(check.error.code)).wait(
          milliseconds(RefusalMs)
        )
      except AsyncTimeoutError:
        discard
    await s.close()
    return err((check.error.code, check.error.msg))
  ok((s, cb, body))

proc openRc(r: Target, m: LcnRchOpenRc) {.async: (raises: []).} =
  let root = toDigest(m.expected_root)
  var res: Result[
    tuple[s: TlsStream, cb: seq[byte], resp: seq[byte]],
    tuple[code: ErrorCode, msg: string],
  ]
  try:
    res = await r.dialAndHello(m.host, m.port, RuntimeControlModule, root, m.hello)
  except CancelledError:
    r.sendOpenFailed(m.id, ecTransport, "cancelled")
    return
  if res.isErr:
    r.sendOpenFailed(m.id, res.error.code, res.error.msg)
    return
  let (s, cb, _) = res.get
  if r.closing:
    var tmpCb = cb
    wipe(tmpCb)
    await s.close()
    return
  let c = Conn(id: m.id, s: s, isSession: false, once: m.once, channelBinding: cb)
  r.conns[m.id] = c
  r.send(toMessage(LcnRchRcOpened(id: m.id)))
  while not c.ended and not r.closing:
    var f: Result[Opt[TlsFrame], string]
    try:
      f = await s.readFrame()
    except CancelledError:
      break
    if f.isErr or f.get.isNone:
      break
    if not c.ended and not r.closing:
      r.send(toMessage(LcnRchRcIn(id: c.id, frame: f.get.get.body)))
  await s.close()
  r.finishConn(c.id)

proc expirePending(r: Target, digest: Digest) =
  if digest notin r.pending:
    return
  let p = r.pending.getOrDefault(digest)
  r.pending.del(digest)
  if p == nil:
    return
  p.timer = nil
  let c = r.conns.getOrDefault(p.id)
  if c != nil:
    c.pendingDigest = Opt.none(Digest)
  wipe(p.channelBinding)
  asyncSpawn p.s.close()
  r.finishConn(p.id)

proc openSession(r: Target, m: LcnRchOpenSession) {.async: (raises: []).} =
  let root = toDigest(m.expected_root)
  let digest = blake3(m.local_ticket)
  var res: Result[
    tuple[s: TlsStream, cb: seq[byte], resp: seq[byte]],
    tuple[code: ErrorCode, msg: string],
  ]
  try:
    res = await r.dialAndHello(m.host, m.port, m.provider, root, m.hello)
  except CancelledError:
    r.sendOpenFailed(m.id, ecTransport, "cancelled")
    return
  if res.isErr:
    r.sendOpenFailed(m.id, res.error.code, res.error.msg)
    return
  let (s, cb, resp) = res.get
  if r.closing:
    var tmpCb = cb
    wipe(tmpCb)
    await s.close()
    return
  let p = PendingLeg(
    id: m.id,
    s: s,
    provider: m.provider,
    expectedRoot: root,
    channelBinding: cb,
    helloResp: resp,
    digest: digest,
  )
  p.timer = setTimer(
    Moment.fromNow(milliseconds(PendingLegTtlMs)),
    proc(udata: pointer) {.gcsafe, raises: [].} =
      r.expirePending(digest),
  )
  r.pending[digest] = p
  let c = Conn(id: m.id, s: s, isSession: true, pendingDigest: Opt.some(digest))
  r.conns[m.id] = c
  r.send(toMessage(LcnRchSessionReady(id: m.id)))

# Local-leg unix-stream listener (fd 4; G416, TRN-0231) -------------------------------------

when defined(posix):
  proc waitReadable(fd: AsyncFD): Future[void] {.async: (raises: [CancelledError]).} =
    let ready = Future[void].Raising([CancelledError]).init("remote.target.accept")
    let cb = proc(udata: pointer) {.gcsafe, raises: [].} =
      if not ready.finished:
        ready.complete()
    if addReader2(fd, cb).isErr:
      return
    try:
      await ready
    finally:
      discard removeReader2(fd)

elif defined(windows):
  proc waitWinAccept(
      fd: cint
  ): Future[void] {.async: (raw: true, raises: [CancelledError]).} =
    let f = Future[void].Raising([CancelledError]).init("remote.target.winAccept")
    proc onAccept(udata: pointer) {.gcsafe, raises: [].} =
      watchRemoveAccept(fd)
      if not f.finished:
        f.complete()

    if not watchAddAccept(fd, onAccept, nil):
      f.complete()
    f.cancelCallback = proc(udata: pointer) {.gcsafe, raises: [].} =
      watchRemoveAccept(fd)
    f

proc serveLeg(r: Target, legConn: LegTransport) {.async: (raises: []).} =
  var first = Opt.none(seq[byte])
  try:
    first = await readLeg(legConn, r.legLimit).wait(milliseconds(LegConnectMs))
  except AsyncTimeoutError, CancelledError:
    await legConn.closeWait()
    return
  if first.isNone:
    await legConn.closeWait()
    return
  let parsed = readHello(first.get, r.tlsLimits())
  if parsed.isErr:
    try:
      discard await legConn.writeLeg(protocolError(parsed.error.code))
    except CancelledError:
      discard
    await legConn.closeWait()
    return
  let (h, schemaOk) = parsed.get
  if h.token.len != 32:
    try:
      discard await legConn.writeLeg(protocolError(ecNotAuthorised))
    except CancelledError:
      discard
    await legConn.closeWait()
    return
  let digest = blake3(h.token)
  var p: PendingLeg = nil
  if digest in r.pending:
    p = r.pending.getOrDefault(digest)
    r.pending.del(digest)
  if p == nil:
    try:
      discard await legConn.writeLeg(protocolError(ecNotAuthorised))
    except CancelledError:
      discard
    await legConn.closeWait()
    return
  if p.timer != nil:
    clearTimer(p.timer)
    p.timer = nil
  let c = r.conns.getOrDefault(p.id)
  if c != nil:
    c.pendingDigest = Opt.none(Digest)
  var mismatch = Opt.none(ErrorCode)
  if h.module != p.provider:
    mismatch = Opt.some(ecInvalidParams)
  elif not schemaOk or h.schema != p.expectedRoot:
    mismatch = Opt.some(ecVersionMismatch)
  elif p.channelBinding.len != 32 or p.s.isClosed or c == nil or c.ended or r.closing:
    mismatch = Opt.some(ecNotAuthorised)
  if mismatch.isSome:
    try:
      discard await legConn.writeLeg(protocolError(mismatch.get))
    except CancelledError:
      discard
    await legConn.closeWait()
    await p.s.close()
    wipe(p.channelBinding)
    r.finishConn(p.id)
    return
  c.legConn = legConn
  c.channelBinding = p.channelBinding
  var sent = false
  try:
    sent = await legConn.writeLeg(p.helloResp)
  except CancelledError:
    sent = false
  if sent and not c.ended and not r.closing:
    await relayStreams(p.s, legConn, r.legLimit)
  else:
    await legConn.closeWait()
    await p.s.close()
  r.finishConn(p.id)

proc acceptLegs(r: Target) {.async: (raises: []).} =
  when defined(posix):
    let afd = AsyncFD(r.listenFd)
    if register2(afd).isErr:
      lost("cannot register local-leg listener fd 4")
    defer:
      discard unregister2(afd)
    let myUid = geteuid()
    while not r.closing:
      while not r.closing:
        let cfd = sockAccept(r.listenFd)
        if cfd < 0:
          if wouldBlock(cfd):
            break
          if r.closing:
            return
          break
        var uid, gid: uint32
        var pid: int32
        if peerCredRaw(cfd, addr uid, addr gid, addr pid) != 0 or uid != myUid:
          discard fdClose(cfd)
          continue
        let t = fromPipe2(AsyncFD(cfd))
        if t.isErr:
          discard fdClose(cfd)
          continue
        asyncSpawn r.serveLeg(t.get)
      if r.closing:
        return
      try:
        await waitReadable(afd)
      except CancelledError:
        return
  elif defined(windows):
    if not watchRegister(r.listenFd):
      lost("cannot register local-leg listener socket")
    defer:
      watchUnregister(r.listenFd)
    while not r.closing:
      while not r.closing:
        let cfd = sockAccept(r.listenFd)
        if cfd < 0:
          if wouldBlock(cfd):
            break
          if r.closing:
            return
          break
        # [G330] No identity is read from the connection: the endpoint's DACL lets
        # this user alone connect, and the ticket decides (`serveLeg`).
        var peerPid: uint32 = 0
        if winPeerPid(cfd, addr peerPid) != 0 or peerPid == 0:
          discard fdClose(cfd)
          continue
        let t = adoptWinSocket(cfd)
        if t.isErr:
          discard fdClose(cfd)
          continue
        asyncSpawn r.serveLeg(t.get)
      if r.closing:
        return
      try:
        await waitWinAccept(r.listenFd)
      except CancelledError:
        return

proc relayOut(s: TlsStream, frame: seq[byte]) {.async: (raises: []).} =
  try:
    if (await s.writeFrame(frame)).isErr:
      await s.close()
  except CancelledError:
    discard

proc initTarget(r: Target, m: LcnRchTargetInit) =
  let cfg = configOf(m.limits).valueOr:
    lost("target_init: " & error)
  let ctx = newTlsContext(tlsClient, m.certificate).valueOr:
    lost("target_init: " & error)
  adoptListener(r.listenFd).isOkOr:
    lost("target_init: " & error.msg)
  var sign: Signer
  when TestKey:
    if r.key != nil:
      sign = keySigner(r.key, tlsClient)
  if sign == nil:
    sign = r.client.signer
  r.runtime = m.runtime
  r.cfg = cfg
  r.ctx = ctx
  r.signer = sign
  r.legLimit = cfg.peerFrameLimit
  r.closeWaitMs = cfg.closeWaitMs
  r.streams = newStreamRegistry()
  r.acceptTask = r.acceptLegs()
  r.send(toMessage(LcnRchTargetReady()))
  r.phase = phServing

proc stop(r: Target) {.async: (raises: []).} =
  r.closing = true
  if r.acceptTask != nil and not r.acceptTask.finished:
    try:
      await r.acceptTask.cancelAndWait()
    except CancelledError:
      discard
  if r.listenFd >= 0:
    discard fdClose(r.listenFd)
    r.listenFd = -1
  var pendingKeys: seq[Digest]
  for k in r.pending.keys:
    pendingKeys.add(k)
  for k in pendingKeys:
    let p = r.pending.getOrDefault(k)
    r.pending.del(k)
    if p != nil:
      if p.timer != nil:
        clearTimer(p.timer)
        p.timer = nil
      wipe(p.channelBinding)
      await p.s.close()
  var conns: seq[Conn]
  for c in r.conns.values:
    conns.add(c)
  r.conns.clear()
  for c in conns:
    c.ended = true
    wipe(c.channelBinding)
    if c.legConn != nil:
      await c.legConn.closeWait()
    if c.s != nil:
      await c.s.close()
  if r.streams != nil:
    await r.streams.closeAll()
  if r.foldTimer != nil:
    clearTimer(r.foldTimer)
    r.foldTimer = nil
  r.sendReports(r.fold.flush())
  if r.lastWrite != nil and not r.lastWrite.finished:
    try:
      discard await r.lastWrite.withTimeout(milliseconds(r.closeWaitMs))
    except CancelledError:
      discard

proc handle(r: Target, m: LcnRchMessage): bool =
  type K = LcnRchMessageKind
  case r.phase
  of phSnapshot:
    if m.kind != K.lcn_Rch_snapshot:
      lost("the first control message is not the snapshot")
    r.trust = snapshotOf(m.arm_lcn_Rch_snapshot).valueOr:
      lost("the snapshot does not check: " & error)
    r.phase = phInit
  of phInit:
    case m.kind
    of K.lcn_Rch_test_key:
      when TestKey:
        r.key = fromPkcs8(m.arm_lcn_Rch_test_key.pkcs8).valueOr:
          lost("the test key does not load: " & error)
      else:
        lost("a test key reached a build without test signing")
    of K.lcn_Rch_target_init:
      r.initTarget(m.arm_lcn_Rch_target_init)
    else:
      lost("a control message before target_init that is not test_key")
  of phServing:
    case m.kind
    of K.lcn_Rch_signed, K.lcn_Rch_sign_refused:
      if not r.client.deliver(m.answerId, m.answerOf):
        lost("logosd answered a sign request this process never sent")
    of K.lcn_Rch_open_rc:
      asyncSpawn r.openRc(m.arm_lcn_Rch_open_rc)
    of K.lcn_Rch_open_session:
      asyncSpawn r.openSession(m.arm_lcn_Rch_open_session)
    of K.lcn_Rch_rc_out:
      let a = m.arm_lcn_Rch_rc_out
      let c = r.conns.getOrDefault(a.id)
      if c != nil and not c.isSession and c.s != nil and not c.s.isClosed:
        asyncSpawn relayOut(c.s, a.frame)
    of K.lcn_Rch_close_conn:
      let id = m.arm_lcn_Rch_close_conn.id
      let c = r.conns.getOrDefault(id)
      if c != nil:
        c.ended = true
        if c.pendingDigest.isSome:
          let d = c.pendingDigest.get
          if d in r.pending:
            let p = r.pending.getOrDefault(d)
            if p != nil:
              if p.timer != nil:
                clearTimer(p.timer)
                p.timer = nil
              wipe(p.channelBinding)
            r.pending.del(d)
          c.pendingDigest = Opt.none(Digest)
        if c.legConn != nil:
          asyncSpawn c.legConn.closeWait()
        if c.s != nil:
          asyncSpawn c.s.close()
    of K.lcn_Rch_stop:
      return true
    else:
      lost("an unexpected control message")
  false

proc run(r: Target) {.async: (raises: []).} =
  var buf = newSeq[byte](64 * 1024)
  while true:
    var n = 0
    try:
      n = await r.ctl.readOnce(addr buf[0], buf.len)
    except CancelledError, TransportError:
      lost("the control channel failed")
    if n == 0:
      lost("")
    let frames = r.reader.feed(buf.toOpenArray(0, n - 1)).valueOr:
      lost("a control frame over the channel's limit")
    for body in frames:
      let m = carrier.decodeMessage(body).valueOr:
        lost("a control frame that is not a channel message: " & error)
      if r.handle(m):
        await r.stop()
        return

proc runTarget*() {.noreturn.} =
  when defined(posix):
    discard posix.signal(posix.SIGPIPE, posix.SIG_IGN)
    let args = commandLineParams()
    if args.len == 0 or args[0] != RoleTarget:
      ended("usage: logos_remote target --parent=<pid> (started by logosd)", ExitUsage)
    let parent = parentArg(args).valueOr:
      ended("no --parent=<pid> argument", ExitUsage)
    let w = watchParent(parent).valueOr:
      ended(error, ExitLost)
    for fd in [ControlFd, ListenFd, LockFd]:
      if posix.fcntl(fd, posix.F_GETFD) < 0:
        ended("no descriptor " & $fd & ": not started by logosd", ExitUsage)
      discard posix.fcntl(fd, posix.F_SETFD, posix.FD_CLOEXEC)
    writePid(LockFd)
    try:
      createThread(targetWatcher, watcherMain, w)
    except ResourceExhaustedError:
      ended("cannot start the watcher thread", ExitLost)
    let fl = posix.fcntl(ControlFd, posix.F_GETFL)
    if fl < 0 or posix.fcntl(ControlFd, posix.F_SETFL, fl or posix.O_NONBLOCK) < 0:
      ended("the control channel cannot be used", ExitLost)
    let ctl = fromPipe2(AsyncFD(ControlFd)).valueOr:
      ended("the control channel cannot be used", ExitLost)
    let listenFd = ListenFd
  elif defined(windows):
    if not unixStreamSupported():
      ended("the remote profiles require a G333-qualified Windows build", ExitUsage)
    # [G745] As a Module Host: no access control of G332 may be bypassed here.
    disableBackupPrivileges().isOkOr:
      ended(error, ExitLost)
    ignoreConsoleSignals().isOkOr:
      ended(error, ExitLost)
    let args = commandLineParams()
    if args.len == 0 or args[0] != RoleTarget:
      ended(
        "usage: logos_remote target --parent=<pid> --parent-handle=<h> --ctl=<fd> --listen=<fd> --lock=<h>",
        ExitUsage,
      )
    let parent = parentArg(args).valueOr:
      ended("no --parent=<pid> argument", ExitUsage)
    let parentH = parseUintFlag(args, "--parent-handle=").valueOr:
      ended("no --parent-handle=<h> argument", ExitUsage)
    let ctlU = parseUintFlag(args, "--ctl=").valueOr:
      ended("no --ctl=<fd> argument", ExitUsage)
    let listenU = parseUintFlag(args, "--listen=").valueOr:
      ended("no --listen=<fd> argument", ExitUsage)
    let lockH = parseUintFlag(args, "--lock=").valueOr:
      ended("no --lock=<h> argument", ExitUsage)
    let ctlFd = cint(ctlU)
    let listenFd = cint(listenU)
    discard winSetInherit(parentH, 0)
    discard winSetInherit(ctlU, 0)
    discard winSetInherit(listenU, 0)
    discard winSetInherit(lockH, 0)
    if winGetProcessId(Handle(parentH)) != DWORD(parent):
      ended("parent handle does not match --parent pid", ExitLost)
    var pcode: uint32 = 0
    if winWaitProcess(parentH, 0'u32, addr pcode) == 0:
      ended("parent already exited", ExitLost)
    writePidWin(lockH)
    try:
      createThread(targetWinWatcher, winWatcherMain, parentH)
    except ResourceExhaustedError:
      ended("cannot start the watcher thread", ExitLost)
    let ctl = adoptWinSocket(ctlFd).valueOr:
      ended("the control channel cannot be used: " & error, ExitLost)
  else:
    ended("not supported on this platform", ExitUsage)
  let r =
    Target(ctl: ctl, listenFd: listenFd, reader: newRchReader(), phase: phSnapshot)
  r.client = newSignClient(
    tlsClient,
    proc(id: uint64, alg: uint16, input: seq[byte]): bool {.gcsafe, raises: [].} =
      r.send(signRequest(id, alg, input))
      true,
  )
  waitFor r.run()
  quit(0)

{.pop.}
