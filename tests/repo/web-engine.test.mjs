// Requirement 'Browser version runs the bundled Stockfish' (openspec/specs/repository/spec.md).
// Runs the exact engine files web/index.html loads, under Node, and plays a short UCI session.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { copyFileSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const web = new URL('../../web/', import.meta.url);
const html = readFileSync(new URL('index.html', web), 'utf8');

test('web/index.html starts the engine from the bundled single-threaded build', () => {
  assert.match(html, /new Worker\('engine\/stockfish-18-lite-single\.js'\)/);
});

test('the bundled Stockfish answers uci, isready and a fixed-depth search', async () => {
  // The repository root is an ES module package; the emscripten loader is CommonJS, so run a .cjs copy.
  const dir = mkdtempSync(join(tmpdir(), 'etude-web-engine-'));
  try {
    copyFileSync(new URL('engine/stockfish-18-lite-single.js', web), join(dir, 'stockfish-18-lite-single.cjs'));
    copyFileSync(new URL('engine/stockfish-18-lite-single.wasm', web), join(dir, 'stockfish-18-lite-single.wasm'));
    const engine = spawn(process.execPath, [join(dir, 'stockfish-18-lite-single.cjs')], { stdio: ['pipe', 'pipe', 'inherit'] });
    let out = '';
    const done = new Promise((resolve, reject) => {
      const timer = setTimeout(() => { engine.kill(); reject(new Error(`no bestmove; output:\n${out}`)); }, 60_000);
      engine.stdout.on('data', (d) => {
        out += d;
        if (/^bestmove /m.test(out)) { clearTimeout(timer); engine.stdin.end('quit\n'); resolve(); }
      });
    });
    engine.stdin.write('uci\nisready\nposition startpos moves e2e4\ngo depth 6\n');
    await done;
    assert.match(out, /^uciok$/m);
    assert.match(out, /^readyok$/m);
    assert.match(out, /^bestmove [a-h][1-8][a-h][1-8]/m);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
