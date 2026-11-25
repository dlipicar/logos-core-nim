## Builds a child program for a suite once per test process, with this build's
## memory manager, mode and sanitizer (the `kitbuild.nim` variant), so the
## child always runs under the suite's sanitizer (`peerbuild.nim`,
## `modulehostbuild.nim`; Tier 4b step 4b-3 plan §4.1).
##
## [DECISIONS G459] An installed helper of core's package: the suite's files and
## the child's output are the suite's repository's, the current directory, as in
## `kitbuild`; core's own files are found from `coreSrcDir`, never from the
## current directory.
##
## Test processes running at once share the output and its nimcache: each
## builds under an exclusive lock on `build.lock` into its own file, then
## renames it over the old one, so no process ever runs a half-written child.

import std/[os, osproc, posix]
import logos_sdk/testing/kitbuild

export kitbuild

const coreSrcDir* = currentSourcePath().parentDir.parentDir.parentDir
  ## [DECISIONS G459] The directory that holds `logos_core/`: `src/` in a
  ## checkout, the package's directory in an install (or its `src/`, when Nimble
  ## nests it). Core's own sources, such as its programs, are found from here.

proc buildChild*(
    source, name, subdir: string, defines: seq[string] = @[], mm = kitMm
): string =
  ## `source` (relative to the suite's repository, the current directory, or
  ## absolute) as `build/<subdir>/<variant>/<name>` under the current directory,
  ## never inside an installed package; `mm` another memory manager than the
  ## suite's (give it its own `subdir`). A source that no configuration file
  ## covers, in an installed package, gets this build's search paths
  ## (`hostPathArgs`, DECISIONS G435).
  let dir = absolutePath("build" / subdir / kitVariant)
  createDir(dir)
  let exe = dir / name
  let fresh = exe & ".tmp-" & $getCurrentProcessId()
  var args = @[getCurrentCompilerExe(), "c", "--hints:off", "--mm:" & mm]
  when defined(release):
    args.add("-d:release")
  when kitSanitizer.len > 0:
    args.add("-d:" & kitSanitizer)
  for d in defines:
    args.add("-d:" & d)
  args.add(kitAuditFlags(true))
  let path =
    if source.isAbsolute:
      source
    else:
      absolutePath(source)
  args.add(hostPathArgs(path))
  args.add(["--nimcache:" & dir / "nimcache", "-o:" & fresh, path])
  let lock =
    posix.open(cstring(dir / "build.lock"), O_RDWR or O_CREAT or O_CLOEXEC, 0o644)
  doAssert lock >= 0, "build.lock: " & osErrorMsg(osLastError())
  doAssert lockf(lock, F_LOCK, 0) == 0, "build.lock: " & osErrorMsg(osLastError())
  let (output, code) = execCmdEx(quoteShellCommand(args))
  if code == 0:
    moveFile(fresh, exe)
  discard posix.close(lock) # releases the lock
  doAssert code == 0,
    "building " & name & " failed:\n" & output & withheldPathsNote(path)
  exe
