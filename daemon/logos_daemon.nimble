# Package

version = "0.1.0"
author = "Dario Gabriel Lipicar"
description = "The Logos Core daemon and its shell: logosd, logosctl and the key holder"
license = "MIT OR Apache-2.0"
srcDir = "src"
# [IMPL] No repository installs the daemon (stepW2-X-plan §3.3): the list is for uniformity, and
# lint-packaging checks it covers every file under src/.
installExt = @["nim", "c", "h", "cddl", "exports", "map"]
# logosd and logosctl need unix-stream sockets, peer credentials and signals: POSIX hosts
# only (DECISIONS I95; daemon/docs/DAEMON.md). The Module Host lands beside logosd, where its
# default lookup finds it, and so does the key holder (DECISIONS G410), which
# `remote.key_holder` names; core's remote program (DECISIONS G411) too.
when not defined(windows):
  bin = @["logosd", "logosctl", "logos_keyholder"]

when (NimbleMajor, NimbleMinor) < (0, 26):
  {.error: "logos_daemon needs Nimble >= 0.26".}

# Dependencies (DECISIONS G341, G433, G434)
#
# Ranges, as the SDK's: each is a subset of what core pins exactly (logos_core.nimble), and
# lint-packaging checks that core's lock lies inside them. Inside the monorepo the daemon
# requires neither the SDK nor core (G434): the root config.nims's search paths find both, and
# core's exact pins hold every requirement here. No unittest2: nothing under src/ imports it.

requires "nim >= 2.2.14 & < 2.3.0"
requires "results >= 0.5.0 & < 0.6.0"

import std/[algorithm, os, strutils]

proc shardOf(spec: string): (int, int) =
  if spec.len == 0:
    return (1, 1)
  let parts = spec.split('/')
  var k, n = 0
  if parts.len == 2:
    try:
      k = parseInt(parts[0])
      n = parseInt(parts[1])
    except ValueError:
      discard
  if n < 1 or k < 1 or k > n:
    echo "LCN_SHARD must be k/n with 1 <= k <= n, got '" & spec & "'"
    quit(QuitFailure)
  (k, n)

proc checkInstalls() =
  # [DECISIONS G436] Nimble 0.26.2 checks none of nimble.lock's checksums (draft #191), so every
  # install nimble.paths names is first compared with the lock's.
  exec "nim r --hints:off tools/check_installs.nim"

before build:
  if dirExists(thisDir() / "nimbledeps") and
      fileExists(thisDir() / "tools" / "check_installs.nim"):
    checkInstalls()

proc runSuites(flags, outDir: string, sanitizer = false) =
  checkInstalls()
  var suites: seq[string]
  for file in listFiles("tests"):
    let name = file.extractFilename
    if name.startsWith("test_") and name.endsWith(".nim"):
      suites.add file
  suites.sort()
  let (k, n) = shardOf(getEnv("LCN_SHARD"))
  if n > 1:
    echo "Shard " & $k & "/" & $n & " of " & $suites.len & " suites"
  for i, file in suites:
    if i mod n == k - 1:
      let command = "nim c -r " & flags & " --outdir:build/tests/" & outDir & " " & file
      if sanitizer:
        let suite = file.extractFilename.changeFileExt("")
        exec "bash tools/sanitizer/reports.sh run --suite " & suite &
          " --dir build/tests/" & outDir & "/sanitizer-reports/" & suite & " -- " &
          command
      else:
        exec command

task test, "Run every daemon test suite under --mm:orc":
  runSuites("--mm:orc", "orc")

task test_release, "Run every daemon test suite under --mm:orc -d:release":
  runSuites("--mm:orc -d:release", "orc-release")

task test_refc, "Run every daemon test suite under --mm:refc":
  runSuites("--mm:refc", "refc")

task test_asan, "Run every daemon test suite under AddressSanitizer and UBSan":
  runSuites("--mm:orc -d:asan", "asan", sanitizer = true)

task test_tsan, "Run every daemon test suite under ThreadSanitizer":
  runSuites("--mm:orc -d:tsan", "tsan", sanitizer = true)

task test_msan, "Run every daemon test suite under MemorySanitizer (clang on Linux)":
  runSuites("--mm:orc -d:msan", "msan", sanitizer = true)

task build_lcn_call, "Build liblcn_call under build/lib/ (stepW2-X-plan §3.3)":
  checkInstalls()
  let dir = "build/lib/orc" & (if defined(release): "-release" else: "")
  mkDir(dir)
  let lib = when defined(macosx): "liblcn_call.dylib" else: "liblcn_call.so"
  let srcRoot = if fileExists("lcn_call.nim"): "." else: "src"
  let linkFlags =
    when defined(macosx):
      " --passL:-Wl,-exported_symbols_list," & srcRoot &
        "/logos_daemon/cli/lcn_call_kit.exports --passL:-Wl,-install_name,@rpath/" & lib
    else:
      " --passL:-Wl,--version-script=" & srcRoot & "/logos_daemon/cli/lcn_call_kit.map"
  exec "nim c --hints:off --mm:orc -d:noSignalHandler --app:lib" &
    " --nimMainPrefix:liblcn_call" & (if defined(release): " -d:release" else: "") &
    linkFlags & " --nimcache:" & dir & "/nimcache-lcn_call -o:" & dir & "/" & lib & " " &
    srcRoot & "/lcn_call.nim"

task regen, "Rewrite the committed daemon lcn-gen outputs":
  exec "nim r --hints:off --outdir:build/tools tools/regen_daemon.nim"
