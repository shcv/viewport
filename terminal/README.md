# The terminal

`vp` runs your shell, or another program given as `vp PROGRAM ...`, in tabs and splits.

```bash
tools/get-terminal-library.sh   # once: builds libghostty-vt, downloads Zig 0.17 for it
terminal/build.sh --release     # → target/release/vp
terminal/build.sh --test && target/debug/vp-test
```

| Keys | |
|---|---|
| Ctrl+Shift+T, Ctrl+Shift+W | new tab, close this terminal |
| Ctrl+Shift+O, Ctrl+Shift+E | split beside, split below |
| Ctrl+Tab, Ctrl+PageUp/PageDown | other tab |
| Ctrl+Alt+arrows | other split |
| Ctrl+Shift+C, Ctrl+Shift+V | copy, paste |
| Shift+PageUp/PageDown | scroll |
| Ctrl+plus, minus, 0 | text size |
| Ctrl+Shift+L | light or dark |

Two clicks select a word and three a line. Hold Shift to select in a program that uses the mouse.
`vp --picture FILE PROGRAM ...` writes a PNG of the program's screen without opening a window.
