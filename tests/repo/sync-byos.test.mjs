// Requirement 'Re-vendoring BYOS needs an exact commit' (openspec/specs/repository/spec.md).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const root = fileURLToPath(new URL('../..', import.meta.url));
const script = `${root}scripts/sync-byos.mjs`;
const revisionFile = `${root}mac/Sidecar/byos/BYOS_REVISION`;
const run = (...args) => spawnSync(process.execPath, [script, ...args], { encoding: 'utf8' });

for (const [label, args] of [
  ['a branch name', [tmpdir(), 'main']],
  ['an abbreviated commit', [tmpdir(), '62890f8']],
  ['a URL as the source', ['https://github.com/gm2211/byos', 'a'.repeat(40)]],
  ['missing arguments', []],
  ['an extra argument', [tmpdir(), 'a'.repeat(40), 'extra']],
]) {
  test(`sync-byos refuses ${label} and leaves the vendored copy alone`, () => {
    const before = readFileSync(revisionFile, 'utf8');
    const result = run(...args);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /Usage: node scripts\/sync-byos\.mjs/);
    assert.equal(readFileSync(revisionFile, 'utf8'), before);
  });
}
