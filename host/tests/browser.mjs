import { createServer } from "node:http";
import { once } from "node:events";

import { readFile } from "node:fs/promises";

// Serve only the allowlist from a fresh localhost port. No model files,
// downloaded fonts or other developer assets are reachable by the test.
export async function launch(web, allow) {
  const { chromium, firefox } = await import(process.env.PLAYWRIGHT || "playwright");
  const server = createServer(async (req, res) => {
    const { pathname } = new URL(req.url, "http://localhost");
    const path = pathname === "/" ? "index.html" : pathname.slice(1);
    try {
      if (!allow.test(path)) throw new Error();
      const data = await readFile(new URL(path, web));
      const type = { html: "text/html", js: "text/javascript", wasm: "application/wasm" }[path.split(".").at(-1)];
      res.writeHead(200, { "Content-Type": type });
      res.end(data);
    } catch {
      res.writeHead(404);
      res.end();
    }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const url = "http://127.0.0.1:" + server.address().port;
  const useFirefox = process.env.BROWSER === "firefox";
  const headless = !process.env.HEADED;
  const backend = process.argv[2] ?? "webgl";
  const browser = await (useFirefox ? firefox.launch({
    headless,
    executablePath: process.env.FIREFOX || undefined,
    firefoxUserPrefs: { "webgl.force-enabled": true, "webgl.disabled": false },
  }) : chromium.launch({
    headless,
    executablePath: process.env.CHROMIUM || undefined,
    args: process.env.GPU === "hardware" || backend === "webgpu"
      ? [...(headless ? [] : ["--ozone-platform=wayland"]), "--enable-gpu", "--ignore-gpu-blocklist", "--enable-unsafe-webgpu", "--use-angle=gl-egl"]
      : ["--enable-unsafe-swiftshader", "--use-angle=swiftshader", "--enable-unsafe-webgpu"],
  })).catch(e => { server.close(); throw e; });

  return { url, browser, backend, useFirefox, close: async () => {
    try { await browser.close(); } finally { server.close(); }
  } };
}
