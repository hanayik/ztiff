import { useCallback, useEffect, useRef, useState } from "react";
import { createEngines, type Engine, type EngineMode, type LevelInfo, type OpenSource } from "./engines";
import { runBenchmark, type BenchResult } from "./bench";

interface ImageChoice {
  id: string;
  label: string;
  url: string;
  /** Too large to load whole-file: only the streaming modes are allowed. */
  streamOnly: boolean;
}

// The large image is served by a Vite dev middleware (see vite.config.ts) with
// HTTP Range support; it only exists on the machine running the dev server.
const IMAGES: ImageChoice[] = [
  { id: "pyramid", label: "pyramid.tif (bundled, 54 MB)", url: "/pyramid.tif", streamOnly: false },
  { id: "large", label: "E25417 OME-TIFF (large, local, stream only)", url: "/large-image.tif", streamOnly: true },
];

const HW = typeof navigator !== "undefined" && navigator.hardwareConcurrency ? navigator.hardwareConcurrency : 4;

interface EngineState {
  engine: Engine;
  levels: LevelInfo[];
}

export function App() {
  const [status, setStatus] = useState("Idle — pick a mode, then click “Load file”.");
  const [imageId, setImageId] = useState(IMAGES[0].id);
  const [bytes, setBytes] = useState<ArrayBuffer | null>(null);
  const [fileSize, setFileSize] = useState(0);
  const [gtjs, setGtjs] = useState<EngineState | null>(null);
  const [zig, setZig] = useState<EngineState | null>(null);
  const [level, setLevel] = useState(0);
  const [tileSize, setTileSize] = useState(256);
  const [mode, setMode] = useState<EngineMode>("main");
  const [poolSize, setPoolSize] = useState(HW);
  const [running, setRunning] = useState(false);
  const [results, setResults] = useState<BenchResult[]>([]);
  const [progress, setProgress] = useState<{ js: string; zig: string }>({ js: "", zig: "" });

  const jsCanvas = useRef<HTMLCanvasElement>(null);
  const zigCanvas = useRef<HTMLCanvasElement>(null);

  const image = IMAGES.find((i) => i.id === imageId) ?? IMAGES[0];

  // Concurrency: pool size in worker-pool modes, 1 on the main thread / single-
  // runner streaming.
  const usesPool = mode === "pool" || mode === "stream-pool";
  const concurrency = usesPool ? poolSize : 1;

  const closeEngines = useCallback(() => {
    gtjs?.engine.close();
    zig?.engine.close();
    setGtjs(null);
    setZig(null);
  }, [gtjs, zig]);

  const loadFile = useCallback(async () => {
    // Re-open engines for the current mode (closes any previous ones).
    gtjs?.engine.close();
    zig?.engine.close();

    const streaming = mode === "stream" || mode === "stream-pool";
    if (image.streamOnly && !streaming) {
      setStatus(`“${image.label}” is too large to load whole-file — pick a Streaming mode.`);
      return;
    }

    let src: OpenSource;
    if (streaming) {
      // Streaming: don't download the whole file — just learn its size, then
      // fetch tiles on demand via HTTP Range requests.
      setStatus("Streaming: reading header (HTTP Range) …");
      const head = await fetch(image.url, { method: "HEAD" });
      const size = Number(head.headers.get("content-length")) || 0;
      setFileSize(size);
      src = { kind: "url", url: image.url, fileSize: size };
    } else {
      let buf = bytes;
      if (!buf) {
        setStatus(`Fetching ${image.label} …`);
        const resp = await fetch(image.url);
        buf = await resp.arrayBuffer();
        setBytes(buf);
        setFileSize(buf.byteLength);
      }
      src = { kind: "bytes", bytes: buf };
    }

    const modeLabel =
      mode === "pool"
        ? `worker pool ×${poolSize}`
        : mode === "stream"
          ? "streaming HTTP Range"
          : mode === "stream-pool"
            ? `streaming + pool ×${poolSize}`
            : "main thread";
    setStatus(`Parsing headers (${modeLabel}) …`);
    const [g, z] = createEngines(mode, poolSize);
    const [gl, zl] = await Promise.all([g.open(src), z.open(src)]);
    setGtjs({ engine: g, levels: gl });
    setZig({ engine: z, levels: zl });
    setResults([]);
    setStatus(`Ready. ${gl.length} pyramid levels parsed by both engines.`);
  }, [bytes, mode, poolSize, gtjs, zig, image]);

  const run = useCallback(async () => {
    if (!gtjs || !zig) return;
    setRunning(true);
    setResults([]);
    setProgress({ js: "", zig: "" });

    const modeLabel =
      mode === "pool" ? `pool ×${poolSize}`
      : mode === "stream" ? "streaming"
      : mode === "stream-pool" ? `streaming + pool ×${poolSize}`
      : "main thread";

    // geotiff.js first, then zig-geotiff — never overlapping, for a fair
    // wall-clock comparison of each engine's throughput.
    setStatus(`Running geotiff.js (${modeLabel}) on level ${level} …`);
    const jsRes = await runBenchmark(gtjs.engine, gtjs.levels[level], jsCanvas.current!, {
      level,
      tileSize,
      mode: modeLabel,
      concurrency,
      onProgress: (d, t) => setProgress((p) => ({ ...p, js: `${d}/${t} tiles` })),
    });

    setStatus(`Running zig-geotiff (${modeLabel}) on level ${level} …`);
    const zigRes = await runBenchmark(zig.engine, zig.levels[level], zigCanvas.current!, {
      level,
      tileSize,
      mode: modeLabel,
      concurrency,
      onProgress: (d, t) => setProgress((p) => ({ ...p, zig: `${d}/${t} tiles` })),
    });

    setResults([jsRes, zigRes]);
    setStatus(
      `Done. Level ${level} decoded as ${jsRes.tiles} × ${tileSize}px tiles (${modeLabel}) by both engines.`,
    );
    setRunning(false);
  }, [gtjs, zig, level, tileSize, mode, poolSize, concurrency]);

  useEffect(() => {
    return () => {
      gtjs?.engine.close();
      zig?.engine.close();
    };
  }, [gtjs, zig]);

  const levels = gtjs?.levels ?? [];
  const speedup =
    results.length === 2 && results[1].decodeMs > 0
      ? results[0].decodeMs / results[1].decodeMs
      : null;

  return (
    <div className="app">
      <header>
        <h1>geotiff.js vs zig-geotiff (WASM)</h1>
        <p className="sub">
          Client-side pyramidal TIFF tile-decode benchmark — fetch, parse, and
          visualise a histopathology ROI pyramid. Main thread or Web Worker pool.
        </p>
      </header>

      <section className="controls">
        <label>
          Image
          <select
            value={imageId}
            disabled={running}
            onChange={(e) => {
              setImageId(e.target.value);
              closeEngines();
              setBytes(null);
              setFileSize(0);
              setResults([]);
              setLevel(0);
              setStatus("Image changed — click “Load file” to (re)parse it.");
            }}
          >
            {IMAGES.map((im) => (
              <option key={im.id} value={im.id}>
                {im.label}
              </option>
            ))}
          </select>
        </label>

        <label>
          Mode
          <select
            value={mode}
            disabled={running}
            onChange={(e) => {
              setMode(e.target.value as EngineMode);
              closeEngines();
              setResults([]);
              setStatus("Mode changed — click “Load file” to (re)parse in this mode.");
            }}
          >
            <option value="main">Main thread</option>
            <option value="pool">Worker pool</option>
            <option value="stream">Streaming (HTTP Range)</option>
            <option value="stream-pool">Streaming + Worker pool</option>
          </select>
        </label>

        {(mode === "pool" || mode === "stream-pool") && (
          <label>
            Pool size
            <select
              value={poolSize}
              disabled={running}
              onChange={(e) => {
                setPoolSize(Number(e.target.value));
                closeEngines();
              }}
            >
              {[1, 2, 4, 6, 8, 12, 16].map((n) => (
                <option key={n} value={n}>
                  {n} worker{n > 1 ? "s" : ""}
                  {n === HW ? " (HW)" : ""}
                </option>
              ))}
            </select>
          </label>
        )}

        <button onClick={loadFile} disabled={running}>
          {gtjs ? "Reload / re-parse" : "Load file"}
        </button>

        <label>
          Pyramid level
          <select
            value={level}
            disabled={!levels.length || running}
            onChange={(e) => setLevel(Number(e.target.value))}
          >
            {levels.map((l) => (
              <option key={l.index} value={l.index}>
                {l.index}: {l.width}×{l.height} ({((l.width * l.height) / 1e6).toFixed(1)} MP)
              </option>
            ))}
          </select>
        </label>

        <label>
          Tile size
          <select
            value={tileSize}
            disabled={running}
            onChange={(e) => setTileSize(Number(e.target.value))}
          >
            {[128, 256, 512, 1024].map((t) => (
              <option key={t} value={t}>
                {t}px
              </option>
            ))}
          </select>
        </label>

        <button onClick={run} disabled={!gtjs || !zig || running}>
          {running ? "Running…" : "Run benchmark"}
        </button>
      </section>

      <p className="status">
        {status}
        {fileSize > 0 && ` · file ${(fileSize / 1e6).toFixed(1)} MB`}
        {usesPool && ` · concurrency ${concurrency}`}
      </p>

      {results.length === 2 && (
        <section className="results">
          <table>
            <thead>
              <tr>
                <th>Engine</th>
                <th>Mode</th>
                <th>Tiles</th>
                <th>Decode</th>
                <th>Draw</th>
                <th>Tiles/s</th>
                <th>MP/s (decode)</th>
              </tr>
            </thead>
            <tbody>
              {results.map((r) => (
                <tr key={r.engine}>
                  <td>{r.engine}</td>
                  <td>{r.mode}</td>
                  <td>{r.tiles}</td>
                  <td>{r.decodeMs.toFixed(0)} ms</td>
                  <td>{r.drawMs.toFixed(0)} ms</td>
                  <td>{r.tilesPerSec.toFixed(1)}</td>
                  <td>{r.mpixPerSec.toFixed(1)}</td>
                </tr>
              ))}
            </tbody>
          </table>
          {speedup && (
            <p className="speedup">
              zig-geotiff is{" "}
              <strong>
                {speedup >= 1 ? `${speedup.toFixed(2)}× faster` : `${(1 / speedup).toFixed(2)}× slower`}
              </strong>{" "}
              than geotiff.js at pure decode on this level.
            </p>
          )}
        </section>
      )}

      <section className="viewports">
        <figure>
          <figcaption>
            geotiff.js <span className="prog">{progress.js}</span>
          </figcaption>
          <div className="canvas-wrap">
            <canvas ref={jsCanvas} />
          </div>
        </figure>
        <figure>
          <figcaption>
            zig-geotiff (WASM) <span className="prog">{progress.zig}</span>
          </figcaption>
          <div className="canvas-wrap">
            <canvas ref={zigCanvas} />
          </div>
        </figure>
      </section>
    </div>
  );
}
