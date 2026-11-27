## The sanitizer runtimes' settings a Logos Core program passes on to a program
## it starts (DECISIONS G442, G560): one list, for logosd's remote program
## (`remotesup`) and for `logosctl daemon start`'s logosd, so the two cannot
## drift. Each is inert in a build without that sanitizer.

{.push raises: [].}

const SanitizerVars* =
  ["ASAN_OPTIONS", "LSAN_OPTIONS", "MSAN_OPTIONS", "TSAN_OPTIONS", "UBSAN_OPTIONS"]

{.pop.}
