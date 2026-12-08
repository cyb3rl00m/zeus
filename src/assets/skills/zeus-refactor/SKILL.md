---
name: zeus-refactor
description: Safe refactoring (rename, move, extract, clean up) without changing behavior.
---

# Safe refactor

1. Run `zeus_verify` first. If checks already fail, report it before touching anything.
2. Map the impact: `serena_find_symbol` and `serena_find_referencing_symbols` for every symbol you will change.
3. Renames: use `serena_rename_symbol`. It updates every reference. Do not rename with search-and-replace.
4. Work in small steps. After each step run `zeus_verify`. Commit when it passes, so each step can be undone.
5. Keep behavior identical. Keep public APIs unless the user asked to change them.
6. Moved code keeps its error handling and validation.
7. Finish with the list of changed files and the final `zeus_verify` result.
