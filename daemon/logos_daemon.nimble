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
