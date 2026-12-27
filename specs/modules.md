# App Modules and What They May Do

Built 2026-12-27 on Linux (`vp run`, and `vp offer` over SSH). What an app is, and why grants belong to a publisher, a name and a server, is in
[architecture.md](./architecture.md) §6.4. This is how it works.

## 1. The parts

```
terminal pane ←socket→ vp run ←two pipes→ vp-module (one app)
                       bar, questions,       the module, locked in
                       grants, providers
```

- **`vp run APP`** is the shell of that one app, and an ordinary Viewport app itself. It loads the module, asks the user, draws
  a bar above the app, and shows the app's page inside its own (`Proxy.mount`, [remote.md](./remote.md)). So the app cannot draw over the bar
  or the questions, whatever it sends.
- **`vp-module`** runs the module: an interpreter (wasmi) in a process of its own. After it has read the module it locks itself
  in with seccomp. Any system call but reading and writing its two pipes, the clock and plain memory ends the process: no files,
  no network, no processes, no memory that can be run. It starts with an empty environment.
- **The module** can send messages, ask for its next turn, and read a clock of whole milliseconds and the date. Nothing else.

**Decision: a grant is an answer, not an import.** The earlier text said that a capability is an import that exists only if it
was granted. Now the module *asks by name*, in a message, and `vp run` answers. So:

- what is behind a name can be changed while the app runs;
- a refusal is an ordinary answer that every app has to deal with, and not a module that does not load;
- the process with the untrusted code holds no file, socket or device, so a hole in the interpreter gives nothing by itself.

Rejected: WASI, since its imports are fixed at the start and each one is more code inside the locked process.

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

An interface that this version does not know gets nothing, and the question says so.

**Flags:** `--grant NAME=PROVIDER`, or `--dir`, `--camera`, `--net` and `--program` for the only want of that kind. A path, a color, an address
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
same as none. `vp pack`, `vp sign` and `vp info` make and read them.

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

**Limits of the module:** 64 MB of file, 512 MB of memory, and about 4 billion steps for each turn, which is a few seconds. Then it
is stopped, and the bar stays usable meanwhile.

## 6. Open

- Only Linux has the lock. On other systems `vp run` refuses rather than run without it.
- Links. The sheet is the same.
- Modules that open files (§8).
- Clipboard, notices, location, microphone, GPU. A hidden app still gets its turns.
- Arguments for apps, a list of known apps with their storage, and how to replace a lost key.
- ffmpeg and curl run with the user's rights, on data that a stranger may have made.

## 7. Apps offered by a program

A program in a terminal can offer an app, also over SSH: `ssh server`, then `viewport-monitor`. The front runs beside the user,
the program stays where it is, and the two send each other messages. Nothing but the terminal's own connection is needed: no port, no
second login, no address. `vp.offer` is this in Zig, and `vp offer APP -- COMMAND` for all other languages, with messages on
the command's standard input and output. In other terminals the program is told so and prints text (exit code 3).

```
program    ESC _ vp;app;offer;id=ID;hash=BLAKE3;size=N; ESC \
terminal   ESC _ vp;for;ID;KEY;send ESC \                  or "have", or "ESC _ vp;for;ID;no"
program    ESC _ vp;app;part;key=KEY;BASE64 ESC \          only after "send"
program    ESC _ vp;app;start;key=KEY; ESC \
program    ESC _ vp;app;say;key=KEY;BASE64 ESC \           a stream of messages, each with its length (4 bytes)
terminal   ESC _ vp;to;KEY;BASE64 ESC \                    the same the other way
program    ESC _ vp;app;beat;key=KEY; ESC \                every two seconds
either     ESC _ vp;app;end;key=KEY; ESC \,  ESC _ vp;over;KEY ESC \
```

- **Output alone starts nothing** (architecture.md §6.6). KEY is random and comes from the terminal, and the program has to repeat it. So `cat` of a file
  with an offer in it does nothing but leave an answer on the line of the shell.
- **Then it is `vp run`**, with the same lock, sheet and grants. An app that wants nothing but its program runs at once: the user started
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

## 8. Opening files (owner's idea, 2026-12-27; not built)

Instead of building in a player, a PDF reader and so on, the user chooses modules for kinds of data.

- An app says in `app.json` what it opens: `"opens": ["image/*", "application/pdf"]`. The user's settings name one for each kind.
- `vp open FILE` looks at the contents first and at the name second. The module gets a want for exactly this file, only to read, and nothing else
  unless it is asked for. So a damaged file is decoded inside the lock, and not by a program with all rights of the user.
- The same choice can serve `vp show`, a click on a path in the terminal, and an app that wants to show something that it cannot itself.
- First pictures and PDF, which fit the present module. **Video does not yet:** an interpreter is very likely too slow for it, apps
  have no sound, and frames would be copied several times. That needs a compiler for modules in another lock, or a native decoder in a locked process of
  its own that serves an interface. The second would also replace ffmpeg with all rights for camera files (§6).
- HTML as a document is possible. Pages of the web need a browser.
