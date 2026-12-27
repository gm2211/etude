// Requirement 'Sidecar stdout carries only protocol frames' (openspec/specs/ai-sidecar/spec.md):
// the ESLint rule that enforces it must reject the bad fixture and accept the good one.
import { spawnSync } from 'node:child_process';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const root = fileURLToPath(new URL('../..', import.meta.url));

test('eslint rule sidecar-stdout rejects the bad fixture and accepts the good one', () => {
  const result = spawnSync(process.execPath, ['lint/test-eslint-rules.mjs'], { cwd: root, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /eslint rule fixtures: ok/);
});
