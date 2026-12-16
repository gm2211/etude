import type { BusyProvider, CredentialKind } from '@byos/core';
/**
 * Where each browser-direct provider lives. All three answer a browser origin (CORS measured live
 * from Motive) and speak the OpenAI-compatible chat-completions shape, so the page calls them
 * directly with the user's own credential. TOKEN RULE: nothing here routes through the site's server.
 */
export type WebSearchMechanism =
  /** OpenRouter's `plugins: [{ id: 'web', ... }]` request field; search runs on OpenRouter's side. */
  | 'openrouter-plugin'
  /** xAI's built-in `tools: [{ type: 'web_search' }]`, which exists only on `${baseUrl}/responses`
   * (sending it to /chat/completions answers 422; the old `search_parameters` answers 410). */
  | 'xai-responses-web-search'
  /** No server-side search on this provider; callers must not claim a search happened. */
  | 'none';

export type CloudEndpoint = {
  baseUrl: string;
  apiKey: string;
  /** Extra headers beyond Authorization/Content-Type. Only OpenRouter uses them (attribution). */
  headers?: Record<string, string>;
  webSearch: WebSearchMechanism;
  /** Who answers, for busy retries and error sentences ("Grok is busy right now"). */
  busy?: BusyProvider;
  /**
   * How requests reach `baseUrl`: `fetch` by default, or a host transport such as the browser-TLS
   * `grok-api` tunnel (`createCodexTlsFetch`) for a host that answers no browser origin.
   */
  fetch?: EndpointFetch;
};

export type EndpointFetch = (input: string, init: RequestInit) => Promise<Response>;

/** The Grok CLI's endpoint: the one place xAI honours a SuperGrok/X Premium+ sign-in. api.x.ai
 * bills the account's API credits instead and answers a plan sign-in without them 403
 * ("personal-team-blocked:spending-limit"). It sends no CORS allow-origin, so browsers reach it
 * through the browser-TLS `grok-api` relay destination. */
export const XAI_PLAN_BASE_URL = 'https://cli-chat-proxy.grok.com/v1';

/** Sends through the endpoint's own transport when it has one. */
export const endpointFetch = (endpoint: CloudEndpoint): EndpointFetch =>
  endpoint.fetch ?? ((input, init) => fetch(input, init));

export type DirectProviderId = 'openrouter' | 'xai' | 'groq' | 'huggingface' | 'gemini';

export const PROVIDER_BASE_URLS: Record<DirectProviderId, string> = {
  openrouter: 'https://openrouter.ai/api/v1',
  xai: 'https://api.x.ai/v1',
  groq: 'https://api.groq.com/openai/v1',
  // Hugging Face Inference Providers, OpenAI-compatible: GET /models, POST /chat/completions.
  // Billed against the caller's own HF account (free tier, PRO credits, then pay-as-you-go).
  huggingface: 'https://router.huggingface.co/v1',
  // The Gemini API's OpenAI-compatible routes (GET /models, POST /chat/completions), billed to the key's
  // Google Cloud project. Answers a browser origin (CORS preflight measured 2026-12-16).
  gemini: 'https://generativelanguage.googleapis.com/v1beta/openai',
};

export type EndpointOptions = {
  /** Shown in OpenRouter's usage dashboard as the calling app. */
  appTitle?: string;
  /** Defaults to the page origin. */
  referer?: string;
  /** Whether the credential is a plan sign-in or an API key; changes rate-limit wording. */
  credential?: CredentialKind;
};

export function endpointFor(provider: DirectProviderId, credential: string, options: EndpointOptions = {}): CloudEndpoint {
  switch (provider) {
    case 'openrouter': {
      const referer = options.referer ?? (typeof window !== 'undefined' ? window.location.origin : '');
      return {
        baseUrl: PROVIDER_BASE_URLS.openrouter,
        apiKey: credential,
        headers: { 'HTTP-Referer': referer, ...(options.appTitle ? { 'X-OpenRouter-Title': options.appTitle } : {}) },
        webSearch: 'openrouter-plugin',
        busy: { name: 'OpenRouter', credential: 'api-key' },
      };
    }
    case 'xai':
      return { baseUrl: PROVIDER_BASE_URLS.xai, apiKey: credential, webSearch: 'xai-responses-web-search', busy: { name: 'Grok', credential: options.credential ?? 'api-key' } };
    case 'groq':
      return { baseUrl: PROVIDER_BASE_URLS.groq, apiKey: credential, webSearch: 'none', busy: { name: 'Groq', credential: 'api-key' } };
    case 'huggingface':
      // No server-side search hook on Inference Providers' chat-completions route; callers must
      // not claim a search happened (see WebSearchMechanism's 'none' doc above).
      return { baseUrl: PROVIDER_BASE_URLS.huggingface, apiKey: credential, webSearch: 'none', busy: { name: 'Hugging Face', credential: 'api-key' } };
    case 'gemini':
      return { baseUrl: PROVIDER_BASE_URLS.gemini, apiKey: credential, webSearch: 'none', busy: { name: 'Gemini', credential: 'api-key' } };
  }
}
