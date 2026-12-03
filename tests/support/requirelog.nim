## A failed `require` ends the process before unittest2 prints the test's
## messages: `failureOccurred` only stores them, and `quit(1)` follows. This
## formatter writes them to standard error then, with those of the failed
## checks before it in the same test. Imported for that effect, by every suite
## that uses `require` [IMPL]. Its place is `logos_sdk_common/testing`, from the
## next release of that package on.
{.used.}

import unittest2

type RequireLog = ref object of OutputFormatter
  earlier: seq[string]

method testStarted*(formatter: RequireLog, testName: string) {.gcsafe.} =
  formatter.earlier = @["in: " & testName]

method failureOccurred*(
    formatter: RequireLog, checkpoints: seq[string], stackTrace: string
) {.gcsafe.} =
  for m in checkpoints:
    formatter.earlier.add(m)
  if stackTrace.len > 0:
    formatter.earlier.add(stackTrace)
  if abortOnError:
    try:
      stderr.write("\nA `require` failed, and the process ends here:\n")
      for m in formatter.earlier:
        stderr.write("    " & m & "\n")
      stderr.flushFile()
    except IOError:
      discard

addOutputFormatter(RequireLog())
