## TRANSPORT §8.2, §8.2.1; DECISIONS G329: platform readiness backend for the
## transport I/O thread.
##
## - POSIX: delegates directly to chronos `selectors2` (`register2`, `addReader2`,
##   `addWriter2`, `unregister2`, `close2`), preserving existing behaviour.
## - Windows (G329 variant (c), no chronos fork): per-socket auto-reset Event
##   associated via `WSAEventSelect` and waited on chronos 4.4.1's
##   `registerWaitable(..., WT_EXECUTEINWAITTHREAD, InfiniteDuration, ...)`.
##   Handles all five Windows readiness invariants:
##     1. Every accepted socket gets its own `WSAEventSelect` before first read.
##     2. Edge-triggered `FD_WRITE`: `watchAddWriter` schedules `callSoon` while
##        not send-blocked; `watchNoteWriteBlocked` arms waiting for `FD_WRITE`.
##     3. Edge-triggered `FD_READ` after `unhold()`: `watchAddReader` checks
##        pending events, `FD_CLOSE`, and `FIONREAD` and schedules `callSoon`.
##     4. Non-blocking `connect()`: `watchAddConnect` selects `FD_CONNECT` and
##        captures `iErrorCode[FD_CONNECT_BIT]`.
##     5. Close order: `WSAEventSelect(s, 0, 0)` -> `closeWaitable(wh)` ->
##        `CloseHandle(ev)` before `closesocket(s)`.

{.push raises: [], gcsafe.}

import ./sock

type WatchCallback* = proc(arg: pointer) {.gcsafe, raises: [].}

when defined(posix):
  import chronos/[asyncloop, selectors2]

  proc watchRegister*(fd: cint): bool =
    register2(AsyncFD(fd)).isOk

  proc watchUnregister*(fd: cint) =
    discard unregister2(AsyncFD(fd))

  proc watchAddAccept*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    addReader2(AsyncFD(fd), cb, arg).isOk

  proc watchRemoveAccept*(fd: cint) =
    discard removeReader2(AsyncFD(fd))

  proc watchAddConnect*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    addWriter2(AsyncFD(fd), cb, arg).isOk

  proc watchRemoveConnect*(fd: cint) =
    discard removeWriter2(AsyncFD(fd))

  proc watchConnectError*(fd: cint): cint =
    connectResult(fd)

  proc watchAddReader*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    addReader2(AsyncFD(fd), cb, arg).isOk

  proc watchRemoveReader*(fd: cint) =
    discard removeReader2(AsyncFD(fd))

  proc watchAddWriter*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    addWriter2(AsyncFD(fd), cb, arg).isOk

  proc watchRemoveWriter*(fd: cint) =
    discard removeWriter2(AsyncFD(fd))

  proc watchNoteWriteBlocked*(fd: cint) =
    discard

  proc watchCloseDispatcher*() =
    discard getThreadDispatcher().getIoHandler().close2()

elif defined(windows):
  import std/[monotimes, os, tables, times]
  import chronos/[asyncloop, osdefs]

  const
    FdRead = 1'i32
    FdWrite = 2'i32
    FdAccept = 8'i32
    FdConnect = 16'i32
    FdClose = 32'i32
    DataMask = FdRead or FdWrite or FdClose
    RetireHoldMs = 2_000
      ## Chronos `closeWaitable` uses non-blocking `UnregisterWait`, so a
      ## `waitableCallback` or queued IOCP packet may still reference
      ## `WaitableHandle`'s `RefCustomOverlapped` briefly after `closeWaitable`.
      ## Keeping retired handles rooted past this window prevents ORC
      ## use-after-free in `asyncengine.poll`.

  type
    WinWatch = ref object
      id: uint64
      fd: cint
      ev: uint
      wh: WaitableHandle
      mask: cint
      closed: bool
      acceptCb, connectCb, readCb, writeCb: WatchCallback
      acceptArg, connectArg, readArg, writeArg: pointer
      acceptQueued, readQueued, writeQueued: bool
      readPending: bool
      acceptPending: bool ## an FD_ACCEPT came while no callback was registered
      closeSeen: bool
      writeBlocked: bool
      connectSeen: bool
      connectErr: cint

    RetiredWatch = object
      wh: WaitableHandle
      ev: uint
      retiredAt: MonoTime

  var
    nextWatchId {.threadvar.}: uint64
    byFd {.threadvar.}: Table[cint, WinWatch]
    byId {.threadvar.}: Table[uint64, WinWatch]
    byWait {.threadvar.}: Table[pointer, WinWatch]
    retired {.threadvar.}: seq[RetiredWatch]

  proc sweepRetired(force = false) =
    if retired.len == 0:
      return
    if force:
      for r in retired:
        if r.ev != 0:
          discard winCloseHandle(r.ev)
      retired.setLen(0)
      return
    let cutoff = getMonoTime() - initDuration(milliseconds = RetireHoldMs)
    var keep: seq[RetiredWatch]
    for r in retired:
      if r.retiredAt <= cutoff:
        if r.ev != 0:
          discard winCloseHandle(r.ev)
      else:
        keep.add(r)
    retired = keep

  proc mapWsaConnectErr(wsaErr: cint): cint =
    case wsaErr
    of 0:
      0'i32
    of 10013: # WSAEACCES
      -13'i32
    of 10055: # WSAENOBUFS
      -EAGAIN
    of 10061: # WSAECONNREFUSED
      -107'i32
    else:
      -5'i32

  proc ensureMask(w: WinWatch, mask: cint): bool =
    if w.mask == mask:
      return true
    if winEventSelect(w.fd, w.ev, mask) < 0:
      return false
    w.mask = mask
    true

  proc onDeferredAccept(arg: pointer) {.gcsafe, raises: [].} =
    let w = byId.getOrDefault(cast[uint64](arg))
    if w.isNil or w.closed:
      return
    w.acceptQueued = false
    if not w.acceptCb.isNil:
      w.acceptPending = false
      w.acceptCb(w.acceptArg)

  proc onDeferredRead(arg: pointer) {.gcsafe, raises: [].} =
    let w = byId.getOrDefault(cast[uint64](arg))
    if w.isNil or w.closed:
      return
    w.readQueued = false
    w.readPending = false
    if not w.readCb.isNil:
      w.readCb(w.readArg)

  proc onDeferredWrite(arg: pointer) {.gcsafe, raises: [].} =
    let w = byId.getOrDefault(cast[uint64](arg))
    if w.isNil or w.closed:
      return
    w.writeQueued = false
    if not w.writeBlocked and not w.writeCb.isNil:
      w.writeCb(w.writeArg)

  proc onWinWait(arg: pointer) {.gcsafe, raises: [].} =
    let op = cast[PtrCustomOverlapped](arg)
    let w = byWait.getOrDefault(op.data.udata)
    if w.isNil or w.closed:
      return
    var errConnect, errRead, errWrite, errClose, errAccept: cint
    let bits = winEnumEvents(
      w.fd,
      w.ev,
      addr errConnect,
      addr errRead,
      addr errWrite,
      addr errClose,
      addr errAccept,
    )
    if bits < 0:
      return
    if (bits and FdConnect) != 0:
      w.connectSeen = true
      w.connectErr = mapWsaConnectErr(errConnect)
      if not w.connectCb.isNil:
        let cb = w.connectCb
        let cbArg = w.connectArg
        cb(cbArg)
        if w.closed:
          return
    if (bits and FdAccept) != 0:
      if not w.acceptCb.isNil:
        w.acceptPending = false
        w.acceptCb(w.acceptArg)
        if w.closed:
          return
      else:
        w.acceptPending = true
    if (bits and FdClose) != 0:
      w.closeSeen = true
    if (bits and (FdRead or FdClose)) != 0:
      if not w.readCb.isNil:
        w.readPending = false
        w.readCb(w.readArg)
        if w.closed:
          return
      elif (bits and FdRead) != 0:
        w.readPending = true
    if (bits and (FdWrite or FdClose)) != 0:
      w.writeBlocked = false
      if not w.writeCb.isNil:
        w.writeCb(w.writeArg)
        if w.closed:
          return

  proc watchRegister*(fd: cint): bool =
    sweepRetired()
    if fd in byFd:
      return true
    let ev = winCreateEvent()
    if ev == 0:
      return false
    # Detach any inherited listener event association immediately (G329 Q11).
    if winEventSelect(fd, 0, 0) < 0:
      discard winCloseHandle(ev)
      return false
    let whRes = registerWaitable(
      HANDLE(ev), ULONG(WT_EXECUTEINWAITTHREAD), InfiniteDuration, onWinWait, nil
    )
    if whRes.isErr:
      discard winCloseHandle(ev)
      return false
    inc nextWatchId
    let w = WinWatch(id: nextWatchId, fd: fd, ev: ev, wh: whRes.get(), mask: 0)
    byFd[fd] = w
    byId[w.id] = w
    byWait[cast[pointer](w.wh)] = w
    true

  proc detachWatch(w: WinWatch) =
    if w.closed:
      return
    w.closed = true
    w.acceptCb = nil
    w.connectCb = nil
    w.readCb = nil
    w.writeCb = nil
    byFd.del(w.fd)
    byId.del(w.id)
    if w.wh != nil:
      byWait.del(cast[pointer](w.wh))
    # Required G329 close order before closesocket():
    # WSAEventSelect(s, NULL, 0) -> closeWaitable(wh) -> defer WaitableHandle/Event free
    discard winEventSelect(w.fd, 0, 0)
    if w.wh != nil:
      discard closeWaitable(w.wh)
      retired.add(RetiredWatch(wh: w.wh, ev: w.ev, retiredAt: getMonoTime()))
      w.wh = nil
      w.ev = 0
    elif w.ev != 0:
      discard winCloseHandle(w.ev)
      w.ev = 0

  proc watchUnregister*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      detachWatch(w)
    sweepRetired()

  proc watchAddAccept*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    let w = byFd.getOrDefault(fd)
    if w.isNil or w.closed:
      return false
    w.acceptCb = cb
    w.acceptArg = arg
    let selected = w.mask == FdAccept
    if not ensureMask(w, FdAccept):
      return false
    # [G741] The callback is called without an event only for the connections
    # no event will name: those that came before FD_ACCEPT was selected, and
    # one whose event found no callback. `accept` records FD_ACCEPT again for
    # every other one. A call on each registration would make a caller that
    # registers again after each drained `accept` spin.
    if (not selected or w.acceptPending) and not w.acceptQueued:
      w.acceptQueued = true
      callSoon(onDeferredAccept, cast[pointer](w.id))
    true

  proc watchRemoveAccept*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      w.acceptCb = nil
      w.acceptArg = nil

  proc watchAddConnect*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    let w = byFd.getOrDefault(fd)
    if w.isNil or w.closed:
      return false
    w.connectCb = cb
    w.connectArg = arg
    w.connectSeen = false
    w.connectErr = 0
    ensureMask(w, FdConnect or FdClose)

  proc watchRemoveConnect*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      w.connectCb = nil
      w.connectArg = nil

  proc watchConnectError*(fd: cint): cint =
    let w = byFd.getOrDefault(fd)
    if not w.isNil and w.connectSeen:
      return w.connectErr
    connectResult(fd)

  proc watchAddReader*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    let w = byFd.getOrDefault(fd)
    if w.isNil or w.closed:
      return false
    w.readCb = cb
    w.readArg = arg
    if not ensureMask(w, DataMask):
      return false
    var avail: uint32 = 0
    let hasBytes = winFionread(w.fd, addr avail) == 0 and avail > 0'u32
    if (w.readPending or w.closeSeen or hasBytes) and not w.readQueued:
      w.readQueued = true
      callSoon(onDeferredRead, cast[pointer](w.id))
    true

  proc watchRemoveReader*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      w.readCb = nil
      w.readArg = nil

  proc watchAddWriter*(fd: cint, cb: WatchCallback, arg: pointer): bool =
    let w = byFd.getOrDefault(fd)
    if w.isNil or w.closed:
      return false
    w.writeCb = cb
    w.writeArg = arg
    if not ensureMask(w, DataMask):
      return false
    if not w.writeBlocked and not w.writeQueued:
      w.writeQueued = true
      callSoon(onDeferredWrite, cast[pointer](w.id))
    true

  proc watchRemoveWriter*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      w.writeCb = nil
      w.writeArg = nil

  proc watchNoteWriteBlocked*(fd: cint) =
    let w = byFd.getOrDefault(fd)
    if not w.isNil:
      w.writeBlocked = true

  proc watchCloseDispatcher*() =
    var leftover: seq[WinWatch]
    for w in byFd.values:
      leftover.add(w)
    for w in leftover:
      detachWatch(w)
    byFd.clear()
    byId.clear()
    byWait.clear()
    if retired.len > 0:
      # Wait briefly for any in-flight UnregisterWait threadpool callback to
      # finish posting before releasing WaitableHandles and event handles.
      sleep(20)
      sweepRetired(force = true)
