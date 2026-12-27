// Requirement 'Verification tools are pinned and found from the links' (openspec/specs/repository/spec.md).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const root = fileURLToPath(new URL('../..', import.meta.url));
const script = readFileSync(`${root}formal/install-tools.sh`, 'utf8');

test('install-tools --check names exactly the tools the specs and .ael link', () => {
  const result = spawnSync('bash', ['formal/install-tools.sh', '--check'], { cwd: root, encoding: 'utf8' });
  assert.ok(result.status === 0 || result.status === 1, result.stderr);
  const named = new Set(`${result.stdout}${result.stderr}`.match(/\b(ael|quint|lean|verus|lemmascript)\b/g));
  assert.deepEqual([...named].sort(), ['ael', 'quint']);
});

test('install-tools downloads only through its checksum-verifying helpers', () => {
  const curls = script.split('\n').filter((line) => /\bcurl\b/.test(line) && !line.trim().startsWith('#'));
  assert.equal(curls.length, 2, 'one curl in download() and one in npm_tarball()');
  for (const helper of ['download', 'npm_tarball']) {
    const body = script.match(new RegExp(`^${helper}\\(\\) \\{[^\\n]*\\n([\\s\\S]*?)^\\}`, 'm'))?.[1];
    assert.ok(body, `${helper}() is defined`);
    assert.match(body, /\bcurl\b/);
    assert.match(body, /Checksum mismatch[\s\S]*exit 1/, `${helper}() rejects a mismatch`);
  }
});
