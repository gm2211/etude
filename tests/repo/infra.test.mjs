// Requirement 'Repository settings are declared in Terraform' (openspec/specs/repository/spec.md).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const tf = readFileSync(new URL('../../infra/main.tf', import.meta.url), 'utf8');
const resource = tf.match(/resource "github_repository" "etude" \{([\s\S]*?)\n\}/);
const setting = (name) => resource[1].match(new RegExp(`^\\s*${name}\\s*=\\s*(\\S+)`, 'm'))?.[1];

test('infra declares the etude repository as public with squash-only merges', () => {
  assert.ok(resource, 'github_repository.etude is declared');
  assert.equal(setting('visibility'), '"public"');
  assert.equal(setting('allow_squash_merge'), 'true');
  assert.equal(setting('allow_merge_commit'), 'false');
  assert.equal(setting('allow_rebase_merge'), 'false');
  assert.equal(setting('delete_branch_on_merge'), 'true');
});

test('infra keeps the GitHub token out of the configuration', () => {
  assert.match(tf, /provider "github" \{\}/);
  assert.doesNotMatch(tf, /token\s*=/);
});
