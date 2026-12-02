# Connecting ZEUS to a GitHub repository

ZEUS never talks to GitHub itself. It works on a **local clone** of your repository: it reads files, searches,
shows `git status` and `git diff`, and proposes edits for you to review. Talking to GitHub (clone, pull, push,
pull requests) is done by `git` and the GitHub CLI `gh` on your PC, either by you in a terminal or by ZEUS through
commands that you approve one at a time.

```
GitHub  ⇄  git / gh on your PC  ⇄  ~/Projects/<repo> (local clone)  ⇄  ZEUS workspace
```

Your code and your chats stay on your PC. Only `git pull`, `git push` and `gh` commands contact GitHub.

---

## 1. One-time setup

Install git and the GitHub CLI:

```bash
sudo pacman -S --needed git github-cli
```

Tell git who you are (this goes into your commits):

```bash
git config --global user.name  "Your Name"
git config --global user.email "you@example.com"
```

Log in to GitHub and let git use that login:

```bash
gh auth login        # GitHub.com → HTTPS → Login with a web browser
gh auth setup-git    # git push/pull now use the gh login, no password prompts
```

`gh auth setup-git` matters for ZEUS. Commands that ZEUS runs have no terminal, so git cannot ask for a
username or password there. With the gh credential helper, git never needs to ask.

Check it works:

```bash
gh auth status
```

## 2. Clone the repository

```bash
mkdir -p ~/Projects && cd ~/Projects
gh repo clone cyb3rl00m/<repo>
cd <repo>
```

If the repository is already on your PC, skip this step and use that folder.

Recommended: work on a branch, so everything ZEUS does stays separate from `main`:

```bash
git switch -c zeus/<what-you-are-doing>
```

## 3. Add the repository to ZEUS

1. Start ZEUS (`./launch-zeus.sh` or the KDE menu entry).
2. Click **Workspaces** in the left sidebar (the **Repo** tab on the right).
3. Paste the full path of the clone, for example `/home/<you>/Projects/<repo>`, and click **Add**.
4. ZEUS scans the folder and shows the file count, languages, git status and a code search.
5. In a chat, pick the repository in the workspace selector in the top bar.

Repo tools only work in a chat that has a workspace selected. ZEUS can only read and change files inside that
folder. Paths outside it are refused, including symlinks that point outside.

**Which model?** Qwen3.8-27B is the better choice for repository work: it uses native tool calls.
DeepSeek-Coder-V2-Lite is faster and uses the text tool protocol. It can make more mistakes when calling tools.
Turn on **Thinking mode** in Settings for harder tasks with Qwen.

## 4. Working on the code

Ask in plain language, for example:

- "Give me an overview of this repo and how the build works."
- "Find where the settings file is loaded and explain it."
- "The app crashes when the config file is empty. Find the cause and fix it."
- "Add a `--version` flag to the CLI."

What happens:

- ZEUS reads and searches files and checks `git status` / `git diff` on its own. These tools only read.
- Every file change arrives as a **change card** with a diff in the **Changes** tab. Nothing is written until
  you click **Apply**. Click **Reject** to drop it.
- Before a file is overwritten, ZEUS saves a backup in `~/.local/share/zeus/backups/`.
- If the file changed after the proposal (for example after a `git pull`), the card turns **Outdated** and is not
  applied. Ask ZEUS to propose the change again.
- To run tests or a build, ZEUS asks first. You see the exact command and click **Run** or **Reject**.

## 5. Commit and push

**Option A: in a terminal (recommended).** You see exactly what goes to GitHub.

```bash
cd ~/Projects/<repo>
git status
git diff                 # review everything ZEUS changed
git add -A
git commit -m "Fix crash on empty config"
git push -u origin HEAD  # first push of a new branch; later just: git push
```

**Option B: ask ZEUS.** For example: "Commit the changes with a short message and push the branch."
ZEUS then requests a command such as `git add -A && git commit -m "..." && git push -u origin HEAD`.
Read the full command before you click **Run**. A push publishes your code to GitHub, and you cannot easily
take it back on a shared branch. Never approve `git push --force` unless you are sure.

## 6. Open a pull request

```bash
gh pr create --fill          # title and text from your commits
gh pr view --web             # open it in the browser
```

Then merge it on GitHub, or with `gh pr merge`.

## 7. Next session

Get the latest code before you start:

```bash
cd ~/Projects/<repo>
git switch main && git pull
git switch -c zeus/<next-task>
```

The workspace stays registered in ZEUS. You do not need to add it again.

---

## Troubleshooting

| Problem | Fix |
|---|---|
| `fatal: could not read Username for 'https://github.com'` when ZEUS pushes | Run `gh auth setup-git`, then try again. |
| `Permission denied (publickey)` | The remote uses SSH but no key is loaded. Use HTTPS with gh: `git remote set-url origin https://github.com/cyb3rl00m/<repo>.git`, or load your key with `ssh-add` and restart ZEUS from that terminal. |
| `Not a registered workspace` | Add the folder in **Workspaces** first. |
| `Path is outside the workspace` | ZEUS only works inside the workspace folder. Add the other folder as its own workspace. |
| ZEUS ignores some folders | Folders in **Settings → Skipped folders** (`node_modules`, `build`, `.git`, …) are not listed or searched. git tools still see the whole repo. |
| ZEUS does not use any tools | Check that the chat has a workspace selected and that **Settings → Repo tools** is not set to Off. |
| A change card says **Outdated** | The file changed after the proposal. Ask ZEUS to propose it again. |
