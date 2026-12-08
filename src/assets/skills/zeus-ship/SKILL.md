---
name: zeus-ship
description: Commit, push, create GitHub repos and pull requests, tag versions and publish GitHub releases with gh.
---

# Ship to GitHub

The user is logged in with `gh`. Use `gh` and `git` from the shell.

## Before anything

1. `zeus_verify` must pass. Do not ship failing code unless the user explicitly says so.
2. `git status` and `git diff --stat`: commit only files that belong to the task. Never commit secrets, `.env`, build output or model files. Fix `.gitignore` if needed.

## Commit and push

- Commit message: short imperative summary (max 72 chars), blank line, then why. Conventional prefixes are fine (`feat:`, `fix:`, `docs:`).
- New repo: `gh repo create <name> --private --source . --remote origin --push` (use `--public` only if the user asked for public).
- Existing repo: `git push -u origin <branch>`. Never force-push.
- Pull request: `gh pr create --fill --base main` (or the default branch from `gh repo view --json defaultBranchRef`).

## Release

1. Pick the version with semver: breaking change = major, feature = minor, fix = patch. Check existing tags: `git tag --sort=-v:refname | head`.
2. Update version numbers in project files if the project has them, commit, then `git tag -a vX.Y.Z -m "vX.Y.Z"` and `git push origin vX.Y.Z`.
3. Build the release artifacts with the project's build command and check they exist.
4. `gh release create vX.Y.Z <artifacts...> --title "vX.Y.Z" --generate-notes` (add `--notes-file` if you wrote notes).
5. Report the release URL that `gh` prints.
