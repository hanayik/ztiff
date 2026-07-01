import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import { fileURLToPath } from "node:url";
import fs from "node:fs";

// Alias @hanayik/zig-geotiff to the local TS source so the demo always uses the
// freshly-built WASM embedded in ../ts/src/wasm-inline.ts.
const zigSrc = fileURLToPath(new URL("../ts/src/index.ts", import.meta.url));

// A large local test slide (whole-slide OME-TIFF) served on demand with HTTP
// Range support so the streaming modes can page tiles from it without copying
// gigabytes into public/. Edit this path (or set VITE_LARGE_IMAGE) to point at
// your own file; it only needs to exist on the machine running `vite`.
const LARGE_IMAGE_PATH =
  process.env.VITE_LARGE_IMAGE ??
  "/Volumes/lexar_1tb/data/virdx/Essen01/E25417_25-1S.1.ome.tif";
const LARGE_IMAGE_ROUTE = "/large-image.tif";

/** Dev/preview middleware serving one absolute file with Range + HEAD support. */
function rangeFilePlugin(route: string, filePath: string): Plugin {
  const handler = (req: any, res: any, next: () => void) => {
    if (!req.url || req.url.split("?")[0] !== route) return next();
    let st: fs.Stats;
    try {
      st = fs.statSync(filePath);
    } catch {
      res.statusCode = 404;
      res.end(`large image not found: ${filePath}`);
      return;
    }
    const total = st.size;
    res.setHeader("Accept-Ranges", "bytes");
    res.setHeader("Content-Type", "image/tiff");
    res.setHeader("Cache-Control", "no-store");
    if (req.method === "HEAD") {
      res.setHeader("Content-Length", String(total));
      res.statusCode = 200;
      res.end();
      return;
    }
    const range = req.headers.range as string | undefined;
    const m = range && /bytes=(\d+)-(\d*)/.exec(range);
    if (m) {
      const start = Number(m[1]);
      const end = m[2] ? Math.min(Number(m[2]), total - 1) : total - 1;
      res.statusCode = 206;
      res.setHeader("Content-Range", `bytes ${start}-${end}/${total}`);
      res.setHeader("Content-Length", String(end - start + 1));
      fs.createReadStream(filePath, { start, end }).pipe(res);
      return;
    }
    res.setHeader("Content-Length", String(total));
    res.statusCode = 200;
    fs.createReadStream(filePath).pipe(res);
  };
  return {
    name: "serve-range-file",
    configureServer(server) {
      server.middlewares.use(handler);
    },
    configurePreviewServer(server) {
      server.middlewares.use(handler);
    },
  };
}

export default defineConfig({
  plugins: [react(), rangeFilePlugin(LARGE_IMAGE_ROUTE, LARGE_IMAGE_PATH)],
  resolve: {
    alias: {
      "@hanayik/zig-geotiff": zigSrc,
    },
  },
  server: {
    fs: {
      // Allow importing files from the sibling ../ts package.
      allow: [fileURLToPath(new URL("..", import.meta.url))],
    },
  },
  // The pyramid.tif is 56MB; don't let Vite try to inline/transform it.
  assetsInclude: ["**/*.tif"],
});
