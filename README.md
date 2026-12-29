# Viewport

A display protocol and UI framework. Apps send a structured tree instead of a grid of characters or
pixels, so the same output can be drawn, read as text, used by a screen reader and driven by an agent.

- **Start here:** [`specs/roadmap.md`](specs/roadmap.md)
- **Protocol:** [`specs/protocol.md`](specs/protocol.md)
- **The terminal:** [`terminal/`](terminal), built with the framework. It also shows tables, pictures and PDF
  among the lines, and runs apps that can do only what you allow ([`specs/modules.md`](specs/modules.md))
- **Building apps:** [`docs/building-apps.md`](docs/building-apps.md) is the guide to begin with. Then
  [`specs/app-framework.md`](specs/app-framework.md), the C headers in
  [`include/`](include), and examples: [`examples/gallery`](examples/gallery) (every control, in Zig) and
  [`examples/c`](examples/c)

The protocol is not stable yet.

## License

Dual-licensed under [MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE), at your choice. Contributions
are accepted under the same terms. The built-in Inter font is under the
[SIL Open Font License](text/fonts/Inter-LICENSE.txt).
