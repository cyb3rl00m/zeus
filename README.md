# ZEUS

A local AI coding assistant for Linux. ZEUS runs an open model on your own PC and works on your Git repositories:
it reads and searches code, explains it, finds bugs and proposes fixes as diffs that you approve or reject.
Nothing leaves your computer. No account, no cloud, no telemetry.

![ZEUS finding a bug and proposing a fix](docs/screenshots/chat.png)

## Features

- **Chat** with streaming answers, saved conversations and file uploads (PDF, DOCX, TXT, code).
- **Repo tools**: the model lists, reads and searches files and checks `git status` / `git diff` on its own.
- **Reviewed edits**: every file change is a diff card. Nothing is written until you click **Apply**, and the
  old file is backed up first.
- **Approved commands**: tests or builds run only after you see the exact command and click **Run**.
- **Model picker**: switch between Qwen3.8-27B and DeepSeek-Coder-V2-Lite from the top bar.
- **Safe by design**: ZEUS only touches files inside the workspace you added, listens only on `127.0.0.1`, and
  never deletes repositories.

| Model | Download | Best for | Speed on the reference PC |
|---|---|---|---|
| Qwen3.8-27B (`IQ4_XS`) | 15.5 GB | Harder bugs, multi-step agent work | ~3 tokens/s (measured) |
| DeepSeek-Coder-V2-Lite-Instruct (`Q4_K_M`) | 10.4 GB | Fast answers, quick edits | estimated 12–25 tokens/s (not yet measured) |

## Compatibility

| | Supported |
|---|---|
| **OS** | Arch-based Linux with `pacman`. Built and tested on **CachyOS**. Arch Linux and EndeavourOS should work, but are untested. |
| **GPU** | AMD Radeon through Vulkan (Mesa RADV). Tested on an **RX 7600 (8 GB)**. No ROCm or CUDA needed. NVIDIA and Intel GPUs are not supported by the installer; ZEUS then falls back to the CPU, which is much slower. |
| **RAM** | 16 GB minimum. Qwen3.8-27B uses about 10 GB of RAM next to the GPU. 32 GB makes it faster. |
| **Disk** | About 30 GB free (both models plus the llama.cpp build). |
| **Desktop** | Built for KDE Plasma. The menu entry follows the freedesktop standard, so it also shows in other desktops. The UI opens in your browser (Firefox by default). |
| **Python** | The system Python 3 is used only to create ZEUS's own virtual environment. Nothing is installed system-wide with pip. |

Reference PC: Ryzen 5 3600X, RX 7600 8 GB, 16 GB DDR4, NVMe SSD, CachyOS KDE.

## Install

```bash
mkdir -p ~/Projects && cd ~/Projects
git clone https://github.com/cyb3rl00m/zeus.git
cd zeus
./install-zeus.sh
```

The installer asks before every `sudo pacman` and before each large download. It:

1. checks your OS, CPU, GPU, RAM and disk space,
2. installs missing build packages (only adds, never removes),
3. builds llama.cpp with Vulkan in `~/.local/share/zeus/`,
4. sets how many model layers go on your GPU, based on your free VRAM,
5. downloads both models from Hugging Face,
6. adds **ZEUS** to your application menu,
7. runs the test suite and a real speed test, and writes the results to `~/.local/share/zeus/install-report.md`.

Options: `--no-deepseek` skips the DeepSeek download, `--skip-model` skips all downloads, `--yes` answers every
question with yes. Re-running the installer is safe and keeps your chats and settings.

**Update:** `git pull`, then `./install-zeus.sh` again.

## Use

Start ZEUS from the application menu, or:

```bash
./launch-zeus.sh          # start and open the browser
./launch-zeus.sh --status # is it running?
./launch-zeus.sh --stop   # stop it and free the memory
```

1. Open **Workspaces** in the sidebar, paste the path of a local Git repository and click **Add**.
2. Start a new chat and pick that repository in the workspace selector in the top bar.
3. Ask in plain language: "Explain how this repo is structured", "The app crashes when the config is empty, find
   the cause and fix it", "Write tests for `store.py`".
4. Review proposed changes in the **Changes** panel and click **Apply** or **Reject**.
5. Commit and push with git as usual. To work on a GitHub repository, see
   [docs/CONNECT-GITHUB.md](docs/CONNECT-GITHUB.md).

![Model picker](docs/screenshots/models.png)

![Repository overview with code search and git status](docs/screenshots/repo.png)

Tune the context size, GPU layers, answer length and repo-tool mode per model in **Settings**. Answer length sets
the biggest file ZEUS can write in one go (about 70 lines per 1000 tokens): Qwen 1024 by default, DeepSeek 3072.
If a reply is cut off, ZEUS tells you instead of retrying. Loading the
first model takes 10–60 seconds.

## Good to know

- A 27B model is too big for 8 GB of VRAM, so most of it runs from system RAM. Long answers take minutes on Qwen.
  Use DeepSeek when you want speed.
- Close heavy apps (games, many browser tabs) while ZEUS answers: they push the model out of RAM.
- DeepSeek-Coder-V2-Lite has no built-in tool-call format. ZEUS gives it tools through its own text protocol,
  which is less reliable than Qwen's native tool calls.

## More

- [docs/TECHNICAL.md](docs/TECHNICAL.md): architecture, configuration keys, troubleshooting, tests and benchmarks.
- [docs/CONNECT-GITHUB.md](docs/CONNECT-GITHUB.md): working on a GitHub repository with ZEUS.

## License

[MIT](LICENSE)
