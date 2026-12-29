# App Modules and What They May Do

Built 2026-12-27 and 28, on Linux. What an app is, and why grants belong to a publisher, a name and a server, is in
[architecture.md](./architecture.md) §6.4. This is how it works.

## 1. The parts

```
terminal pane ←socket→ vp APP ←two pipes→ vp-module (one app)
                       bar, questions,      the module, locked in
                       grants, providers
```

- **`vp APP`** is the shell of that one app, and an ordinary Viewport app itself. It loads the module, asks the user, draws
  a bar above the app, and shows the app's page inside its own (`Proxy.mount`, [remote.md](./remote.md)). So the app cannot draw over the bar
  or the questions, whatever it sends.
- **`vp-module`** runs the module in a process of its own. After it has read the module, and mapped its code if there is some, it
  locks itself in with seccomp. Any system call but reading and writing its two pipes, the clock and plain memory ends the process: no
  files, no network, no processes, no new memory that can be run. It starts with an empty environment.
- **`vp-compile`** makes that code before a module first runs. It is locked in the same way, and only reads a module and writes code.
- **The module** can send messages, ask for its next turn, and read a clock of whole milliseconds and the date. Nothing else.

**Decision: a grant is an answer, not an import.** The earlier text said that a capability is an import that exists only if it
was granted. Now the module *asks by name*, in a message, and `vp` answers. So:

- what is behind a name can be changed while the app runs;
- a refusal is an ordinary answer that every app has to deal with, and not a module that does not load;
- the process with the untrusted code holds no file, socket or device, so a hole in the engine gives nothing by itself.

Rejected: WASI, since its imports are fixed at the start and each one is more code inside the locked process.

**Decision (2026-12-28): modules are compiled ahead, and not while they run.** Compiling while running needs memory that can be
written and run after a stranger's code has started. Compiled ahead, the code is mapped before the lock and nothing can be added to it.

- `vp` keeps the code in `~/.cache/viewport/code`, up to 1 GB, by the hash of the module and which build of the compiler it is
  (`terminal/code.zig`). Code never comes from elsewhere: a package has none, and one that says so would be ignored.
- A first start waits up to 3 seconds for it, and then runs the module in the interpreter (wasmi) while the compiler goes on for the next
  time. The interpreter also runs what cannot be compiled, or whose code does not fit this processor. Both take the same modules: SIMD, but
  no threads, 64-bit memory, several memories, tail calls or garbage collection.
- A mistake in the compiler can let a module out of the limits of WebAssembly. It is then still behind the lock, which therefore matters more
  than before. The compiler had several critical ones in 2026, so look at its advisories before each release.
- Measured on one computer, with the limit on steps: a JPEG of 12 megapixels 93 ms instead of 1.2 s, a PNG 87 ms instead of 1.4 s, eight pages of PDF 50 ms
  instead of 560 ms, and 35 ms with SIMD. Compiling takes 0.1 s for `picture` and 0.35 s for `pdf` on 16 threads, and 1 and 3.4 s on one.

**Wasmtime is a first choice, not a lasting one** (owner: "Long term it would be good to move away from wasmtime, but we can use it for now"). So only
`module/compile/`, `module/run/src/compiled.rs` and `module/settings.rs` know it. For all others there is a program that turns a module into a file, and one that
runs such a file or says that it cannot. Version 48 has long support.

## 2. Wants, interfaces and providers

An app says what it wants in its `app.json`: a name of its own, an interface, and why.

```json
{ "name": "Journal", "version": "1.0", "publisher": "...", "about": "...",
  "wants": [ { "name": "mirror", "interface": "camera", "why": "Shows you while you write", "optional": true } ] }
```

**Anything that satisfies an interface will do** (owner, 2026-12-27). The app cannot tell what is behind a name.

| Interface | What it can get | Usual |
|---|---|---|
| `files` | `own` (a folder only for this app, kept), `temporary`, `folder:PATH`, `folder:PATH,write`, `none` | `own` |
| `camera` | `color:#rrggbb`, `file:PATH` (a picture, or a video again and again), `device:/dev/video0`, `command:LINE`, `none` | `none` |
| `net` | `server` (only where the app came from), `hosts:a,b`, `internet`, `replies:FOLDER`, `none` | `server` if there is one |
| `program` | `offered` (the program that offered the app, §7), `command:LINE`, `none` | `offered` if there is one |

| `content` | `given` (the file that the user named after the app, or that a host has it show, §8), `file:PATH`, `none` | `given` if there is one |

An interface that this version does not know gets nothing, and the question says so.

**Flags:** `--grant NAME=PROVIDER`, or `--dir`, `--camera`, `--net`, `--program` and `--file` for the only want of that kind. A path, a color, an address
or `any` works without the word before the colon. `--yes` gives the usual without asking, and `--ask` always asks.

### The questions

If a want is answered neither by a flag nor by an earlier choice, the sheet comes up before the app runs. It is the same for files,
addresses, and later links. It shows what the app is called, where it is from, who signed it, each want with the app's own reason
in quotes, and a list of everything that it could get. What the app says about itself is always marked as such.

- The usual choice is filled in, so one press runs the app, and that press gives away nothing of the user's.
- If the choices together let the app send something of the user's to someone else, it says so beside *Run*: "Together this lets it send
  everything in ~/notes to words.example." That counts folders and real cameras on one side, and servers and the app's own program on
  the other. It is said and not forbidden, since the user may want just that.
- *Run* does nothing in the first half second, so that a key or click meant for something else is no answer.
- *Permissions* in the bar opens the same sheet while the app runs. What is changed counts from the next request on.
- If the app asks for something it did not get, the bar says so. No window comes up: an app must not be able to nag.
- While a real camera is on, the bar says so.

An app that wants nothing runs at once.

### What is remembered

`~/.local/share/viewport/apps/HASH/` has `grants.json` and, in `data`, the app's own folder. HASH is of the publisher's key, the
name, and the server. For an unsigned file it is the path in place of the server.

- Signed: an update asks only about new wants.
- Not signed: any change to the file asks again, with the old choices filled in.
- An app of the same name and server as a known one, but another key, comes with a warning.

## 3. The package

One WebAssembly file, with `app.json` in the custom section `viewport.app`. The section `viewport.signature` comes last: an Ed25519 key and its
signature of `"viewport app 1\n"` and the BLAKE3 hash of all bytes before the section. A wrong signature is an error and not the
same as none. `vp --pack`, `vp --sign` and `vp --info` make and read them.

Addresses must be https, or http to `localhost` for trying things. A redirect is not followed, since the server is part of
who the app is: the error names the new address.

## 4. Messages

On the pipes: length (4 bytes), kind (1), number (4), contents; little-endian. Kinds: 0 frames of the protocol, 1 a request or
its answer, 2 the end and why, 3 a line of log, 4 a turn is over, 5 the module (first, once).

A request is the length of its JSON (4 bytes), `{"want": NAME, "op": ..., "with": {...}}`, and then data. The answer has the same
form, with `{"error": WORD}` if there is none. The words are `denied`, `missing`, `exists`, `full`, `too large`, `busy`,
`bad request`, `not a file`, `not a folder`, `not empty`, `no such server`, `ended`, `unknown`, `failed`. They never say more, since a longer
message could tell something about the computer.

| Interface | Op | With | Answer |
|---|---|---|---|
| `files` | `list` | `path` | `entries`: name, folder, size, changed (ms since 1970) |
| | `read` | `path` | data |
| | `write` | `path`, `at_end`; data | |
| | `make`, `remove` | `path` | |
| `camera` | `frame` | `width`, `height` | the next picture as RGBA, when there is one |
| `net` | `fetch` | `url`, `method`, `headers`; data | `status`, `type`, `location`; data |
| `program` | `say` | data | |
| | `hear` | | the program's next message, when there is one: data. One at a time |
| `content` | `about` | | `name` (without folders), `type`, `size` |
| | `read` | `at`, `length` | data, at most 16 MB at once |
| (empty) | `args` | | `args`: what stood after the app's name. Not a grant, so anyone may ask |

The module exports `memory`, `vp_start`, `vp_buffer(len)`, `vp_receive(kind, id, len)` and `vp_wake`, and imports `send`, `wake`, `now` and
`date` from `viewport`. In Zig all of that is `vp.module` (`zig/src/source/module.zig`): the app has `init`, `build`, and `answered`.
`examples/journal` uses every interface.

## 5. How the providers hold

- **Files.** A path is opened part by part from the folder, and no part may be a link or `..`. So there is no moment in which a part
  could be exchanged for a way out. A file is written beside the old one and put in its place. An own folder holds 1 GB, a file 32 MB.
- **Camera.** ffmpeg reads files and devices, may open nothing but the file it was given, and runs only while the app asks for pictures:
  after 1.5 seconds without a request the camera is off. At most 30 pictures a second, up to 1920×1080.
- **Net.** The address is looked up and checked here, and curl connects to exactly that one. So a name that leads to this computer
  or the local network is refused, also if it changes in between. Only what the user names literally (`localhost`, a number) is
  excepted. No redirects, no cookies, no proxy of the environment, https only.
- Each want has a thread, so a slow server does not hold up a file. 64 requests can wait, and more are `busy`.

**Limits of the module:** 64 MB of file, 512 MB of memory, and 10 billion steps for each turn: some seconds in the interpreter, less as code. Then it
is stopped, and the bar stays usable meanwhile.

## 6. Open

- Only Linux has the lock. On other systems `vp` refuses rather than run without it.
- Links. The sheet is the same.
- Clipboard, notices, location, microphone, GPU. A hidden app still gets its turns.
- A list of known apps with their storage, and how to replace a lost key.
- ffmpeg and curl run with the user's rights, on data that a stranger may have made.

## 7. Apps offered by a program

A program in a terminal can offer an app, also over SSH: `ssh server`, then `viewport-monitor`. The front runs beside the user,
the program stays where it is, and the two send each other messages. Nothing but the terminal's own connection is needed: no port, no
second login, no address. `vp.offer` is this in Zig, and `vp --program COMMAND APP` for all other languages, with messages on
the command's standard input and output. In other terminals the program is told so and prints text (exit code 3).

```
program    ESC _ vp;app;offer;id=ID;hash=BLAKE3;size=N; ESC \
terminal   ESC _ vp;for;ID;KEY;send ESC \                  or "have", or "ESC _ vp;for;ID;no"
program    ESC _ vp;app;part;key=KEY;BASE64 ESC \          only after "send"
program    ESC _ vp;app;start;key=KEY;BASE64 ESC \         the app's arguments, with a zero byte between them
program    ESC _ vp;app;say;key=KEY;BASE64 ESC \           a stream of messages, each with its length (4 bytes)
terminal   ESC _ vp;to;KEY;BASE64 ESC \                    the same the other way
program    ESC _ vp;app;beat;key=KEY; ESC \                every two seconds
either     ESC _ vp;app;end;key=KEY; ESC \,  ESC _ vp;over;KEY ESC \
```

- **Output alone starts nothing** (architecture.md §6.6). KEY is random and comes from the terminal, and the program has to repeat it. So `cat` of a file
  with an offer in it does nothing but leave an answer on the line of the shell.
- **Then it is `vp APP`**, with the same lock, sheet and grants. An app that wants nothing but its program runs at once: the user started
  that program, and through the terminal it could already show anything and get what is typed.
- **Who it is.** The server is where the terminal is connected to, not what the program says. The terminal looks for the `ssh` that runs
  in the pane and lets `ssh -G`, with the same arguments, say user, host and port. SSH itself has checked the host's key. Behind a second
  `ssh` on that server it still is the first one, since nothing more is known here. Without `ssh` it is the name of the program, such
  as `docker`.
- **It ends with its program**, as a full-screen program would, and closing the app ends the program. A program that was killed says nothing. So other
  output, which may be the prompt of a shell, stops everything that goes to the program, until it says something. After six
  seconds of silence it is over.
- The package is kept (`~/.cache/viewport/offered`, 256 MB at most) under a name that depends on the server as well. So a server cannot find out
  which apps the user has from others.
- Limits: one offered app for each terminal, 16 MB for a message. Not inside tmux.

*Rejected:* a second connection or a forwarded port, which needs a setting on the server or another touch of a key; the module's address in place of
the module, since the server may have no web address, and it would be another party to trust.

## 8. One command, and apps that show files

**Decision (owner, 2026-12-28): `vp [OPTIONS] THING [ARGUMENTS]`, like npx.** There is no `run`, `show`, `open` or `offer`. What a thing is decides
what happens, and the terminal is only the app that comes up when nothing is named.

1. A known name: `terminal`, `table`, one from the settings (`app = notes ~/apps/notes.wasm`), or a module of that name in
   `~/.local/share/viewport/modules` or in `modules/` beside `vp`.
2. Otherwise a file, an https address, or `-` for the standard input, which is also taken if nothing is named and something is piped in.
   WebAssembly is an app. Anything else goes to the app for its kind.

Options before the thing are for `vp`, and all after it are for the app. An app that wants `content` gets the first argument as that file,
unless it begins with `-`.

**What a file is** (`terminal/kinds.zig`) is said by its first bytes, and by its name only if those say nothing. The user's settings name an app
for a kind (`open = image/* picture`). Otherwise it is the first module that has the kind among its `opens` in `app.json`. Data and diffs go to
`table`, and other text is printed.

**Where it shows** depends on what is there:

| | in our terminal | over SSH in it | elsewhere |
|---|---|---|---|
| an app | in place of the lines | offered to the terminal (§7) | a window |
| a file | among the lines, or with `--full` in place of them | among the lines | a window; data and text are printed |

A program that reads the output gets words: "photo.png: image/png, 1200 by 800, 48213 bytes".

**Hosts pick the viewer.** The terminal gets the file and its kind in a mark (`type=image/png`), looks for the app on the user's side,
and gives it a part of its own page (`terminal/hosted.zig`). So a server sends only data, and never which code shows them. The next host can be a simple
browser: a page for each address, over any protocol that brings files, with the app for each kind in the place where the file belongs. That
is where links belong too. It is not built.

- **A viewer gets the file and nothing else.** So nobody is asked, and a damaged file meets a decoder that is locked in.
- `cat photo.png` shows the picture too (`terminal/raw.zig`). No text begins as PNG or JPEG do. The terminal of the program puts a carriage
  return before each line feed, which can be undone, and both formats say themselves where they end. One that stops in the middle for two
  seconds is printed after all, but only its last 4 KB.
- Four viewers keep running out of sight. The others stop, and begin again when their lines are back, without the place that the user had scrolled to.
- A mark holds at most 18 MB of a file. Larger ones need `--full`.

**The viewers** are in `viewers/`: `picture` (PNG, JPEG, GIF without motion, WebP, BMP; the `image` crate) and `pdf` (the `hayro` crate; no selecting
of text and no links yet). Both are Zig apps with a decoder in Rust linked into the module. The crates are in a workspace of their own, so that nothing
else depends on them. How fast they are is in §1.

**Video and sound** are not built. The way is in §9.

HTML as a document is possible. Pages of the web need a browser.

## 9. The graphics card (design; only the decoder is built)

**An app never touches the device.** It asks an interface for something, gets the handle of a picture, and puts that on its page. The pixels stay on
the card: video of 3840 by 2160 at 60 pictures a second would be 2 GB a second through the pipes.

**Decision (2026-12-28, owner): what an app draws with the card runs in a graphics process of its own**, not in the viewer and not in `vp-module`. A crash or
a mistake in a driver there does not end the terminal. It costs memory, and pictures have to be shared between processes. Rejected: inside the viewer, which is
simpler, but one app could end every tab. Neither helps fully against a shader that hangs the card, since the driver may then reset it for all programs.

**Proposed, in this order:**

1. *Video.* The module reads the format of the file and sends compressed pictures with their times. A locked media process decodes them, in hardware if it can, and
   the viewer shows them on time with the sound. It works on data that the app has already, so nobody is asked. It could replace ffmpeg for cameras (§6).
2. *Drawing and computing*, after the model of WebGPU: checked shaders, and one batch of commands for each picture. A want with choices behind it, such as one card,
   software, or none. Limits on memory and time, and a hidden app pauses.
   **Decision (2026-12-28, owner): the module sends a plan.** For each picture and piece of sound it says when, how long, and either where it lies in a file
   that the app was given or the bytes themselves. With places, video does not go through the module at all, and the module still decides what plays. The
   interface is to stay very small and is experimental at first, because what apps depend on is hard to take away. First: MP4 with H.264 and AAC. Rejected:
   a media process that reads the formats itself (more of a stranger's file outside the app's lock, and only the formats we have), decoding in the app
   (no hardware), and memory shared with the module (little gained, since compressed video is small). Built so far: the decoder, `media/`.
3. What needs more, such as CUDA, stays a program of the app's own (`program`).

Apps over SSH can use both: commands for the user's card, or their own drawing sent as video.
