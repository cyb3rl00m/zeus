---
name: zeus-new-project
description: Scaffold a new app or library with a clean structure, tests, README, .gitignore and git, ready for GitHub.
---

# New project

1. Confirm in one line: language, project type (CLI, GUI, web, library, Android, mod) and name. Ask only what you cannot infer.
2. Check current tool versions before writing config: run the tool's `--version` and look up the official "getting started" docs with Context7 or `webfetch`. Do not use remembered versions for Gradle, Forge, Android, Node or Python packaging.
3. Use the ecosystem's standard generator when one exists (`cargo new`, `uv init`, `npm create vite@latest`, `gradle init`, the official Forge MDK). Otherwise create a minimal layout: `src/`, `tests/`, `README.md`, `.gitignore`, `LICENSE` (MIT unless the user says otherwise).
4. Write the smallest working version first, plus one test, then run `zeus_verify`.
5. Create `.zeus/verify` with the exact build and test commands when the project type is not auto-detected (for example Forge mods: `./gradlew build`).
6. `git init`, first commit "Initial commit". Create a GitHub repo only if the user asked: then load `zeus-ship`.
7. README: what it does, how to install, how to run, how to test.
