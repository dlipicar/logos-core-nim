## TRANSPORT §8.2, §8.2.1, §9.1; RUNTIME l.284-297, §6.2; G58, G332, G333:
## the endpoints of `logos.local.unix-stream`.
##
## `createEndpoint` makes `<base>/<8 hex>/logos_<module>.sock`, the module's name
## cut when the path would not fit `sun_path` (G58 amended 2026-11-21; the
## spelling is not an interoperability identifier, TRANSPORT l.1356-1358):
## - POSIX: a fresh directory, mode 0700 and owned by the effective uid whatever
##   the umask; a socket bound there without ever following, removing or
##   replacing an existing object; mode 0600; listening before any handoff.
## - Windows (G332, G333): only on G333-qualified builds; base volume must have
##   persistent ACLs and reparse points and not be on a network redirector;
##   ancestors must have no reparse points or permissive ACEs; per-instance
##   directory and socket get explicit user ownership and protected non-null
##   DACLs (`D:P(A;OICI;FA;;;<sid>)` / `D:P(A;;FA;;;<sid>)`); validation checks
##   `IO_REPARSE_TAG_AF_UNIX` (`0x80000023`), 128-bit `FileIdInfo`, owner,
##   protected DACL, normalized `GetFinalPathNameByHandleW`, and ancestors.
##
## `adoptListener` is the serving side's only entry: a Module Host serves the
## descriptor it was given and has no bind path (TRN-0184, TRN-0359).

{.push raises: [], gcsafe.}

from std/strutils import repeat
import results
import logos_sdk_common/base/hex
from logos_sdk_common/iface/names import checkModuleName
import ../ticket
import ./sock

export results

type
  EndpointErrorKind* = enum
    eeBase ## the base directory is unsafe or missing
    eeTooLong ## not even the shortest socket name fits `sun_path` (G58)
    eeExists ## an object already exists at the path; it is left untouched
    eeCreate ## a system call failed
    eeInvalid ## validation failed: the endpoint is not the one created
    eeReplaced ## removal left an object that is no longer the endpoint's
    eeUnsupported ## no unix-stream profile on this platform/build (§8.2.1)

  EndpointError* = object
    kind*: EndpointErrorKind
    msg*: string ## paths and errno text only; never a ticket

  EndpointDir* = object ## A fresh per-instance directory.
    base*, path*, name*: string ## `name` is the 8-hex component
    baseFd*, fd*: cint
    dev*, ino*: uint64
    when defined(windows):
      volSerial*: uint64
      fileId*: array[16, byte]
      finalPath*: string

  Endpoint* = object
    dir*: EndpointDir
    path*: string ## the socket path the descriptor carries
    sockName*: string ## `logos_<module>.sock`, fitted (`fittedSocketName`)
    listener*: cint ## the Runtime's own copy, kept until removal
    dev*, ino*: uint64 ## the socket object's identity (POSIX)
    when defined(windows):
      volSerial*: uint64
      fileId*: array[16, byte]
      finalPath*: string

const
  DirMode = 0o700'u32
  SockMode = 0o600'u32
  SockPrefix* = "logos_"
  SockSuffix* = ".sock"
  DirNameBytes = 4 ## the random bytes a per-instance directory is named by
  DirNameLen* = 2 * DirNameBytes ## its name's length, `<8 hex>`
  DirSep = when defined(windows): "\\" else: "/"

func fail(k: EndpointErrorKind, msg: string): EndpointError =
  EndpointError(kind: k, msg: msg)

func socketName*(moduleName: string): string =
  ## [G58] The socket's file name for a flat runtime module name, before
  ## `fittedSocketName` cuts it.
  SockPrefix & moduleName & SockSuffix

func nameRoom(dirPathLen, max: int): int =
  ## [G58 amended 2026-11-21; IMPL] The bytes `<dir>/logos_<name>.sock` and
  ## its NUL leave for `<name>` in `max`, for a directory path of that length;
  ## negative when not even `logos_.sock` fits.
  max - 1 - dirPathLen - 1 - SockPrefix.len - SockSuffix.len

func baseRoom*(base: string, max: int): int =
  ## [G58 amended 2026-11-21; IMPL] `nameRoom` for every endpoint under `base`,
  ## whose per-instance directory adds `/<8 hex>`: the same for all of them.
  nameRoom(base.len + 1 + DirNameLen, max)

func shortestSocketPath*(base: string): string =
  ## [G58 amended 2026-11-21; IMPL] The shortest path an endpoint under `base`
  ## can have, `<base>/<8 hex>/logos_.sock`, for messages: a base whose
  ## `baseRoom` is negative can place no endpoint.
  base & DirSep & repeat('0', DirNameLen) & DirSep & socketName("")

func fittedSocketName*(dirPath, moduleName: string, max: int): Opt[string] =
  ## [G58 amended 2026-11-21; SPEC RUNTIME l.296-297, TRANSPORT l.1356-1358;
  ## IMPL] The socket's name in the per-instance directory `dirPath`:
  ## `logos_<module>.sock` when the path and its NUL fit `max` bytes, otherwise
  ## `logos_<p>.sock` with `p` the longest prefix of the name that fits. The
  ## name is one `bindEndpoint` accepted (`[a-z][a-z0-9_]*`, RUNTIME l.284), so
  ## a cut never splits a character. The directory holds this one socket, so a
  ## prefix names nothing else, and the path, not the name, is what tickets
  ## carry. None when not even `logos_.sock` fits.
  let room = nameRoom(dirPath.len, max)
  if room < 0:
    return Opt.none(string)
  Opt.some(socketName(moduleName[0 ..< min(room, moduleName.len)]))

when defined(posix):
  proc stat(fd: cint): Result[StatInfo, cint] =
    var st: StatInfo
    let r = fstatFd(fd, addr st)
    if r < 0:
      return err(r)
    ok(st)

  proc lstat(path: string): Result[StatInfo, cint] =
    var st: StatInfo
    let r = lstatPath(cstring(path), addr st)
    if r < 0:
      return err(r)
    ok(st)

  proc statAt(dfd: cint, name: string): Result[StatInfo, cint] =
    var st: StatInfo
    let r = fstatAt(dfd, cstring(name), addr st)
    if r < 0:
      return err(r)
    ok(st)

  proc checkBase(base: string): Result[void, EndpointError] =
    ## [IMPL] The base is a real directory (not a symbolic link) that only this
    ## uid can write to, or root's sticky directory such as `/tmp`, and it
    ## leaves `sun_path` room for the shortest endpoint (G58 amended).
    if baseRoom(base, int(sunPathMax())) < 0:
      return err(
        fail(
          eeTooLong,
          shortestSocketPath(base) & " does not fit sun_path (" & $(sunPathMax() - 1) &
            " bytes): the base leaves no room for an endpoint",
        )
      )
    let st = lstat(base).valueOr:
      return err(fail(eeBase, base & ": " & errText(error)))
    if not st.isDir:
      return err(fail(eeBase, base & " is not a directory (or is a symbolic link)"))
    let euid = geteuid()
    let ownSafe = st.uid == euid and (st.perm and 0o022'u32) == 0
    let rootSticky = st.uid == 0 and (st.perm and 0o1000'u32) != 0
    if not (ownSafe or rootSticky):
      return err(
        fail(
          eeBase,
          base & " is writable by others and is not a root-owned sticky directory",
        )
      )
    ok()

elif defined(windows):
  proc finalPathOf(path: string): Result[string, cint] =
    var buf: array[2048, char]
    let n = winFinalPathRaw(cstring(path), addr buf[0], cint(buf.len))
    if n < 0:
      return err(n)
    var s = newString(n)
    for i in 0 ..< n:
      s[i] = buf[i]
    ok(s)

  proc checkBaseWin(base: string): Result[void, EndpointError] =
    ## [SPEC TRANSPORT §8.2.1; DECISIONS G332, G333] Base directory checks on
    ## Windows: qualified build, `sun_path` room, local volume with persistent
    ## ACLs and reparse points (no network redirector), real directory (not a
    ## junction/symlink), and Q10 ancestor walk.
    if not unixStreamSupported():
      return err(
        fail(
          eeUnsupported,
          "unix-stream endpoints are not supported on this Windows build (§8.2.1)",
        )
      )
    if baseRoom(base, int(sunPathMax())) < 0:
      return err(
        fail(
          eeTooLong,
          shortestSocketPath(base) & " does not fit sun_path (" & $(sunPathMax() - 1) &
            " bytes): the base leaves no room for an endpoint",
        )
      )
    var info: WinFileInfo
    let ir = winFileInfo(cstring(base), addr info)
    if ir < 0:
      return err(fail(eeBase, base & ": " & errText(ir)))
    if info.is_dir == 0 or info.is_reparse != 0:
      return err(
        fail(eeBase, base & " is not a directory (or is a reparse point / junction)")
      )
    var errBuf: array[512, char]
    if winCheckVolume(cstring(base), addr errBuf[0], cint(errBuf.len)) < 0:
      return err(fail(eeBase, base & ": " & $cast[cstring](addr errBuf[0])))
    if winCheckAncestors(cstring(base), 1, addr errBuf[0], cint(errBuf.len)) < 0:
      return err(fail(eeBase, $cast[cstring](addr errBuf[0])))
    ok()

proc protectEndpointBase*(base: string): Result[void, EndpointError] =
  ## Sets owner-only protection on a newly created endpoint base directory:
  ## mode 0700 on POSIX; explicit user owner and protected `D:P(A;OICI;FA;;;<sid>)`
  ## DACL on Windows (G332).
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  when defined(posix):
    let fd = openDir(-1, cstring(base))
    if fd < 0:
      return err(fail(eeBase, base & ": " & errText(fd)))
    let r = fchmodFd(fd, cint(DirMode))
    discard fdClose(fd)
    if r < 0:
      return err(fail(eeBase, base & ": " & errText(r)))
    ok()
  elif defined(windows):
    var errBuf: array[512, char]
    if winProtectPath(cstring(base), 1, addr errBuf[0], cint(errBuf.len)) < 0:
      return err(fail(eeBase, base & ": " & $cast[cstring](addr errBuf[0])))
    ok()
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc checkEndpointBase*(base: string): Result[void, EndpointError] =
  ## [IMPL] The base check `makeEndpointDir` runs, for an owner that wants
  ## its configuration refused early (the Runtime at open, I90).
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  when defined(posix):
    checkBase(base)
  elif defined(windows):
    checkBaseWin(base)
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc makeEndpointDir*(base: string): Result[EndpointDir, EndpointError] =
  ## [SPEC TRANSPORT §8.2, §8.2.1; G58, G332] A new directory `<base>/<8 hex>`,
  ## protected and owned by the Runtime's user. Its name is random and never
  ## reused, so a directory a crash left behind is never adopted [IMPL].
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  when defined(posix):
    ?checkBase(base)
    let baseFd = openDir(-1, cstring(base))
    if baseFd < 0:
      return err(fail(eeBase, base & ": " & errText(baseFd)))
    var name = ""
    for attempt in 0 ..< 8:
      var r: array[DirNameBytes, byte]
      if not osRandom(r):
        discard fdClose(baseFd)
        return err(fail(eeCreate, "the random source failed"))
      let candidate = hex.toHex(r)
      let m = mkdirAt(baseFd, cstring(candidate), cint(DirMode))
      if m == 0:
        name = candidate
        break
      if -m != EEXIST:
        discard fdClose(baseFd)
        return err(fail(eeCreate, base & "/" & candidate & ": " & errText(m)))
    if name.len == 0:
      discard fdClose(baseFd)
      return err(fail(eeCreate, "eight random directory names already existed"))
    let path = base & "/" & name
    proc undo(dfd: cint) =
      if dfd >= 0:
        discard fdClose(dfd)
      discard unlinkAt(baseFd, cstring(name), 1)
      discard fdClose(baseFd)

    let fd = openDir(baseFd, cstring(name))
    if fd < 0:
      undo(-1)
      return err(fail(eeCreate, path & ": " & errText(fd)))
    # mkdir applied the umask; the mode is set explicitly [SPEC TRANSPORT §8.2].
    let c = fchmodFd(fd, cint(DirMode))
    if c < 0:
      undo(fd)
      return err(fail(eeCreate, path & ": " & errText(c)))
    let st = stat(fd).valueOr:
      undo(fd)
      return err(fail(eeCreate, path & ": " & errText(error)))
    if not st.isDir or st.uid != geteuid() or st.perm != DirMode:
      undo(fd)
      return err(fail(eeCreate, path & " is not a 0700 directory of this uid"))
    ok(
      EndpointDir(
        base: base,
        path: path,
        name: name,
        baseFd: baseFd,
        fd: fd,
        dev: st.dev,
        ino: st.ino,
      )
    )
  elif defined(windows):
    ?checkBaseWin(base)
    var name = ""
    var path = ""
    var errBuf: array[512, char]
    for attempt in 0 ..< 8:
      var r: array[DirNameBytes, byte]
      if not osRandom(r):
        return err(fail(eeCreate, "the random source failed"))
      let candidate = hex.toHex(r)
      let p = base & DirSep & candidate
      let m = winMkdirProtected(cstring(p), addr errBuf[0], cint(errBuf.len))
      if m == 0:
        name = candidate
        path = p
        break
      if -m != EEXIST:
        return err(fail(eeCreate, p & ": " & $cast[cstring](addr errBuf[0])))
    if name.len == 0:
      return err(fail(eeCreate, "eight random directory names already existed"))
    var st: WinFileInfo
    let ir = winFileInfo(cstring(path), addr st)
    if ir < 0 or st.is_dir == 0 or st.is_reparse != 0 or st.is_owner_self == 0 or
        st.dacl_protected_self_only == 0:
      discard winRemoveDir(cstring(path))
      return err(
        fail(
          eeCreate, path & " does not carry expected owner and protected self-only DACL"
        )
      )
    let fp = finalPathOf(path).valueOr:
      discard winRemoveDir(cstring(path))
      return err(fail(eeCreate, path & ": final path: " & errText(error)))
    ok(
      EndpointDir(
        base: base,
        path: path,
        name: name,
        baseFd: -1,
        fd: -1,
        volSerial: st.vol_serial,
        fileId: st.file_id,
        finalPath: fp,
      )
    )
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc closeDir*(d: EndpointDir) =
  ## Closes the directory's descriptors without removing anything.
  when defined(posix):
    if d.fd >= 0:
      discard fdClose(d.fd)
    if d.baseFd >= 0:
      discard fdClose(d.baseFd)
  else:
    discard

proc removeDir*(d: EndpointDir): Result[void, EndpointError] =
  ## Removes the directory if it is still the one made and is empty, then
  ## closes its descriptors.
  when defined(posix):
    var res: Result[void, EndpointError] = ok()
    let st = statAt(d.baseFd, d.name)
    if st.isOk and st.get.isDir and st.get.dev == d.dev and st.get.ino == d.ino:
      let r = unlinkAt(d.baseFd, cstring(d.name), 1)
      if r < 0:
        res = err(fail(eeReplaced, d.path & " was not removed: " & errText(r)))
    elif st.isOk:
      res = err(fail(eeReplaced, d.path & " is no longer the endpoint directory"))
    closeDir(d)
    res
  elif defined(windows):
    var st: WinFileInfo
    if winFileInfo(cstring(d.path), addr st) == 0:
      if st.is_dir != 0 and st.is_reparse == 0 and st.vol_serial == d.volSerial and
          st.file_id == d.fileId:
        let r = winRemoveDir(cstring(d.path))
        if r < 0:
          return err(fail(eeReplaced, d.path & " was not removed: " & errText(r)))
      else:
        return err(fail(eeReplaced, d.path & " is no longer the endpoint directory"))
    ok()
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc validateEndpoint*(ep: Endpoint): Result[void, EndpointError] {.gcsafe.}

proc bindEndpoint*(
    d: EndpointDir, moduleName: string, backlog = 128
): Result[Endpoint, EndpointError] =
  ## [SPEC TRANSPORT §8.2, §8.2.1] Binds and listens on `<dir>/logos_<module>.sock`,
  ## the module's name cut to fit `sun_path` (`fittedSocketName`; G58
  ## amended). The name must be a runtime module name (RUNTIME l.284), so a cut
  ## splits no character and no other name gets a socket. Any object already
  ## at the path, a symbolic link or junction included, makes `bind` fail; it is
  ## never followed, removed or replaced (`eeExists`).
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  checkModuleName(moduleName, system = true).isOkOr:
    return err(fail(eeCreate, "not a runtime module name: " & error))
  let name = fittedSocketName(d.path, moduleName, int(sunPathMax())).valueOr:
    return err(
      fail(
        eeTooLong,
        d.path & DirSep & socketName(moduleName) & " does not fit sun_path (" &
          $(sunPathMax() - 1) & " bytes), shortened or not",
      )
    )
  let path = d.path & DirSep & name
  when defined(posix):
    # Darwin's bind follows a dangling symbolic link and creates the socket at
    # its target; Linux refuses. So anything at the path, looked up without
    # following, is refused first. Only this uid can write in the fresh 0700
    # directory, and the check after bind catches a race [IMPL].
    if statAt(d.fd, name).isOk:
      return err(fail(eeExists, path & " already exists; it was left untouched"))
    let fd = unixSocket()
    if fd < 0:
      return err(fail(eeCreate, "socket: " & errText(fd)))
    let b = sockBind(fd, cstring(path))
    if b < 0:
      discard fdClose(fd)
      # Whatever errno the platform gives (EADDRINUSE; Darwin may give another
      # for a directory), an object at the path is a pre-existing path.
      if -b == EADDRINUSE or -b == EEXIST or statAt(d.fd, name).isOk:
        return err(fail(eeExists, path & " already exists; it was left untouched"))
      return err(fail(eeCreate, path & ": bind: " & errText(b)))
    proc undo() =
      let st = statAt(d.fd, name)
      if st.isOk and st.get.isSocket and st.get.uid == geteuid():
        discard unlinkAt(d.fd, cstring(name), 0)
      discard fdClose(fd)

    let st = statAt(d.fd, name).valueOr:
      undo()
      return err(fail(eeCreate, path & ": " & errText(error)))
    if not st.isSocket:
      undo()
      return err(fail(eeCreate, path & " is not the socket just bound"))
    let c = fchmodAt(d.fd, cstring(name), cint(SockMode))
    if c < 0:
      undo()
      return err(fail(eeCreate, path & ": chmod: " & errText(c)))
    # [SPEC TRANSPORT §8.2] Listening before the descriptor is handed off.
    let l = sockListen(fd, cint(backlog))
    if l < 0:
      undo()
      return err(fail(eeCreate, path & ": listen: " & errText(l)))
    let ep = Endpoint(
      dir: d, path: path, sockName: name, listener: fd, dev: st.dev, ino: st.ino
    )
    let v = validateEndpoint(ep)
    if v.isErr:
      undo()
      return err(v.error)
    ok(ep)
  elif defined(windows):
    var existing: WinFileInfo
    if winFileInfo(cstring(path), addr existing) == 0:
      return err(fail(eeExists, path & " already exists; it was left untouched"))
    let fd = unixSocket()
    if fd < 0:
      return err(fail(eeCreate, "socket: " & errText(fd)))
    let b = sockBind(fd, cstring(path))
    if b < 0:
      discard fdClose(fd)
      if -b == EADDRINUSE or -b == EEXIST or
          winFileInfo(cstring(path), addr existing) == 0:
        return err(fail(eeExists, path & " already exists; it was left untouched"))
      return err(fail(eeCreate, path & ": bind: " & errText(b)))
    var st: WinFileInfo
    var haveId = false
    proc undo() =
      if haveId:
        var cur: WinFileInfo
        if winFileInfo(cstring(path), addr cur) == 0 and cur.is_af_unix != 0 and
            cur.vol_serial == st.vol_serial and cur.file_id == st.file_id:
          discard winDeleteFile(cstring(path))
      else:
        var cur: WinFileInfo
        if winFileInfo(cstring(path), addr cur) == 0 and cur.is_af_unix != 0:
          discard winDeleteFile(cstring(path))
      discard fdClose(fd)

    # [DECISIONS G332] Set explicit owner = user and protected DACL before listen.
    var errBuf: array[512, char]
    if winProtectPath(cstring(path), 0, addr errBuf[0], cint(errBuf.len)) < 0:
      undo()
      return err(fail(eeCreate, path & ": " & $cast[cstring](addr errBuf[0])))
    let ir = winFileInfo(cstring(path), addr st)
    if ir < 0 or st.is_af_unix == 0:
      undo()
      return err(fail(eeCreate, path & " is not an IO_REPARSE_TAG_AF_UNIX socket"))
    haveId = true
    if st.is_owner_self == 0 or st.dacl_protected_self_only == 0:
      undo()
      return err(
        fail(
          eeCreate, path & " does not carry expected owner and protected self-only DACL"
        )
      )
    let fp = finalPathOf(path).valueOr:
      undo()
      return err(fail(eeCreate, path & ": final path: " & errText(error)))
    # [SPEC TRANSPORT §8.2] Listening before the descriptor is handed off.
    let l = sockListen(fd, cint(backlog))
    if l < 0:
      undo()
      return err(fail(eeCreate, path & ": listen: " & errText(l)))
    let ep = Endpoint(
      dir: d,
      path: path,
      sockName: name,
      listener: fd,
      volSerial: st.vol_serial,
      fileId: st.file_id,
      finalPath: fp,
    )
    let v = validateEndpoint(ep)
    if v.isErr:
      undo()
      return err(v.error)
    ok(ep)
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc createEndpoint*(
    base, moduleName: string, backlog = 128
): Result[Endpoint, EndpointError] =
  ## [SPEC TRANSPORT §8.2, §8.2.1; RUNTIME l.296-297; G58, G332] A new endpoint
  ## under `base`. On any failure only what this call created is undone.
  let d = ?makeEndpointDir(base)
  let ep = bindEndpoint(d, moduleName, backlog).valueOr:
    discard removeDir(d)
    return err(error)
  ok(ep)

proc validateEndpoint*(ep: Endpoint): Result[void, EndpointError] {.gcsafe.} =
  ## [SPEC TRANSPORT §8.2, §8.2.1; DECISIONS G332] Validates the listener,
  ## per-instance directory, ancestors, reparse tag, file id, ownership,
  ## protected DACL, and normalized final path.
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  template bad(msg: string): untyped =
    return err(fail(eeInvalid, msg))

  when defined(posix):
    let ls = stat(ep.listener).valueOr:
      bad("the listener descriptor: " & errText(error))
    if not ls.isSocket:
      bad("the listener descriptor is not a socket")
    var typ, domain, listening: cint
    let i = sockInfo(ep.listener, addr typ, addr domain, addr listening)
    if i < 0:
      bad("the listener descriptor: " & errText(i))
    if typ != SockStream or domain != AfUnix:
      bad("the listener is not an AF_UNIX stream socket")
    if listening != 1:
      bad("the listener is not listening")
    let name = sockName(ep.listener).valueOr:
      bad("the listener's address: " & errText(error))
    if name != ep.path:
      bad("the listener is bound to another path")
    let euid = geteuid()
    let ds = stat(ep.dir.fd).valueOr:
      bad("the directory descriptor: " & errText(error))
    if not ds.isDir or ds.uid != euid or ds.perm != DirMode or ds.dev != ep.dir.dev or
        ds.ino != ep.dir.ino:
      bad(ep.dir.path & " is not the 0700 directory that was made")
    let dp = lstat(ep.dir.path).valueOr:
      bad(ep.dir.path & ": " & errText(error))
    if not dp.isDir or dp.dev != ep.dir.dev or dp.ino != ep.dir.ino:
      bad(ep.dir.path & " was replaced (or is a symbolic link)")
    let ss = statAt(ep.dir.fd, ep.sockName).valueOr:
      bad(ep.path & ": " & errText(error))
    if not ss.isSocket or ss.uid != euid or ss.dev != ep.dev or ss.ino != ep.ino:
      bad(ep.path & " is not the socket that was bound")
    ok()
  elif defined(windows):
    var typ, domain, listening: cint
    let i = sockInfo(ep.listener, addr typ, addr domain, addr listening)
    if i < 0:
      bad("the listener descriptor: " & errText(i))
    if typ != SockStream or domain != AfUnix:
      bad("the listener is not an AF_UNIX stream socket")
    if listening != 1:
      bad("the listener is not listening")
    let name = sockName(ep.listener).valueOr:
      bad("the listener's address: " & errText(error))
    let nameFinal = finalPathOf(name).valueOr:
      bad("the listener's bound path is unavailable: " & errText(error))
    if winPathsEqual(cstring(nameFinal), cstring(ep.finalPath)) == 0:
      bad("the listener is bound to another path")
    # Ancestor walk on the endpoint directory (no junctions/symlinks or permissive ACEs)
    var errBuf: array[512, char]
    if winCheckAncestors(cstring(ep.dir.path), 1, addr errBuf[0], cint(errBuf.len)) < 0:
      bad($cast[cstring](addr errBuf[0]))
    # Validate per-instance directory identity, owner, protected DACL, and final path
    var di: WinFileInfo
    let dirErr = winFileInfo(cstring(ep.dir.path), addr di)
    if dirErr < 0:
      bad(ep.dir.path & ": " & errText(dirErr))
    if di.is_dir == 0 or di.is_reparse != 0 or di.is_owner_self == 0 or
        di.dacl_protected_self_only == 0 or di.vol_serial != ep.dir.volSerial or
        di.file_id != ep.dir.fileId:
      bad(ep.dir.path & " is not the protected endpoint directory that was made")
    let dirFinal = finalPathOf(ep.dir.path).valueOr:
      bad(ep.dir.path & ": final path: " & errText(error))
    if winPathsEqual(cstring(dirFinal), cstring(ep.dir.finalPath)) == 0:
      bad(ep.dir.path & " final path was redirected")
    # Validate socket object: IO_REPARSE_TAG_AF_UNIX, 128-bit FileIdInfo, owner,
    # protected self-only DACL, and normalized final path
    var si: WinFileInfo
    let sockErr = winFileInfo(cstring(ep.path), addr si)
    if sockErr < 0:
      bad(ep.path & ": " & errText(sockErr))
    if si.is_af_unix == 0:
      bad(ep.path & " is not an IO_REPARSE_TAG_AF_UNIX socket object")
    if si.is_owner_self == 0 or si.dacl_protected_self_only == 0:
      bad(ep.path & " does not carry expected owner and protected self-only DACL")
    if si.vol_serial != ep.volSerial or si.file_id != ep.fileId:
      bad(ep.path & " file id does not match the socket that was bound")
    let sockFinal = finalPathOf(ep.path).valueOr:
      bad(ep.path & ": final path: " & errText(error))
    if winPathsEqual(cstring(sockFinal), cstring(ep.finalPath)) == 0:
      bad(ep.path & " final path does not match expected endpoint object")
    let expectedUnderDir = ep.dir.finalPath & DirSep & ep.sockName
    if winPathsEqual(cstring(sockFinal), cstring(expectedUnderDir)) == 0:
      bad(ep.path & " final path escaped its endpoint directory")
    ok()
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc adoptListener*(fd: cint): Result[void, EndpointError] =
  ## [SPEC TRANSPORT §8.2, §8.2.1] The serving side's entry: `fd` must be a
  ## listening AF_UNIX stream socket (the transferred listener). It becomes
  ## non-blocking. Nothing here binds or creates an endpoint (TRN-0359).
  if not unixStreamSupported():
    return err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
  when defined(posix):
    let st = stat(fd).valueOr:
      return err(fail(eeInvalid, "the inherited descriptor: " & errText(error)))
    if not st.isSocket:
      return err(fail(eeInvalid, "the inherited descriptor is not a socket"))
    var typ, domain, listening: cint
    let i = sockInfo(fd, addr typ, addr domain, addr listening)
    if i < 0:
      return err(fail(eeInvalid, "the inherited descriptor: " & errText(i)))
    if typ != SockStream or domain != AfUnix or listening != 1:
      return
        err(fail(eeInvalid, "the inherited descriptor is not a listening unix socket"))
    let n = setFlags(fd)
    if n < 0:
      return err(fail(eeCreate, "the inherited descriptor: " & errText(n)))
    ok()
  elif defined(windows):
    var typ, domain, listening: cint
    let i = sockInfo(fd, addr typ, addr domain, addr listening)
    if i < 0:
      return err(fail(eeInvalid, "the transferred socket: " & errText(i)))
    if typ != SockStream or domain != AfUnix or listening != 1:
      return
        err(fail(eeInvalid, "the transferred socket is not a listening AF_UNIX socket"))
    let n = setFlags(fd)
    if n < 0:
      return err(fail(eeCreate, "the transferred socket: " & errText(n)))
    ok()
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))

proc removeEndpoint*(ep: Endpoint): Result[void, EndpointError] =
  ## [RUNTIME §6.2] Unlinks the socket only while it is still the object bound,
  ## removes the directory only while it is the one made and empty, then closes
  ## the Runtime's listener and directory descriptors. A replaced object is left
  ## alone and reported (`eeReplaced`).
  when defined(posix):
    var res: Result[void, EndpointError] = ok()
    let ss = statAt(ep.dir.fd, ep.sockName)
    if ss.isOk:
      if ss.get.isSocket and ss.get.dev == ep.dev and ss.get.ino == ep.ino:
        let r = unlinkAt(ep.dir.fd, cstring(ep.sockName), 0)
        if r < 0:
          res = err(fail(eeReplaced, ep.path & " was not removed: " & errText(r)))
      else:
        res = err(fail(eeReplaced, ep.path & " is no longer the endpoint's socket"))
    discard fdClose(ep.listener)
    let d = removeDir(ep.dir)
    if res.isOk and d.isErr:
      res = d
    res
  elif defined(windows):
    var res: Result[void, EndpointError] = ok()
    var ss: WinFileInfo
    if winFileInfo(cstring(ep.path), addr ss) == 0:
      if ss.is_af_unix != 0 and ss.vol_serial == ep.volSerial and ss.file_id == ep.fileId:
        let r = winDeleteFile(cstring(ep.path))
        if r < 0:
          res = err(fail(eeReplaced, ep.path & " was not removed: " & errText(r)))
      else:
        res = err(fail(eeReplaced, ep.path & " is no longer the endpoint's socket"))
    discard fdClose(ep.listener)
    let d = removeDir(ep.dir)
    if res.isOk and d.isErr:
      res = d
    res
  else:
    err(fail(eeUnsupported, "unix-stream endpoints are not supported (§8.2.1)"))
