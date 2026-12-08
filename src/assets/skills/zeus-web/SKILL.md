---
name: zeus-web
description: Build browser apps and canvas games in HTML/CSS/JavaScript (single-file or small projects). Load before writing front-end or game code.
---

# Web apps and canvas games

## Structure

- Single-file requests: one `index.html` with inline `<style>` and `<script>`, no external files or CDNs unless the user allows them.
- Wrap the code in an IIFE or a module. Group it in clear sections: constants, state, input, update, render, UI.
- `zeus_verify` checks inline scripts in `.html` files with `node --check` automatically.

## Canvas and games

- Size the canvas to the window and to `devicePixelRatio`; redo it on `resize`. Draw in world units and scale once.
- Game loop: `requestAnimationFrame` plus a fixed timestep (accumulator, 1/60 s), and clamp long frames (tab switches) to about 0.25 s. Never move objects by raw frame time.
- Input: handle keyboard (`e.code`, ignore `e.repeat` for one-shot actions), mouse and touch (`pointerdown`, swipes). Call `preventDefault()` on game keys so the page does not scroll.
- Buffer direction changes or jumps so fast key presses are not lost or applied twice.

## Browser pitfalls

- Audio: create or resume the `AudioContext` only after the first user gesture (autoplay policy). Add a mute toggle.
- `localStorage` can throw (private mode, `file://` in some browsers): wrap it in try/catch and fall back to memory.
- Pause the game on `visibilitychange` when the tab is hidden.
- Test at a small and a large window size, and with touch if the user wants mobile.

## Finishing

- Tell the user how to open it: `xdg-open index.html` (Linux) or `python3 -m http.server` for features that need a server.
- For GitHub Pages: a single `index.html` at the repo root works as-is.
