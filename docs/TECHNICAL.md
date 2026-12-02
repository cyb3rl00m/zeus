# ZEUS — local AI coding agent

ZEUS is a local coding assistant for CachyOS. It runs **Qwen3.8-27B** on your own PC
(Ryzen 5 3600X, RX 7600 8 GB, 16 GB RAM). Nothing goes to the cloud: no telemetry, no API keys.
The server listens only on `127.0.0.1`.

ZEUS can:

- chat with streaming answers, a Stop button and a live model status
- read uploaded PDF, DOCX, TXT, MD, JSON, CSV and source files
- work in a local Git repo: index it, search it, read files, show `git status` and `git diff`
- **propose** file edits. You see a diff and must approve each one before ZEUS writes the file
- run shell commands, such as tests, **only after you approve each one**
- keep all chats in SQLite, so they survive a restart

---

## 1. Engine: llama.cpp + Vulkan

ZEUS runs on one engine: **llama.cpp with the Vulkan backend**. Early versions also offered AirLLM. It streams every
layer from disk for every token: an estimated 20–120 s per token on this PC, plus ~115 GB of disk
per model, so it was removed in 1.3.

The main model is **Qwen3.8-27B** as a 4-bit GGUF
(`bartowski/Qwen3.8-27B-GGUF`, `IQ4_XS`, 15.5 GB):

- About 24 of the 64 layers run on the RX 7600 through Vulkan (Mesa RADV). This is the driver you already use, so nothing changes in your graphics setup.
- The remaining ~10 GB is memory-mapped from RAM.
- **Expected speed** (an estimate, not a measurement): **2–4 tokens/s** for output, faster for reading the prompt. RAM bandwidth is the limit.
- llama-server parses Qwen tool calls, so the agent tools work.

> Honesty note: ZEUS was built and tested in a cloud workspace. That workspace has no AMD GPU and cannot download from
> Hugging Face. The app was tested end to end there: backend, UI, agent tools, diffs, approvals, launcher and
> persistence. For that test, a stand-in `llama-server` (`tests/stub_llama_server.py`) spoke the real llama.cpp API.
> **Real Qwen3.8-27B inference, the GPU offload and all speed numbers are measured only on your PC**, by
> step 11 of the installer. The results go to `~/.local/share/zeus/install-report.md`.

---

### Models in the picker

Click the model name in the top bar to switch models. Switching
unloads the current model and loads the new one, which takes 10–60 s on llama.cpp.

| Model | File | Repo tools | Expected speed |
|---|---|---|---|
| Qwen3.8-27B | `IQ4_XS`, 15.5 GB | native tool calls | 2–4 tok/s (measured: 3.17) |
| DeepSeek-Coder-V2-Lite-Instruct | `Q4_K_M`, 10.4 GB | text protocol | estimate 12–25 tok/s: 16B MoE, 2.4B active per token |

**Repo tools per model.** Qwen's chat template has a native tool-call format, so llama.cpp parses its calls.
DeepSeek-Coder-V2-Lite's template has none, so ZEUS uses its own **text protocol**: the system prompt lists the tools
and the model writes `<tool_call>{"name": ..., "arguments": {...}}</tool_call>`. ZEUS hides these blocks from the
answer, validates them with the same checks as native calls, and sends results back as `<tool_result>` blocks. Edits
are still only proposals and commands still need your approval. A small model can write broken calls; ZEUS then
returns the error so the model can retry. The protocol is tested here against the stand-in server, not against the
real DeepSeek model: the installer's bench line "Tool calling (prompt)" checks that on your PC. Change the mode per
model in **Settings → Repo tools** (native, text protocol, off).

**DeepSeek tuning.** DeepSeek-Coder-V2-Lite is a mixture-of-experts model: the routed experts are ~92% of the file,
but each token uses only 6 of 64 per layer. ZEUS therefore puts every layer's attention, shared experts and KV cache
on the GPU (`gpu_layers: 99`) and keeps the routed experts of the first `cpu_moe` layers in RAM (llama-server
`--n-cpu-moe`). The installer sizes `cpu_moe` to your free VRAM (19 of 27 on an 8 GB card). Lower it if VRAM is
free, raise it if loading fails with an out-of-memory error. Sampling is tuned for code (temperature 0.2,
repeat penalty 1.05). The model has no native thinking mode, so **Plan before answering** (on by default) asks it to
reason in a `<think>` block, shown under "Reasoning", before it answers or calls tools.

DeepSeek's context is 8192 tokens. Older DeepSeek GGUFs use a large KV cache (about 2.3 GB at 8192 tokens), so
fewer of its layers fit on the GPU.

To work on a GitHub repository with ZEUS, see [CONNECT-GITHUB.md](CONNECT-GITHUB.md).

## 2. Architecture

```
KDE menu ─► launch-zeus.sh ─► uvicorn (FastAPI, 127.0.0.1:7860) ─► Engine interface
                                 │                                  └─ LlamaCppEngine → llama-server (Vulkan) :7861
   Firefox ◄── HTML/CSS/JS UI ◄──┤
                                 ├─ SQLite: chats, uploads, change proposals
                                 ├─ Workspace (path-jailed): index, search, read, git
                                 └─ Agent loop: model ⇄ validated tools ⇄ approvals
```

```
ZEUS/
├── install-zeus.sh          installer (12 steps, idempotent, logged)
├── launch-zeus.sh           start/reuse/stop backend, open browser
├── backend/zeus/
│   ├── main.py              REST API + SSE chat stream
│   ├── agent.py             tool loop, context budget, approvals
│   ├── tools.py             tool schemas + argument validation + execution
│   ├── workspace.py         path jail, indexing, search (ripgrep), git
│   ├── changes.py           proposals, diffs, apply with hash check + backup
│   ├── files.py             upload extraction (PDF/DOCX/text) + chunk selection
│   ├── db.py, config.py, sysinfo.py
│   └── engines/             base.py, llamacpp.py
├── frontend/                index.html, app.css, app.js, zeus.svg (no CDN, no external fonts)
├── scripts/bench.py         real inference test: tok/s, peak RAM/VRAM, leak check, tool-call check
└── tests/                   pytest suite (17 tests) + stub llama-server
```

**Model status is never faked.** The status shows *Loading model* until llama-server's `/health` returns 200.
A watchdog switches the status to *Error* if the server dies, for example from an out-of-memory kill. The error shows the last lines of the log.

**Streaming is real.** Tokens are forwarded from llama-server's SSE stream. Stop closes the HTTP request. llama-server then stops generating, and the partial answer is saved.

**Safety rules in code:**

- Every path is resolved with symlinks followed. Anything outside the workspace is refused.
- `/` and `$HOME` cannot be registered as workspaces.
- Nothing is ever deleted. ZEUS has no delete tool. "Remove workspace" only unregisters it.
- An edit applies only if the file's SHA-256 still matches the proposal. If it doesn't, the proposal is marked *stale*.
- Before ZEUS overwrites a file, it copies the original to `~/.local/share/zeus/backups/`.
- Commands block the agent until you click Run or Reject. They run in the workspace root with a timeout.
- Uploaded files are wrapped in `<untrusted_file>` tags. The model is told never to follow instructions inside them. Uploads are never executed.
- llama-server gets `PR_SET_PDEATHSIG`, so it cannot outlive the backend and keep holding memory.

---

## 3. Install

```bash
mkdir -p ~/Projects && cd ~/Projects
git clone https://github.com/cyb3rl00m/zeus.git   # creates ~/Projects/zeus
cd zeus
./install-zeus.sh                      # asks before sudo pacman and before the 15.5 GB download
```

Options:

- `--quant Q3_K_M` picks a smaller model if RAM is tight. Choices: Q4_K_M, Q4_K_S, IQ4_XS (default), IQ3_M, Q3_K_L, Q3_K_M, IQ3_XS.
- `--model-dir /mnt/nvme/zeus-models` stores the model on another drive.
- `--no-deepseek` skips the DeepSeek-Coder-V2-Lite download (10.4 GB).
- `--skip-model` skips all downloads. `--yes` answers every prompt with yes.

What the installer does:

1. Checks the OS and records CPU, GPU, driver, VRAM, ROCm, RAM, swap/zram and Python.
2. Adds missing packages with `pacman -S --needed`. It never uses `-Syu` or `sudo pip`, and it never replaces drivers.
3. Checks disk space **before** any download.
4. Creates a venv.
5. Builds the latest llama.cpp release (at least b10896) with `-DGGML_VULKAN=ON`.
6. Measures free VRAM and sets the number of GPU layers.
7. Downloads the model. The download resumes if interrupted.
8. Creates the database, the KDE menu entry and the icon.
9. Runs the test suite.
10. Runs **a real inference benchmark** with Qwen3.8-27B.

Re-running is safe: finished steps are skipped.

## 4. Launch

- Open the KDE menu and choose **ZEUS**. Right-click the entry for **Stop ZEUS**.
- From a terminal: `./launch-zeus.sh`, `./launch-zeus.sh --stop` or `./launch-zeus.sh --status`.
- If ZEUS is already running, the launcher reuses it and never starts a second backend.
- Loading the model takes about 30–90 s, mostly reading 15.5 GB from the SSD.

## 5. Using it

1. **Repo tab** → paste a repo path (e.g. `/home/you/Projects/myapp`) → **Add**.
2. Pick that workspace in the top bar's **Workspace** selector for the chat.
3. Ask, for example: "Find why `parse_config` crashes on empty files and propose a fix."
   - Each tool call shows up as a collapsible block.
   - Proposed edits show up as diff cards. Click **Apply** or **Reject**. The **Changes** tab lists them all.
   - If ZEUS wants to run a command, it waits for you to click **Run**.
4. **Thinking mode** is off by default. At ~3 tok/s, reasoning tokens cost minutes. You can turn it on in **System → Settings** for hard problems.

## 6. Configuration

All settings live in `~/.config/zeus/config.json`. Most can be changed in **System → Settings**; engine and model changes need **Restart engine**.

| Key | Default | Meaning |
|---|---|---|
| `active_model` | `qwen3.8-27b` | model loaded at start, set by the model picker |
| `models.<id>.*` | see `backend/zeus/config.py` | per-model `model_file`, `gpu_layers`, `ctx_size`, `tools` (`true` native, `"prompt"` text protocol, `false` off); missing keys fall back to the `llamacpp` section |
| `model_dir` | `~/.local/share/zeus/models` | where GGUF files are stored |
| `llamacpp.ctx_size` | 4096 | default context window in tokens. Raise it only after checking memory in the System tab |
| `llamacpp.extra_args` | `[]` | extra llama-server flags, e.g. `["--spec-type","draft-mtp"]` |
| `generation.*` | 1024 tokens, temp 0.6 | default answer length and sampling |
| `models.<id>.cpu_moe` | DeepSeek: set by the installer | MoE expert layers kept in RAM (`--n-cpu-moe`) |
| `models.<id>.temperature`, `thinking`, `repeat_penalty` | DeepSeek: 0.2, on (prompted), 1.05 | per-model sampling; missing keys use `generation.*` |
| `models.<id>.max_tokens` | Qwen: global (1024), DeepSeek: 3072 | answer length for that model. One reply must hold a whole file, so this sets the largest file ZEUS can write (about 70 lines per 1000 tokens). If a reply hits it, ZEUS stops and says so instead of retrying |
| `exclude_dirs` | .git, node_modules, build, dist, venvs, caches… | skipped when indexing and searching |
| `port` | 7860 | UI/backend port (llama-server uses 7861) |

### Moving models to an NVMe drive later

```bash
./launch-zeus.sh --stop
mv ~/.local/share/zeus/models/*.gguf /mnt/nvme/zeus-models/
# set "model_dir": "/mnt/nvme/zeus-models" in ~/.config/zeus/config.json (or via Settings)
./launch-zeus.sh
```

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
| Status "Error: Not enough free memory" | ZEUS refuses to start when the model can't fit in free RAM + VRAM, so the PC doesn't freeze. Close browser tabs or games, or install `--quant Q3_K_M`. |
| Status "Error: llama-server exited" | Read `~/.local/share/zeus/logs/llama-server.log`. If it says `out of memory` or `vk::...ErrorOutOfDeviceMemory`, lower `gpu_layers` by 4 and restart the engine. |
| Very slow (< 1 tok/s) | Check the System tab. If VRAM use did not rise after loading, the GPU isn't used: run `~/.local/share/zeus/llama.cpp/build/bin/llama-server --list-devices`. Also make sure zram isn't swapping heavily. |
| Installer fails at step 6 with `ui: unbound variable` | You ran an old copy of the installer (before 1.1.0). Update with `git pull` and check the version shown in step 1. |
| "Unknown model architecture" | The llama.cpp build is too old. Re-run `./install-zeus.sh`; it rebuilds if a newer tag exists. |
| No tool calls happen | Tools are active only when the chat has a workspace. Check **Settings → Repo tools** and the bench report line "Tool calling". |
| Port busy | Change `port` in the config. |
| Logs | `~/.local/share/zeus/logs/` holds `backend.log`, `llama-server.log` and `install-*.log`. |

## 8. Known hardware limits (16 GB RAM, RX 7600 8 GB)

- A 27B model does not fit in 8 GB of VRAM. About 60% of it runs from system RAM. Output speed is limited by DDR4 bandwidth to a few tokens/s, and long answers take minutes.
- Context is 4096 tokens by default. Large files are cut into excerpts, and the agent reads files in pieces.
- While ZEUS runs, about 10 GB of RAM holds model pages. Heavy apps running at the same time push pages out, which slows generation.
- Vision input (images) is not wired up. The model supports it, but it needs an extra projector file (`mmproj`) loaded next to the model, and this memory budget has no room for it.

## 9. Upgrading to 32 GB RAM

More RAM lets you run **bigger quants and longer context**. It does **not** make generation much faster, because RAM bandwidth stays the same. A 4-DIMM setup on the B450 may also run at a lower memory clock.

| Quant | File | Fits in 16 GB? | Fits in 32 GB? |
|---|---|---|---|
| IQ4_XS | 15.5 GB | yes (default) | yes |
| Q4_K_M | 17.4 GB | tight | yes |
| Q5_K_M | 20.9 GB | no | yes, better quality |
| Q6_K | 23.9 GB | no | yes, but ~25% slower |

After the upgrade:

```bash
./launch-zeus.sh --stop
./install-zeus.sh --quant Q5_K_M     # downloads only the new file; old one stays
```

Then raise `llamacpp.ctx_size` to 8192 in Settings. Check RAM in the System tab before going higher.
A larger GPU, not more RAM, is what makes 27B fast.

## 10. Tests

```bash
~/.local/share/zeus/venv/bin/python -m pytest -q tests     # app: API, agent, diffs, approvals, uploads, launcher
~/.local/share/zeus/venv/bin/python scripts/bench.py        # real model: speed, memory, leaks, tool calls
```
