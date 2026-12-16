import { requireStoragePrefix, resolveStorage, safeGet, safeRemove, safeSet, type ByosStorage } from './storage.js';

/**
 * Picking one sign-in method when a provider offers several ways to reach the same subscription
 * (ChatGPT: the Codex device-code sign-in or OpenAI's official Sign in with ChatGPT). Either can be
 * withdrawn by the provider, so the person keeps both and picks one; the panel then shows only the
 * picked one, under a visible switch or an Advanced fold. Keys are stable strings the host names, so the store outlives a reordering.
 */
export type SignInChoiceOption = {
  /** Stable key, also what the store saves: `[a-z0-9][a-z0-9_-]{0,63}`. */
  key: string;
  /** Short name for the menu ("Code (Codex)"). */
  label: string;
  /** One sentence under the menu while this option is picked. */
  detail?: string;
};

const KEY = /^[a-z0-9][a-z0-9_-]{0,63}$/;

/** Throws on an empty list, a malformed or duplicate key, or an empty label. */
export function assertSignInChoiceOptions(options: readonly SignInChoiceOption[]): void {
  if (!Array.isArray(options) || options.length === 0) throw new TypeError('Sign-in choice needs at least one option.');
  const seen = new Set<string>();
  for (const option of options) {
    if (!option || typeof option.key !== 'string' || !KEY.test(option.key)) throw new TypeError('Sign-in choice keys must match [a-z0-9][a-z0-9_-]{0,63}.');
    if (seen.has(option.key)) throw new TypeError(`Duplicate sign-in choice key: ${option.key}`);
    if (typeof option.label !== 'string' || !option.label.trim()) throw new TypeError('Sign-in choice labels must not be empty.');
    seen.add(option.key);
  }
}

/** `saved` when it names an option, else `defaultKey` when it names one, else the first option's key. */
export function resolveSignInChoice(options: readonly SignInChoiceOption[], saved: string | null | undefined, defaultKey?: string): string {
  assertSignInChoiceOptions(options);
  if (options.some(option => option.key === saved)) return saved as string;
  return options.some(option => option.key === defaultKey) ? defaultKey as string : options[0]!.key;
}

export type SignInChoiceStore = {
  /** The picked key for `providerId`, or the default (`defaultKey`, else the first option) when nothing valid is saved. */
  read: (providerId: string, options: readonly SignInChoiceOption[], defaultKey?: string) => string;
  /** Saves `key`; an unknown key is refused. The pick is kept even when it equals the default, so a later default change doesn't move the person. */
  write: (providerId: string, options: readonly SignInChoiceOption[], key: string) => void;
  clear: (providerId: string) => void;
};

/** A per-provider pick, kept in local storage under `prefix + providerId`. Never holds a credential. */
export function createSignInChoiceStore(options: { prefix: string; storage?: ByosStorage }): SignInChoiceStore {
  const prefix = requireStoragePrefix(options.prefix);
  const storage = () => resolveStorage(options.storage).local;
  return {
    read: (providerId, choices, defaultKey) => resolveSignInChoice(choices, safeGet(storage(), prefix + providerId), defaultKey),
    write: (providerId, choices, key) => {
      assertSignInChoiceOptions(choices);
      if (!choices.some(option => option.key === key)) throw new TypeError(`Unknown sign-in choice: ${key}`);
      safeSet(storage(), prefix + providerId, key);
    },
    clear: providerId => safeRemove(storage(), prefix + providerId),
  };
}
