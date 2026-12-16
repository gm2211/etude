import assert from 'node:assert/strict';
import test from 'node:test';
import { createSignInChoiceStore, resolveSignInChoice } from '../dist/index.js';

class MemoryStorage implements Storage {
  private data = new Map<string, string>();
  get length() { return this.data.size; }
  clear() { this.data.clear(); }
  getItem(key: string) { return this.data.has(key) ? this.data.get(key)! : null; }
  key(index: number) { return [...this.data.keys()][index] ?? null; }
  removeItem(key: string) { this.data.delete(key); }
  setItem(key: string, value: string) { this.data.set(key, String(value)); }
}

const options = [
  { key: 'code', label: 'Code (Codex)' },
  { key: 'official', label: 'OpenAI app sign-in' },
];

test('the first option is the default and an unknown saved key falls back to it', () => {
  assert.equal(resolveSignInChoice(options, null), 'code');
  assert.equal(resolveSignInChoice(options, 'gone'), 'code');
  assert.equal(resolveSignInChoice(options, 'official'), 'official');
  assert.equal(resolveSignInChoice(options, null, 'official'), 'official');
  assert.equal(resolveSignInChoice(options, 'code', 'official'), 'code');
  assert.equal(resolveSignInChoice(options, null, 'gone'), 'code');
});

test('the store keeps one pick per provider, even when it equals the default', () => {
  const local = new MemoryStorage();
  const store = createSignInChoiceStore({ prefix: 'demo-sign-in:', storage: { local } });
  assert.equal(store.read('chatgpt', options), 'code');
  store.write('chatgpt', options, 'official');
  assert.equal(local.getItem('demo-sign-in:chatgpt'), 'official');
  assert.equal(store.read('chatgpt', options), 'official');
  assert.equal(store.read('other', options), 'code');
  store.write('chatgpt', options, 'code');
  assert.equal(local.getItem('demo-sign-in:chatgpt'), 'code');
  assert.equal(store.read('chatgpt', options, 'official'), 'code');
  assert.equal(store.read('fresh', options, 'official'), 'official');
  assert.throws(() => store.write('chatgpt', options, 'nope'), TypeError);
});

test('malformed options are refused', () => {
  assert.throws(() => resolveSignInChoice([], null), TypeError);
  assert.throws(() => resolveSignInChoice([{ key: 'A b', label: 'x' }], null), TypeError);
  assert.throws(() => resolveSignInChoice([{ key: 'a', label: 'x' }, { key: 'a', label: 'y' }], null), TypeError);
  assert.throws(() => createSignInChoiceStore({ prefix: '' }), TypeError);
});
