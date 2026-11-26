## logosd and logosctl for `test_logosd` (Tier 4b step 4b-6; plan §4.4):
## built once per test process with the suite's memory manager, mode and
## sanitizer (`childbuild.buildChild`). logosd is a test build
## (`-d:lcnTestHooks`: the Loader-loss and delay cases select its hooks);
## logosctl has no hooks. `LCN_LOGOSD` and `LCN_LOGOSCTL` may name prebuilt
## binaries (`logosd-smoke` only).
##
## The key holder has two builds [IMPL] (G410's test hook):
## - `keyholderProgram`, with no hooks: the holder logosd starts in
##   `test_remote_tls` and `test_remote_lifecycle`, and every holder
##   `test_remote_signing` starts itself but one;
## - `keyholderHookedProgram`, with `-d:lcnTestHooks`: only the holder
##   `test_remote_signing`'s key-holder mode case starts with
##   `LCN_TEST_HOLDER_LIMIT_FROZEN=1`, for its exact burst.

import std/os
import ../../src/logos_core/testing/childbuild

var builtD, builtCtl, builtHolder, builtHookedHolder, builtRemote: string

proc logosdProgram*(): string =
  if builtD.len > 0:
    return builtD
  let given = getEnv("LCN_LOGOSD")
  builtD =
    if given.len > 0 and fileExists(given):
      absolutePath(given)
    else:
      buildChild("src/logosd.nim", "logosd", "logosd", @["lcnTestHooks"])
  builtD

proc logosctlProgram*(): string =
  if builtCtl.len > 0:
    return builtCtl
  let given = getEnv("LCN_LOGOSCTL")
  builtCtl =
    if given.len > 0 and fileExists(given):
      absolutePath(given)
    else:
      buildChild("src/logosctl.nim", "logosctl", "logosctl")
  builtCtl

proc keyholderProgram*(): string =
  ## [G410, Tier 5 step 5-7a-1] `logos_keyholder`, a program logosd starts:
  ## no hooks, as packaged (`test_remote_tls`, `test_remote_lifecycle`, and
  ## `test_remote_signing`'s holders but the burst's).
  if builtHolder.len == 0:
    builtHolder =
      buildChild("src/logos_keyholder.nim", "logos_keyholder", "logos_keyholder")
  builtHolder

proc keyholderHookedProgram*(): string =
  ## [G410] `logos_keyholder` with its test hook (the frozen limit clock,
  ## `daemon/keyholder.nim`), in a build directory of its own: only for the
  ## holder `test_remote_signing`'s key-holder mode case starts with
  ## `LCN_TEST_HOLDER_LIMIT_FROZEN=1`.
  if builtHookedHolder.len == 0:
    builtHookedHolder = buildChild(
      "src/logos_keyholder.nim",
      "logos_keyholder",
      "logos_keyholder-hooks",
      @["lcnTestHooks"],
    )
  builtHookedHolder

proc remoteProgram*(): string =
  ## [G411, Tier 5 step 5-7a-2] `logos_remote`, a program logosd starts, with
  ## its test hooks (the wedged-loop test's).
  if builtRemote.len == 0:
    builtRemote = buildChild(
      coreSrcDir / "logos_remote.nim", "logos_remote", "logos_remote", @["lcnTestHooks"]
    )
  builtRemote
