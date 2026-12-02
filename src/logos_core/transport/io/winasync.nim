## Windows async socket stream over `watch.nim` (G329: `WSAEventSelect` +
## chronos `registerWaitable`), used by TLS `serveAdopted` (adopted TCP sockets)
## and `logos_remote` (AF_UNIX control channel and local legs).
##
## Runs strictly on one chronos event-loop thread; preserves G329's close order
## (`watchUnregister` before `fdClose`) and edge-triggered write/read handling.

{.push raises: [].}

when defined(windows):
  import std/deques
  import chronos
  import results
  import ./[sock, watch]

  type
    WriteItem = object
      data: seq[byte]
      off: int
      fut: Future[int].Raising([TransportError, CancelledError])

    WinSocketStream* = ref object
      fd*: cint
      closed: bool
      eof: bool
      readFut: Future[int].Raising([TransportError, CancelledError])
      readPtr: pointer
      readLen: int
      writeQueue: Deque[WriteItem]
      watchingWrite: bool

  proc onReadReady(arg: pointer) {.gcsafe, raises: [].}
  proc onWriteReady(arg: pointer) {.gcsafe, raises: [].}

  proc adoptWinSocket*(fd: cint): Result[WinSocketStream, string] =
    ## Wraps a connected non-blocking Windows socket (`SOCKET` cast to `cint`)
    ## in a `WinSocketStream` registered with `watch.nim`.
    if fd < 0:
      return err("invalid socket descriptor")
    if not watchRegister(fd):
      return err("cannot register Windows socket watcher")
    let s = WinSocketStream(fd: fd, writeQueue: initDeque[WriteItem]())
    GC_ref(s)
    ok(s)

  proc onReadReady(arg: pointer) {.gcsafe, raises: [].} =
    let s = cast[WinSocketStream](arg)
    if s.isNil or s.closed or s.readFut.isNil:
      if not s.isNil and s.fd >= 0:
        watchRemoveReader(s.fd)
      return
    let r = sockRecv(s.fd, s.readPtr, csize_t(s.readLen))
    if r < 0 and wouldBlock(r):
      return
    let f = s.readFut
    s.readFut = nil
    s.readPtr = nil
    s.readLen = 0
    watchRemoveReader(s.fd)
    if r > 0:
      if not f.finished:
        f.complete(int(r))
    elif r == 0 or -r == ECONNRESET:
      s.eof = true
      if not f.finished:
        f.complete(0)
    else:
      s.eof = true
      if not f.finished:
        f.fail(newException(TransportError, "read: " & errText(r)))

  proc readOnce*(
      s: WinSocketStream, pbytes: pointer, nbytes: int
  ): Future[int].Raising([TransportError, CancelledError]) =
    let f =
      Future[int].Raising([TransportError, CancelledError]).init("winasync.readOnce")
    if s.isNil or s.closed or s.eof or nbytes <= 0:
      f.complete(0)
      return f
    let r = sockRecv(s.fd, pbytes, csize_t(nbytes))
    if r > 0:
      f.complete(int(r))
      return f
    if r == 0 or -r == ECONNRESET:
      s.eof = true
      f.complete(0)
      return f
    if not wouldBlock(r):
      s.eof = true
      f.fail(newException(TransportError, "read: " & errText(r)))
      return f
    s.readFut = f
    s.readPtr = pbytes
    s.readLen = nbytes
    f.cancelCallback = proc(udata: pointer) {.gcsafe, raises: [].} =
      if s.readFut == f:
        s.readFut = nil
        s.readPtr = nil
        s.readLen = 0
        if s.fd >= 0:
          watchRemoveReader(s.fd)
    if not watchAddReader(s.fd, onReadReady, cast[pointer](s)):
      s.readFut = nil
      s.readPtr = nil
      s.readLen = 0
      s.eof = true
      f.complete(0)
    f

  proc readExactly*(
      s: WinSocketStream, pbytes: pointer, nbytes: int
  ): Future[void] {.async: (raises: [TransportError, CancelledError]).} =
    var off = 0
    while off < nbytes:
      let dst = cast[pointer](cast[uint](pbytes) + uint(off))
      let n = await s.readOnce(dst, nbytes - off)
      if n == 0:
        raise newException(TransportIncompleteError, "unexpected EOF")
      off += n

  proc failWrites(s: WinSocketStream, err: ref TransportError) =
    if s.watchingWrite and s.fd >= 0:
      s.watchingWrite = false
      watchRemoveWriter(s.fd)
    while s.writeQueue.len > 0:
      let it = s.writeQueue.popFirst()
      if not it.fut.finished:
        it.fut.fail(err)

  proc pumpWrites(s: WinSocketStream) =
    while s.writeQueue.len > 0 and not s.closed:
      let it = addr s.writeQueue[0]
      while it[].off < it[].data.len:
        let r = sockSend(
          s.fd, unsafeAddr it[].data[it[].off], csize_t(it[].data.len - it[].off)
        )
        if r > 0:
          it[].off += int(r)
        elif r < 0 and wouldBlock(r):
          watchNoteWriteBlocked(s.fd)
          if not s.watchingWrite:
            s.watchingWrite = true
            if not watchAddWriter(s.fd, onWriteReady, cast[pointer](s)):
              s.watchingWrite = false
              s.failWrites(newException(TransportError, "cannot watch socket writer"))
          return
        else:
          s.failWrites(newException(TransportError, "write: " & errText(r)))
          return
      let done = s.writeQueue.popFirst()
      if not done.fut.finished:
        done.fut.complete(done.data.len)
    if s.writeQueue.len == 0 and s.watchingWrite and s.fd >= 0:
      s.watchingWrite = false
      watchRemoveWriter(s.fd)

  proc onWriteReady(arg: pointer) {.gcsafe, raises: [].} =
    let s = cast[WinSocketStream](arg)
    if s.isNil or s.closed:
      return
    s.pumpWrites()

  proc write*(
      s: WinSocketStream, data: seq[byte]
  ): Future[int].Raising([TransportError, CancelledError]) =
    let f = Future[int].Raising([TransportError, CancelledError]).init("winasync.write")
    if s.isNil or s.closed:
      f.fail(newException(TransportUseClosedError, "closed"))
      return f
    if data.len == 0:
      f.complete(0)
      return f
    s.writeQueue.addLast(WriteItem(data: data, off: 0, fut: f))
    if s.writeQueue.len == 1:
      s.pumpWrites()
    f

  proc closeWait*(s: WinSocketStream): Future[void] {.async: (raises: []).} =
    if s.isNil or s.closed:
      return
    s.closed = true
    if s.fd >= 0:
      watchUnregister(s.fd)
      discard fdClose(s.fd)
      s.fd = -1
    s.watchingWrite = false
    if not s.readFut.isNil:
      let f = s.readFut
      s.readFut = nil
      s.readPtr = nil
      s.readLen = 0
      if not f.finished:
        f.complete(0)
    s.failWrites(newException(TransportUseClosedError, "closed"))
    GC_unref(s)

{.pop.}
