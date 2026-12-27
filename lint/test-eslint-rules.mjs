// Checks the project's ESLint rules against fixtures: bad.mjs must fail, good.mjs must pass.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { ESLint } from 'eslint';

const root = fileURLToPath(new URL('..', import.meta.url));
const eslint = new ESLint({ cwd: root });

// Lints a fixture as if it lived in the sidecar source, where the rule applies.
async function violations(name, as = 'mac/Sidecar/src/fixture.mjs') {
  const source = await readFile(new URL(`fixtures/sidecar-stdout/${name}`, import.meta.url), 'utf8');
  const [result] = await eslint.lintText(source, { filePath: `${root}${as}` });
  return result.messages.filter((m) => m.ruleId === 'no-restricted-syntax');
}

const bad = await violations('bad.mjs');
assert.equal(bad.length, 2, 'bad.mjs: both stdout writes must be reported');
assert.ok(bad.every((m) => m.message.includes("Requirement 'Sidecar stdout carries only protocol frames'")));
assert.equal((await violations('good.mjs')).length, 0, 'good.mjs must pass');
assert.equal((await violations('bad.mjs', 'mac/Sidecar/src/main.mjs')).length, 0, 'main.mjs may write to stdout');

// AEL boundaries exported to import-x/no-restricted-paths: BYOS core must not import the sidecar host.
async function boundaryHits(source, as) {
  const [result] = await eslint.lintText(source, { filePath: `${root}${as}` });
  return result.messages.filter((m) => m.ruleId === 'import-x/no-restricted-paths');
}
assert.equal((await boundaryHits("import '../../../src/server.mjs';\n", 'mac/Sidecar/byos/byos-core/src/fixture.ts')).length, 1,
  'byos-core importing the sidecar host must be reported');
assert.equal((await boundaryHits("import './provider.js';\n", 'mac/Sidecar/byos/byos-core/src/fixture.ts')).length, 0,
  'byos-core importing its own module must pass');
console.log('eslint rule fixtures: ok');
