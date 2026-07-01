import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { fileURLToPath } from "node:url";

// Alias @hanayik/zig-geotiff to the local TS source so the demo always uses the
// freshly-built WASM embedded in ../ts/src/wasm-inline.ts.
const zigSrc = fileURLToPath(new URL("../ts/src/index.ts", import.meta.url));

export default defineConfig({
  plugins: [react()],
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
