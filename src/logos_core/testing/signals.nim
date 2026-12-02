## [DECISIONS I147] The tests' one way to signal or wait on a process they
## started. A pid of 1 or less fails the test and nothing is sent: kill(-1)
## reaches every process the user owns, kill(0) the test's own process group,
## and kill(1) is init's; waitpid(-1) reaps any child. A spawn that left its
## pid at -1 then fails one test instead of ending the user's session, as a
## stale declaration of `hostspawn.c`'s spawn did twice.

when defined(posix):
  import std/posix

  proc requirePid*(pid: SomeInteger, what = "signal") =
    ## Fails the test (an AssertionDefect, raised in any context) unless
    ## `pid` is above 1.
    if int64(pid) <= 1:
      raiseAssert "refused to " & what & " pid " & $pid &
        ": no process was started [I147]"

  proc signalPid*(pid: SomeInteger, sig: cint): cint =
    ## `kill(pid, sig)`.
    requirePid(pid)
    kill(Pid(pid), sig)

  proc signalPidGroup*(leader: SomeInteger, sig: cint): cint =
    ## `kill(-leader, sig)`: the process group `leader`'s spawn made.
    requirePid(leader, "signal the process group of")
    kill(Pid(-int64(leader)), sig)

  proc pidGone*(pid: SomeInteger): bool =
    ## `pid` no longer exists (ESRCH).
    signalPid(pid, 0) != 0 and errno == ESRCH

elif defined(windows):
  import std/winlean

  const
    SIGKILL* = cint(9)
    SIGTERM* = cint(15)
    PROCESS_TERMINATE = 0x0001'i32
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000'i32
    SYNCHRONIZE_RIGHT = 0x00100000'i32
    STILL_ACTIVE = 259'i32

  proc openProcessWin(
    dwDesiredAccess: DWORD, bInheritHandle: WINBOOL, dwProcessId: DWORD
  ): Handle {.stdcall, dynlib: "kernel32", importc: "OpenProcess".}

  proc terminateProcessWin(
    hProcess: Handle, uExitCode: uint32
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "TerminateProcess".}

  proc getExitCodeProcessWin(
    hProcess: Handle, lpExitCode: ptr DWORD
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "GetExitCodeProcess".}

  proc requirePid*(pid: SomeInteger, what = "signal") =
    if int64(pid) <= 1:
      raiseAssert "refused to " & what & " pid " & $pid &
        ": no process was started [I147]"

  proc signalPid*(pid: SomeInteger, sig: cint): cint =
    requirePid(pid)
    if sig == 0:
      let h = openProcessWin(
        DWORD(PROCESS_QUERY_LIMITED_INFORMATION or SYNCHRONIZE_RIGHT), 0, DWORD(pid)
      )
      if h == 0 or h == INVALID_HANDLE_VALUE:
        return -1
      var code: DWORD = 0
      let alive =
        getExitCodeProcessWin(h, addr code) != 0 and code == DWORD(STILL_ACTIVE)
      discard closeHandle(h)
      return
        if alive:
          cint(0)
        else:
          cint(-1)
    let h = openProcessWin(DWORD(PROCESS_TERMINATE), 0, DWORD(pid))
    if h == 0 or h == INVALID_HANDLE_VALUE:
      return -1
    let ok = terminateProcessWin(h, 0xC000013A'u32) != 0
    discard closeHandle(h)
    if ok:
      cint(0)
    else:
      cint(-1)

  proc signalPidGroup*(leader: SomeInteger, sig: cint): cint =
    signalPid(leader, sig)

  proc pidGone*(pid: SomeInteger): bool =
    signalPid(pid, 0) != 0
