## The `logos_remote` program for the remote suites (Tier 5 step 5-7a-3;
## DECISIONS G411): built once per test process with the suite's memory
## manager, mode and sanitizer (`childbuild.buildChild`), with its test hooks
## (`lcnTestHooks`: the wedged-loop variable). It is core's own source, from
## `coreSrcDir` (DECISIONS G459), so a suite in another repository builds the
## program from the installed core. The one builder of `logos_remote`: a suite
## that starts it through logosd uses this as well.

import std/os
import ./childbuild

var built: string

proc remoteProgram*(): string =
  ## The program's executable: an absolute path, as `runtime.remote_program`
  ## is.
  if built.len == 0:
    built = buildChild(
      coreSrcDir / "logos_remote.nim", "logos_remote", "logos_remote", @["lcnTestHooks"]
    )
  built
