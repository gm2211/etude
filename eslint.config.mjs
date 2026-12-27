import js from '@eslint/js';
import { readFileSync } from 'node:fs';
import globals from 'globals';
import importX from 'eslint-plugin-import-x';
import tseslint from 'typescript-eslint';

// Component boundaries generated from .ael by ./formal/specify boundaries --linter eslint (do not edit by hand).
const boundaries = JSON.parse(readFileSync(new URL('./.ael/boundaries.eslint.json', import.meta.url), 'utf8'));
// import-x wants each zone's `from` to be all globs or all plain paths, so split mixed zones (same restriction).
const isGlob = (p) => /[*?[{]/.test(p);
boundaries.zones = boundaries.zones.flatMap((zone) => {
  const globs = zone.from.filter(isGlob), plain = zone.from.filter((p) => !isGlob(p));
  return [globs, plain].filter((from) => from.length).map((from) => ({ ...zone, from }));
});

const STDOUT = "Requirement 'Sidecar stdout carries only protocol frames': only main.mjs writes to stdout.";

export default [
  {
    ignores: [
      '**/node_modules/**',
      '**/dist/**',
      'mac/Sidecar/out/**',
      'mac/build/**',
      'mac/vendor/**',
      'mac/DerivedData/**',
      '**/.build/**',
      'web/engine/stockfish-*.js', // third-party minified Stockfish build, not our source
      'lint/fixtures/**', // deliberately broken inputs, linted by lint/test-eslint-rules.mjs
    ],
  },
  {
    files: ['**/*.{js,mjs}'],
    ...js.configs.recommended,
    languageOptions: { ecmaVersion: 'latest', sourceType: 'module', globals: globals.node },
  },
  {
    files: ['mac/Sidecar/src/**/*.mjs'],
    ignores: ['mac/Sidecar/src/main.mjs'],
    rules: {
      'no-restricted-syntax': [
        'error',
        { selector: "CallExpression[callee.object.object.name='process'][callee.object.property.name='stdout'][callee.property.name='write']", message: STDOUT },
        { selector: "CallExpression[callee.object.name='console']", message: STDOUT },
      ],
    },
  },
  ...tseslint.configs.recommended.map((config) => ({ ...config, files: ['mac/Sidecar/byos/**/*.ts'] })),
  {
    // vendored from gm2211/byos; fix upstream
    files: ['mac/Sidecar/byos/**/*.ts'],
    rules: {
      '@typescript-eslint/no-explicit-any': 'off',
      '@typescript-eslint/no-unused-vars': 'off',
    },
  },
  {
    files: ['mac/Sidecar/**/*.{js,mjs,ts}', 'scripts/**/*.mjs'],
    plugins: { 'import-x': importX },
    rules: { 'import-x/no-restricted-paths': ['error', boundaries] },
  },
];
