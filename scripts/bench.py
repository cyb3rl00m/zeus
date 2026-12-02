#!/usr/bin/env python3
"""Real inference test for the configured engine: load, short + long generations, tool-call check,
peak RAM/VRAM, tokens/s, and a memory-leak check across requests. Appends results to a Markdown report.
Usage: bench.py [--report FILE] [--long 512]"""
import argparse
import asyncio
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from zeus import agent, config as C, sysinfo, tools  # noqa: E402
from zeus.engines import make_engine  # noqa: E402

GB = 1024 ** 3


async def main(a):
    cfg = C.load()
    if a.model:
        cfg["active_model"] = a.model
    eng = make_engine(cfg)
    peak = {"vram": 0, "ram_used": 0}
    base = sysinfo.snapshot()

    async def sampler():
        while True:
            s = sysinfo.snapshot()
            peak["vram"] = max(peak["vram"], s["vram_used"])
            peak["ram_used"] = max(peak["ram_used"], s["ram_total"] - s["ram_available"])
            await asyncio.sleep(0.25)

    samp = asyncio.create_task(sampler())
    out, t0 = [], time.time()
    await eng.start()
    while eng.state == "loading":
        await asyncio.sleep(0.5)
    load_s = time.time() - t0
    if eng.state != "ready":
        out.append(f"- **Inference: FAILED to load** — {eng.error}")
        return out, False
    out.append(f"- Model `{C.profile(cfg)['label']}`, engine `{eng.name}` ready in {load_s:.0f} s")
    gen = dict(cfg["generation"], thinking=False)

    async def ask(prompt, max_tokens, tool_list=None, system=None):
        text, calls, stats = "", [], {}
        t = time.time()
        msgs = ([{"role": "system", "content": system}] if system else []) + [{"role": "user", "content": prompt}]
        async for ev in eng.chat(msgs, tool_list, dict(gen, max_tokens=max_tokens)):
            if ev["type"] == "content":
                text += ev["text"]
            elif ev["type"] == "tool_calls":
                calls = ev["calls"]
            elif ev["type"] == "done":
                stats = ev["stats"]
        return text, calls, stats, time.time() - t

    ok, rss = True, []
    for i, p in enumerate(["Reply with exactly: ZEUS ONLINE", "Write a Python function that reverses a string.",
                           "What is 17 * 23? Answer with the number only."]):
        text, _, st, dt = await ask(p, 128)
        rss.append(sysinfo.proc_mem(eng.pid).get("rss_anon", 0))
        good = bool(text.strip())
        ok &= good
        out.append(f"- Request {i + 1}: {'OK' if good else 'EMPTY'} — {st.get('tokens')} tokens, "
                   f"{(st.get('tok_per_s') or 0):.2f} tok/s gen, {(st.get('prompt_tok_per_s') or 0):.1f} tok/s prompt, "
                   f"{dt:.1f} s. Output: `{text.strip()[:80].replace(chr(10), ' ')}`")
    text, _, st, dt = await ask("Explain in detail how a hash map works, with a Python example.", a.long)
    out.append(f"- Long generation ({a.long} max): {st.get('tokens')} tokens at {(st.get('tok_per_s') or 0):.2f} tok/s, {dt:.0f} s")
    if eng.tool_mode:
        q = "Use the read_file tool to read README.md. Do not answer in text."
        if eng.tool_mode == "native":
            _, calls, _, _ = await ask(q, 256, tools.SCHEMAS)
        else:
            text, _, _, _ = await ask(q, 256, system="You are a coding assistant." + agent.prompt_tools_text())
            calls = agent.parse_tool_calls(text)
        valid = []
        for c in calls:
            try:
                if c.get("error"):
                    raise tools.ToolError(c["error"])
                tools.validate(c["name"], c["arguments"])
                valid.append(c["name"])
            except tools.ToolError as e:
                out.append(f"- Tool call rejected by validator: {e}")
        out.append(f"- Tool calling ({eng.tool_mode}): {'OK — ' + ', '.join(valid) if valid else 'NO valid tool call produced'}")
    rss.append(sysinfo.proc_mem(eng.pid).get("rss_anon", 0))
    growth = (rss[-1] - rss[0]) / 1024 ** 2
    out.append(f"- Engine anonymous memory across requests: {', '.join(f'{r / GB:.2f}' for r in rss)} GB "
               f"(growth {growth:+.0f} MB{' — possible leak' if growth > 300 else ''})")
    pm = sysinfo.proc_mem(eng.pid)
    out.append(f"- Peak system RAM used: {peak['ram_used'] / GB:.1f} GB of {base['ram_total'] / GB:.1f} GB "
               f"(before load: {(base['ram_total'] - base['ram_available']) / GB:.1f} GB); llama-server peak RSS "
               f"{pm.get('peak_rss', 0) / GB:.1f} GB (includes mmap'd model pages)")
    out.append(f"- Peak VRAM used: {peak['vram'] / GB:.2f} GB of {base['vram_total'] / GB:.2f} GB "
               f"(before load: {base['vram_used'] / GB:.2f} GB) — GPU offload {'ACTIVE' if peak['vram'] - base['vram_used'] > 0.5 * GB else 'NOT observed'}")
    samp.cancel()
    await eng.stop()
    return out, ok


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--report")
    ap.add_argument("--long", type=int, default=512)
    ap.add_argument("--model", help="model id from config (default: active model)")
    a = ap.parse_args()
    lines, ok = asyncio.run(main(a))
    text = f"\n## Inference test — {time.strftime('%Y-%m-%d %H:%M')}\n" + "\n".join(lines) + "\n"
    print(text)
    if a.report:
        with open(a.report, "a") as f:
            f.write(text)
    sys.exit(0 if ok else 1)
