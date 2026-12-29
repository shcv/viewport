# The media decoder

**Status: works by itself. Nothing uses it yet.** The design is in [`specs/modules.md`](../specs/modules.md) §9.

`vp-media` turns compressed pictures and sound into pixels and samples, with FFmpeg. What it gets comes from strangers, so it
locks itself in first: it has two pipes and memory, and no files, network or other programs. It has no clock and decides
nothing. The messages are described at the top of `main.c`.

```bash
media/build.sh            # needs the development files of FFmpeg. Linux only, because of the lock
```

It decodes in software and gives RGB pictures through a pipe. Decoding with the graphics card, and shared memory in place
of the pipe, are meant to come behind the same messages.
