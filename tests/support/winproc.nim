## Windows only: what another process of this user is doing, for the suites that
## look at the real Module Host and logos_remote processes.

when defined(windows):
  import ../../src/logos_core/transport/io/winhandoff

  proc spawnWith*(
      exe, cmdline: string, handles: openArray[uint64], job = WinJob()
  ): Result[WinSpawnedProcess, string] =
    ## A child started as the Runtime starts its own: it inherits `handles` alone.
    spawnProcessEx(exe, cmdline, [], inheritEnv = true, handles, job = job)

  type FileTime = object
    low, high: uint32

  proc openProcess(
    access: uint32, inherit: cint, pid: uint32
  ): uint {.importc: "OpenProcess", stdcall, dynlib: "kernel32".}

  proc getProcessTimes(
    h: uint, created, exited, kernel, user: ptr FileTime
  ): cint {.importc: "GetProcessTimes", stdcall, dynlib: "kernel32".}

  proc closeHandle(
    h: uint
  ): cint {.importc: "CloseHandle", stdcall, dynlib: "kernel32".}

  proc opened(pid: int): uint =
    result = openProcess(0x1000'u32, 0, uint32(pid)) # ..._QUERY_LIMITED_INFORMATION
    doAssert result != 0, "process " & $pid & " cannot be opened"

  proc cpuMs*(pid: int): int =
    ## The CPU time `pid` has used, in milliseconds. (Nim's `cpuTime` is this
    ## process's own, and wall time on Windows.)
    let h = opened(pid)
    defer:
      discard closeHandle(h)
    var c, e, k, u: FileTime
    doAssert getProcessTimes(h, addr c, addr e, addr k, addr u) != 0
    let ticks =
      (uint64(k.high) shl 32 or uint64(k.low)) + (
        uint64(u.high) shl 32 or uint64(u.low)
      )
    int(ticks div 10_000)
