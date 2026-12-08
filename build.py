#!/usr/bin/env python3
"""Build install.sh from src/install.template.sh + src/assets + src/zeus_tools.py.
Edit the files in src/, then run: python3 build.py"""
from pathlib import Path

root = Path(__file__).parent
src = root / "src"
a = src / "assets"
tpl = (src / "install.template.sh").read_text()


def body(path: Path, delim: str) -> str:
    text = path.read_text().rstrip("\n")
    assert delim not in text, f"{delim} inside {path}"
    return text


skills = []
for d in sorted((a / "skills").iterdir()):
    delim = f"ZEUS_EOF_SKILL_{d.name.upper().replace('-', '_')}"
    skills.append(f'  put_file "$OC_DIR/skills/{d.name}/SKILL.md" 644 <<\'{delim}\'\n'
                  f"{body(d / 'SKILL.md', delim)}\n{delim}")

out = (tpl.replace("@@ZEUS_TOOLS_PY@@", body(src / "zeus_tools.py", "ZEUS_EOF_TOOLS"))
          .replace("@@ZEUS_CONF@@", body(a / "zeus.conf", "ZEUS_EOF_CONF"))
          .replace("@@ZEUS_SERVER@@", body(a / "zeus-server", "ZEUS_EOF_SERVER"))
          .replace("@@ZEUS_LAUNCHER@@", body(a / "zeus", "ZEUS_EOF_LAUNCHER"))
          .replace("@@ZEUS_MD@@", body(a / "ZEUS.md", "ZEUS_EOF_RULES"))
          .replace("@@ZEUS_PRO@@", body(a / "PRO.md", '"""'))
          .replace("@@SKILLS@@", "\n".join(skills)))
assert "@@" not in out, "unreplaced placeholder"
(root / "install.sh").write_text(out)
(root / "install.sh").chmod(0o755)
print("wrote install.sh", len(out.splitlines()), "lines")
