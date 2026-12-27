# The terminal

`vp` runs your shell, or another program given as `vp PROGRAM ...`, in tabs and splits.

```bash
tools/get-terminal-library.sh   # once: builds libghostty-vt, downloads Zig 0.17 for it
terminal/build.sh --release     # → target/release/vp
terminal/build.sh --test && target/debug/vp-test
```

## Keys

Ctrl+Shift+P lists all commands with their keys. These are kitty's keys, or Ghostty's where kitty has none.

| Keys | |
|---|---|
| Ctrl+Shift+T, Ctrl+Shift+Q, Ctrl+Shift+N | new tab, close tab, new window (all in the folder you are in) |
| Ctrl+Shift+Enter, Ctrl+Shift+O, Ctrl+Shift+D | split along the longer side, to the right, downwards |
| Ctrl+Shift+W | close this terminal |
| Ctrl+Tab, Ctrl+Shift+Left/Right, Alt+1 to 9 | other tab |
| Ctrl+Shift+, and . | move the tab |
| Ctrl+Alt+arrows, Ctrl+Shift+[ and ] | other split |
| Ctrl+Alt+Shift+arrows, Ctrl+Alt+Enter | move the divider, enlarge this split |
| Ctrl+Shift+C, Ctrl+Shift+V, Shift+Insert | copy, paste, paste what was selected last |
| Ctrl+Shift+F | search: Enter goes up, Shift+Enter down |
| Ctrl+Shift+E | open a link by the letters on it |
| Ctrl+Shift+Z, Ctrl+Shift+X | previous and next prompt |
| Ctrl+Shift+G, Ctrl+Shift+H | the last output, or everything, in `less` |
| Shift+PageUp/PageDown, Ctrl+Shift+Up/Down | scroll |
| Ctrl+plus, minus, 0 | text size |
| Ctrl+Shift+F2, Ctrl+Shift+F5 | edit the settings, read them again |
| Ctrl+Shift+F11, Ctrl+Shift+Delete | full screen, reset |
| Ctrl+Shift+B | between an app and the lines behind it |

## Pointer

Two clicks select a word and three a line; with Alt a drag selects a rectangle. What is selected can be pasted with the
middle button. Ctrl+click opens a link. Hold Shift to select in a program that uses the mouse. Two clicks on a tab rename it, a
drag moves it, and the middle button closes it.

## Settings

`~/.config/viewport/terminal.conf` has a `name = value` on each line, with Ghostty's names:

```
font-family = JetBrains Mono
font-size = 13
theme = dark:Nord,light:GitHub Light
copy-on-select = clipboard
notify-on-command-finish = unfocused
keybind = ctrl+shift+y=new_tab
keybind = ctrl+shift+w=unbind
```

- Themes are files of Ghostty's kind in `~/.config/viewport/themes` or `~/.config/ghostty/themes`, or those that Ghostty
  installed. None come with it.
- A setting that is not known, or has a wrong value, is named at the top of the window. The others still count.
- `time-zone = Europe/Berlin` and `time-format = 12h` or `24h` are for times in tables and in apps. Without them they are the
  system's.
- All names are in `config.zig`, and all commands for `keybind` in `actions.zig`.

## Apps

`vp run` runs an app that is a WebAssembly module, from a file or an https address. The app can do nothing by itself but show its page. For
files, a camera or the network it has to ask, and you choose what it gets: the real thing, something else, or nothing.

```bash
vp info app.wasm                 # what it says about itself, who signed it, and what it wants
vp run app.wasm                  # asks, with the most careful choices filled in
vp run --dir ~/notes app.wasm    # it may read this folder; with ~/notes,write also change it
vp run --camera cat.png --yes app.wasm
```

- For a camera it can get a color, a picture, a video, a real camera, or what a command writes. It cannot tell which.
- *Permissions* in the bar above the app changes that at any time.
- It only runs on Linux so far, and needs `vp-module` beside `vp`, ffmpeg for pictures and cameras, and curl for the network.
- If your choices together let it send your files to someone, it says so beside *Run*.
- `examples/journal` is such an app, and `specs/modules.md` says how it all works. `vp pack` and `vp sign` make the file.

Programs can offer an app too, also over SSH. It runs here, beside you, and talks to the program there:

```bash
ssh -t server viewport-monitor               # examples/monitor, one file that has both parts
ssh -t server vp-offer app.wasm -- ./server  # any app and command; terminal/build.sh --offer makes vp-offer
```

## Tables and trees

`vp show` shows JSON, CSV or an Isoform snapshot as a table to sort and filter, or as a tree to open, among the other lines:

```bash
docker ps --format json | vp show
vp show disks.csv --size used --bar percent --sort -used
git diff | vp show
tail -f log.jsonl | vp show --live
vp show --every 2 docker ps --format json
```

- In another terminal, in tmux and into a file or pipe it writes plain text in columns, so it can stay in scripts.
- The right button copies a row, as text or JSON, or all rows. Escape goes back to the shell, and so does typing.
- To see all diffs of git this way: `git config --global pager.diff 'vp show'`, and `pager.show` too. In other terminals they
  stay plain text, all at once.
- `--live` shows rows as they come, and `--every` runs a command again and again. End both with Ctrl+C. What they showed stays.
- `--brief` is for agents and others who pay for every word: 20 rows and a summary.
- Times are in your time zone. In files and pipes they are in UTC.
- Over SSH it needs `vp-show` on the other computer, one file without dependencies: `terminal/build.sh --show`.
- At most 4 MB are sent. Of more, the first rows are shown, after sorting, and it says how many there are.
- Other programs can do the same. `specs/architecture.md` §6.6 has the format, and `examples/report` its own layout.

## Shells

zsh and bash get a few lines of ours when they start, without a change to your files, so that prompts can be found
(`shell/`). fish does this by itself. `shell-integration = none` turns it off.

## Not there yet

A drop-down terminal, see-through or blurred backgrounds, custom shaders, control by scripts, saved sessions, broadcasting
keys, selecting by words while dragging, ligature settings, and color fonts of the COLR kind. Folders of new tabs, names of
running programs and the question before closing need Linux or, for the last, macOS.

`vp --picture FILE PROGRAM ...` writes a PNG of the window without opening one. `--action NAME`, `--key NAME` and `--type TEXT` before the
program are done first.
