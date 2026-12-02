"""Real memory numbers from /proc and the amdgpu sysfs interface (no vendor tools needed)."""
from pathlib import Path

GB = 1024 ** 3


def meminfo() -> dict:
    out = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        k, v = line.split(":", 1)
        out[k] = int(v.split()[0]) * 1024
    return {"ram_total": out.get("MemTotal", 0), "ram_available": out.get("MemAvailable", 0),
            "swap_total": out.get("SwapTotal", 0), "swap_free": out.get("SwapFree", 0)}


def vram() -> dict:
    """Largest amdgpu card. Returns zeros when no AMD GPU is visible."""
    best = {"vram_total": 0, "vram_used": 0, "gpu": None}
    for dev in Path("/sys/class/drm").glob("card[0-9]*/device"):
        t, u = dev / "mem_info_vram_total", dev / "mem_info_vram_used"
        try:
            total, used = int(t.read_text()), int(u.read_text())
        except (OSError, ValueError):
            continue
        if total > best["vram_total"]:
            best = {"vram_total": total, "vram_used": used, "gpu": dev.parent.name}
    return best


def proc_mem(pid: int | None) -> dict:
    if not pid:
        return {}
    try:
        st = Path(f"/proc/{pid}/status").read_text()
    except OSError:
        return {}
    vals = {l.split(":")[0]: int(l.split()[1]) * 1024 for l in st.splitlines()
            if l.startswith(("VmRSS", "VmHWM", "RssAnon", "RssFile"))}
    return {"rss": vals.get("VmRSS", 0), "peak_rss": vals.get("VmHWM", 0),
            "rss_anon": vals.get("RssAnon", 0), "rss_file": vals.get("RssFile", 0)}


def snapshot(pid=None) -> dict:
    return {**meminfo(), **vram(), "engine_process": proc_mem(pid)}
