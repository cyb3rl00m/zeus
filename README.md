# ⚡ ZEUS

**A fully local AI coding agent for Linux.** No cloud model, no subscription, no API keys.
ZEUS runs Qwen4-35B-A3B on your own GPU through llama.cpp and drives it with OpenCode,
plus a set of tools that help a small local model write better code: code search, a repo map,
a one-call verifier, LSP-powered code navigation, docs lookup and web search.

ZEUS can read and change your projects, run your tests, and push to GitHub, open pull requests
and publish releases.

## What you get

| Part | What it does |
|---|---|
| **llama.cpp** (Vulkan, built from source) | Runs the model on AMD, NVIDIA or Intel GPUs. Auto-fits the model into your VRAM, multi-token prediction for speed. |
| **Qwen4-35B-A3B** | Mixture-of-experts model: 35B parameters, only 3B active per token, so it runs on an 8 GB GPU plus RAM. |
| **OpenCode V2** | The agent harness: terminal UI (`zeus`) and browser UI (`zeus web`). |
| **3 modes** | `zeus-lightning` (low thinking, fast), `zeus` (default), `zeus-pro` (maximum thinking, professional debugging method, vision). Switch with **Shift+Tab**. |
| **Visual tests** | `zeus-pro` takes headless-browser screenshots of your UI or game and looks at them. Turn it on with `/vision on` inside OpenCode (or `zeus vision on`). The image encoder runs on the CPU, so it costs no VRAM, but ~15% speed while on. |
| **zeus-tools** (MCP) | `code_search`: hybrid keyword + embedding search (RAG). `repo_map`: files and their symbols. `verify`: runs lint, type checks, builds, tests and HTML script checks in one call. |
| **Serena** | Language-server tools: find symbols and references, rename safely, per-file diagnostics. |
| **Context7 + web search** | Up-to-date library docs and free keyless web search, so ZEUS looks things up instead of guessing. |
| **Rules + 7 skills** | Search before acting, small edits, verify everything, PLAN.md as long-term memory. Skills: plan, debug, tests, refactor, new project, web apps/games, ship to GitHub. |
| **GitHub** | `gh` login. ZEUS can commit, push, open PRs and publish releases. Force-push and repo deletion are blocked. |

## Requirements

- **Linux** with systemd: Arch / CachyOS / Manjaro / EndeavourOS, Debian / Ubuntu / Mint / Pop!_OS, or Fedora.
- **GPU** with a working Vulkan driver and **8 GB VRAM or more** (AMD: Mesa RADV, NVIDIA: proprietary driver, Intel Arc: Mesa).
- **RAM**: 32 GB recommended, 24 GB minimum (uses a smaller quant).
- **Disk**: about 50 GB free (models are ~40 GB).
- A GitHub account (optional, for pushing).

## Install

```sh
git clone https://github.com/cyb3rl00m/zeus.git
cd zeus
bash install.sh
```

The installer asks for your sudo password (system packages only), logs you in to GitHub in the browser,
builds llama.cpp (5-15 minutes) and downloads the models (~40 GB). It tunes the settings to your PC:
CPU cores, GPU memory and RAM. If it stops, fix the error and run it again: it resumes.

Works from bash, zsh or fish: always start it with `bash install.sh`.

## Use

```sh
cd ~/Projects/my-app
zeus
```

The first start loads the model (1-3 minutes). Then describe a task. Good habits:

- **Pick the mode** with Shift+Tab: Lightning for small apps and simple edits, `zeus` for real features,
  `zeus-pro` for hard bugs and design. Lightning and `zeus` are told to hand stubborn problems to Pro.
- **Big tasks**: ZEUS writes `PLAN.md` first (goal, decisions, checklist). Then send
  `Do the next unchecked step in PLAN.md.` one step at a time.
- **New session per feature** (Ctrl+X then N). ZEUS continues from PLAN.md, and a fresh context is faster.
- `@review` checks your changes, `@zeus-ship` publishes to GitHub.

| Command | What it does |
|---|---|
| `zeus [dir]` | Start the model if needed and open ZEUS in a folder |
| `zeus web` | Browser UI (upload images when using `zeus-pro`) |
| `zeus on` / `zeus off` | Load / unload the model (frees RAM and VRAM, e.g. for gaming) |
| `zeus restart` | Reload after changing settings |
| `zeus vision on\|off` | Let zeus-pro read screenshots (also `/vision on\|off` inside OpenCode) |
| `zeus status` / `zeus logs` | Server state / live logs |
| `zeus bench` | Quick speed test |
| `zeus stats [since]` | Speed summary of real work, e.g. `zeus stats 14:00` |
| `zeus config` | Edit settings (`~/.config/zeus/zeus.conf`) |
| `zeus update` | Rebuild llama.cpp from the latest source |
| `zeus update-models` | Download the models named in the settings |

## Performance and tuning

Measured on a Ryzen 5 3600X, Radeon RX 7600 (8 GB) and 32 GB DDR4:

- prompt reading: ~185 tokens/s, writing: ~15-18 tokens/s
- a small single-file game (Snake, ~380 lines) with `zeus-lightning`: about 10 minutes from prompt to pushed repo
- a large game with a full test harness (~1,400 lines) with `zeus`: hours. Most of the time is the model thinking, so use Lightning where it is good enough.

Tips:

- **Keep VRAM free.** A completely full GPU makes ZEUS several times slower. On 8 GB cards the installer
  runs the image encoder and embeddings on the CPU and keeps 2 GB free (`ZEUS_EXTRA_ARGS="-fitt 2048"`).
  Check with `cat /sys/class/drm/card*/device/mem_info_vram_used` (AMD).
- Measure every change with `zeus bench` and `zeus stats`.
- Larger batches (`-ub 2048 -b 2048`) helped prompt speed but halved writing speed on an 8 GB card.

## Privacy

The model, your code and the code index stay on your PC. Online only when used: web search (TinyFish),
library docs (Context7), GitHub, and downloads during install and updates. Serena's usage reporting is turned off.

## Uninstall

```sh
bash uninstall.sh
```

Removes everything ZEUS installed (models, build, tools, configs, app entry), restores files it replaced,
and asks before removing system packages it added. Your projects and GitHub login stay.

## Tested on

| Distro | Status |
|---|---|
| CachyOS (KDE, AMD RX 7600) | ✅ Daily use |
| Other Arch-based | Should work (same packages) |
| Debian / Ubuntu / Mint / Pop!_OS | Supported by the installer, not yet tested. Needs a release that ships `glslc` (Ubuntu 23.04+, Debian 13+). |
| Fedora | Supported by the installer, not yet tested |
| NVIDIA / Intel GPUs | Should work through Vulkan, not yet tested |

Bug reports and test results from other systems are welcome: open an issue.

## Development

`install.sh` is generated. Edit the files in `src/`, then rebuild:

```sh
python3 build.py
```

- `src/install.template.sh`: the installer
- `src/zeus_tools.py`: the MCP server (`python3 src/zeus_tools.py --selftest` runs its self-test)
- `src/assets/`: launcher, server script, settings, rules (`ZEUS.md`) and skills

## Credits

[llama.cpp](https://github.com/ggml-org/llama.cpp) ·
[OpenCode](https://opencode.ai) ·
[Qwen](https://huggingface.co/Qwen) ·
[Serena](https://github.com/oraios/serena) ·
[Context7](https://context7.com) ·
[uv](https://github.com/astral-sh/uv)

## License

MIT. See [LICENSE](LICENSE). The model, llama.cpp, OpenCode and the other tools have their own licenses.
