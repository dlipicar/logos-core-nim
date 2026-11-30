## A module repository's by-path suites map a library as the Runtime maps it (N-5d T1)
## [IMPL]: `logos_sdk_common/testing/bypath` passes `dlopen` the flags `mapLibrary` passes
## (`runtime/artifact.nim`, `MapFlags`), compared here so the two cannot drift. Elsewhere
## both use Nim's `loadLib`.

import unittest2

when defined(posix):
  from ../src/logos_core/runtime/artifact import MapFlags
  from logos_sdk_common/testing/bypath import LoadFlags

suite "the by-path harness's loader (N-5d T1) [IMPL]":
  test "bypath loads with the Runtime's dlopen flags":
    when defined(posix):
      check LoadFlags == MapFlags
    else:
      skip()
