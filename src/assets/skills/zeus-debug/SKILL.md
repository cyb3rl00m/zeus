---
name: zeus-debug
description: Systematic debugging for errors, crashes, stack traces and failing tests. Load before fixing any bug.
---

# Debug loop

1. **Reproduce.** Run the failing command or test yourself and capture the full output. No reproduction, no fix.
2. **Read the error fully.** Note the exception type, message, file and line, and the first frame inside this project.
3. **Locate.** Open that code. Use `serena_find_referencing_symbols` and `zeus_code_search` to see how the failing code is called.
4. **Search the error.** `grep` the exact message in the repo. If it comes from a library, `websearch` the exact message plus the library name and version, and read the official docs or issue.
5. **Hypothesize.** Write 1-3 possible causes, most likely first. Test the top one with the cheapest check (print, small script, a narrower test).
6. **Write a failing test** that captures the bug, when the project has tests.
7. **Fix the root cause** with the smallest change. Do not hide the symptom (no broad try/except, no skipped tests).
8. **Verify.** Run the reproduction, the new test and `zeus_verify`. Report the real output.

After 3 failed fixes: stop, list what you learned, and choose a different hypothesis or ask the user.
