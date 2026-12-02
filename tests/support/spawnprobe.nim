## A stand-in for `logos-module-host` in `test_module_host` H-14 (Tier 4b step
## 4b-3; plan §4.3, R4, R5): started by the supervision exactly as a host is,
## it reports what it was started with in one lane-0 `fatal` message on fd 3,
## then exits 0. Lines: `arg <argument>` per argument after the program's
## name, `mask <n>` (signals blocked), `<signal> dfl|other`, `env <name>` per
## variable, `fd0 null|other`, `fd5 <dev>:<ino>|closed`, `fd6 open|closed`. Built with `-d:noSignalHandler`, so the Nim runtime
## leaves the dispositions it was started with.
##
## On Windows (its `--carrier=` handle is the carrier): `arg`, `env` and `fd0` as
## above, `parent right|other` (the process `--parent-handle=` names), `listener
## listening|other|none`, `unlisted signalled` after it set the event whose handle
## `LCN_SPAWN_PASSED` holds (the event stays unset unless this process inherited
## it), and `job yes|no`.

import std/os
import ../../src/logos_core/runtime/carrier
when defined(windows):
  import std/strutils
  import ../../src/logos_core/transport/io/sock

  proc getStdHandle(
    which: uint32
  ): uint {.importc: "GetStdHandle", stdcall, dynlib: "kernel32".}

  proc readFileWin(
    h: uint, p: pointer, n: uint32, done: ptr uint32, ov: pointer
  ): cint {.importc: "ReadFile", stdcall, dynlib: "kernel32".}

  proc isProcessInJob(
    p, job: uint, inJob: ptr cint
  ): cint {.importc: "IsProcessInJob", stdcall, dynlib: "kernel32".}

  proc currentProcess(): uint {.
    importc: "GetCurrentProcess", stdcall, dynlib: "kernel32"
  .}

  proc getProcessId(
    h: uint
  ): uint32 {.importc: "GetProcessId", stdcall, dynlib: "kernel32".}

  proc main() =
    var
      lines: seq[string]
      carrier = cint(-1)
      listener = "none"
      parent, parentHandle = 0'u64
    for i in 1 .. paramCount():
      let a = paramStr(i)
      lines.add("arg " & a)
      let at = a.find('=')
      if at < 0:
        continue
      let v = parseBiggestUInt(a[at + 1 .. ^1])
      case a[0 ..< at]
      of "--carrier":
        carrier = cint(v)
      of "--parent":
        parent = v
      of "--parent-handle":
        parentHandle = v
      of "--listener":
        var typ, domain, listening: cint
        listener =
          if sockInfo(cint(v), addr typ, addr domain, addr listening) == 0 and
              typ == SockStream and domain == AfUnix and listening == 1:
            "listening"
          else:
            "other"
      else:
        discard
    for k, _ in envPairs():
      lines.add("env " & k)
    var b: byte
    var n: uint32
    let empty =
      readFileWin(getStdHandle(0xFFFFFFF6'u32), addr b, 1, addr n, nil) != 0 and n == 0
    lines.add("fd0 " & (if empty: "null" else: "other"))
    lines.add(
      "parent " &
        (if uint64(getProcessId(uint(parentHandle))) == parent: "right" else: "other")
    )
    lines.add("listener " & listener)
    if winSetEvent(uint(parseBiggestUInt(getEnv("LCN_SPAWN_PASSED", "0")))) == 0:
      lines.add("unlisted signalled")
    var inJob: cint
    discard isProcessInJob(currentProcess(), 0, addr inJob)
    lines.add("job " & (if inJob != 0: "yes" else: "no"))
    let f = frameOf(toMessage(LcnCarrierFatal(message: lines.join("\n") & "\n"))).get
    discard sockSend(carrier, unsafeAddr f[0], csize_t(f.len))

else:
  import std/posix

  proc sigQuery(
    sig: cint, act, old: ptr Sigaction
  ): cint {.importc: "sigaction", header: "<signal.h>".}

  proc disposition(sig: cint): string =
    var old: Sigaction
    discard sigQuery(sig, nil, addr old)
    if old.sa_handler == SIG_DFL: "dfl" else: "other"

  proc main() =
    var lines: seq[string]
    for i in 1 .. paramCount():
      lines.add("arg " & paramStr(i))
    var none, mask: Sigset
    discard sigemptyset(none)
    discard pthread_sigmask(SIG_BLOCK, none, mask) # blocks nothing more
    var blocked = 0
    for s in 1 .. 31:
      if sigismember(mask, cint(s)) == 1:
        inc blocked
    lines.add("mask " & $blocked)
    for (name, sig) in [
      ("pipe", SIGPIPE), ("term", SIGTERM), ("int", SIGINT), ("hup", SIGHUP)
    ]:
      lines.add(name & " " & disposition(sig))
    for k, _ in envPairs():
      lines.add("env " & k)
    var st, null: Stat
    discard stat("/dev/null", null)
    lines.add(
      "fd0 " &
        (if fstat(0, st) == 0 and st.st_rdev == null.st_rdev: "null" else: "other")
    )
    lines.add(
      "fd5 " & (if fstat(5, st) == 0: $st.st_dev & ":" & $st.st_ino
      else: "closed")
    )
    lines.add("fd6 " & (if fcntl(6, F_GETFD) >= 0: "open" else: "closed"))
    var text = ""
    for l in lines:
      text.add(l & "\n")
    let f = frameOf(toMessage(LcnCarrierFatal(message: text))).get
    discard posix.write(3, unsafeAddr f[0], f.len)

# [IMPL] `main` returns, and the program ends with status 0, rather than quitting
# itself: nothing it allocated is live when LeakSanitizer checks at exit (as in
# `trnpeer.nim`).
main()
