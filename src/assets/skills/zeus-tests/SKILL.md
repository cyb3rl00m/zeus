---
name: zeus-tests
description: Write focused, reliable tests (unit and integration) in the project's existing test framework.
---

# Writing tests

1. Find the existing test setup first: `glob` for `test*`, `*_test.*`, `*.spec.*`, and read one existing test to copy its style, fixtures and runner.
2. No framework yet? Use the standard one: pytest (Python), `cargo test` (Rust), `go test` (Go), JUnit 5 (Java/Kotlin), vitest or the project's runner (JS/TS).
3. Test behavior, not implementation details. One behavior per test, with a name that says what it checks.
4. Cover: the normal case, edge cases (empty, zero, max, unicode, missing file), and the error path.
5. Keep tests fast and deterministic: no real network, no sleeps, fixed seeds, temp dirs for files.
6. Run the new tests and show they fail before the fix (for bugs) and pass after it.
7. Finish with `zeus_verify` so the whole suite still passes.
