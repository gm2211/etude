import {
  emptyResponseMessage,
  friendlyModelName,
  type BusyProvider,
  type ByosProvider,
  type CatalogModel,
  type ChatEvent,
  type ChatRequest,
  type ReasoningEffort,
  type SignInMethod,
  type WebSource,
} from '@byos/core';
import { ProviderRequestError, safeProviderErrorText, sendProviderRequest } from './chat.js';
import { isChatModel } from './catalog.js';
import { iterateSseEvents } from './sse.js';

/**
 * Gemini (Google AI) adapter. Talks to generativelanguage.googleapis.com with an API key from Google
 * AI Studio, sent in the `x-goog-api-key` header (never in a URL). That host answers browser origins
 * for those two headers, so the page or a native app calls it directly; nothing goes through the site's
 * server. Chat streams from `streamGenerateContent`; images come from `generateContent`. Billed to the
 * key's Google Cloud project, where a Google AI Pro or Ultra plan's monthly Developer Program credits apply.
 *
 * API KEY ONLY. A Google AI Pro or Ultra plan sign-in is not offered here: Google's terms keep it
 * inside its own CLI. `@byos/gemini-local` runs that CLI for images; it is never a chat credential.
 *
 * Google answers an invalid key with HTTP 400 (`API_KEY_INVALID`), not 401. Both calls turn that into
 * a 401 before the shared error handling, so `classifyProviderError` says `auth` and the message tells
 * the person to check the key. Any other 400 stays a 400.
 */
export const GEMINI_API_KEY_URL = 'https://aistudio.google.com/apikey';
export const GEMINI_API_BASE_URL = 'https://generativelanguage.googleapis.com/v1beta';
/** Nano Banana 2, the Gemini API's current general image model (ai.google.dev, December 2026). */
export const GEMINI_DEFAULT_IMAGE_MODEL = 'gemini-3.1-flash-image';
const MAX_PAGES = 5;
const BUSY_PROVIDER: BusyProvider = { name: 'Gemini', credential: 'api-key' };
/** The only levels every thinking model accepts. */
const THINKING_EFFORTS: ReasoningEffort[] = ['low', 'medium', 'high'];
/** Finish reasons that mean Gemini refused the question, not that it ran out of things to say. */
const DECLINED_FINISH_REASONS = new Set(['SAFETY', 'PROHIBITED_CONTENT', 'BLOCKLIST', 'SPII', 'RECITATION']);
const DECLINED_MESSAGE = 'Gemini declined to answer this. Try rephrasing the question.';

const headers = (key: string, json: boolean): Record<string, string> => ({
  'x-goog-api-key': key,
  ...(json ? { 'content-type': 'application/json' } : {}),
});

/** Gemini's thinking level for a chosen effort; `none` or no effort leaves the model's own default. */
export function geminiThinkingLevel(effort: ReasoningEffort | undefined): 'LOW' | 'MEDIUM' | 'HIGH' | undefined {
  switch (effort) {
    case 'minimal':
    case 'low': return 'LOW';
    case 'medium': return 'MEDIUM';
    case 'high':
    case 'xhigh':
    case 'max':
    case 'ultra': return 'HIGH';
    default: return undefined;
  }
}

/**
 * Google's invalid-key answer is a 400 whose ErrorInfo reason is `API_KEY_INVALID` (an expired key
 * reads the same way). Returns the same response as a 401 so the shared handling treats it as a
 * rejected key; any other answer is returned untouched, body unread.
 */
async function invalidKeyAs401(response: Response): Promise<Response> {
  if (response.status !== 400) return response;
  const text = await response.text().catch(() => '');
  let payload: { error?: { details?: unknown } } | undefined;
  try { payload = JSON.parse(text); } catch { /* not JSON: stays a 400 */ }
  const details = payload?.error?.details;
  const invalid = Array.isArray(details) && details.some(detail => {
    const reason = detail && typeof detail === 'object' ? (detail as { reason?: unknown }).reason : undefined;
    return typeof reason === 'string' && /^API_KEY_/.test(reason);
  });
  return new Response(text, { status: invalid ? 401 : 400, headers: response.headers });
}

/** `models/gemini-3-flash` or `gemini-3-flash` to the bare id; anything not shaped like an id throws. */
function modelPath(model: string): string {
  const id = model.trim().replace(/^models\//, '');
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(id)) throw new ProviderRequestError('Choose a Gemini model first.', 400);
  return `models/${encodeURIComponent(id)}`;
}

/** The leading version of an id, `gemini-3.6-flash` is [3, 6]; no version sorts last. */
function versionOf(id: string): number[] {
  const match = /(\d+(?:\.\d+)*)/.exec(id);
  return match ? match[1].split('.').map(Number) : [];
}

/** Preview and experimental builds come after the stable model of the same version. */
const isPrerelease = (id: string) => /(?:^|-)(?:preview|exp|experimental)(?:-|$)/.test(id);

/**
 * Newest first for Gemini ids. Every Gemini id carries a plain-word qualifier (`flash`, `pro`,
 * `lite`), so unlike the OpenAI-compatible lists the version leads: 3.6 before 2.5, and `gemini-4-x`
 * before both. Within a version a stable id precedes its preview/exp build; the rest keep Google's order.
 */
function sortGeminiModels<T extends { id: string }>(models: T[]): T[] {
  return models
    .map((model, index) => ({ model, index, version: versionOf(model.id), pre: isPrerelease(model.id) ? 1 : 0 }))
    .sort((a, b) => {
      for (let i = 0; i < Math.max(a.version.length, b.version.length); i += 1) {
        const diff = (b.version[i] ?? -1) - (a.version[i] ?? -1);
        if (diff !== 0) return diff;
      }
      return a.pre - b.pre || a.index - b.index;
    })
    .map(entry => entry.model);
}

type GeminiModelRow = { name?: unknown; displayName?: unknown; supportedGenerationMethods?: unknown; thinking?: unknown };

/** One page of GET /models to picker rows: chat-capable only, repeats dropped, ids without `models/`. */
export function parseGeminiModels(rows: unknown, seen = new Set<string>()): CatalogModel[] {
  if (!Array.isArray(rows)) return [];
  const models: CatalogModel[] = [];
  for (const raw of rows as GeminiModelRow[]) {
    if (!raw || typeof raw.name !== 'string') continue;
    const id = raw.name.replace(/^models\//, '');
    if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(id) || seen.has(id) || !isChatModel(id)) continue;
    if (!Array.isArray(raw.supportedGenerationMethods) || !raw.supportedGenerationMethods.includes('generateContent')) continue;
    seen.add(id);
    models.push({
      id,
      name: typeof raw.displayName === 'string' && raw.displayName.trim() ? raw.displayName.trim() : friendlyModelName(id),
      ...(raw.thinking === true ? { reasoningEfforts: THINKING_EFFORTS.map(effort => ({ effort })) } : {}),
    });
  }
  return models;
}

export async function listGeminiModels(key: string, signal?: AbortSignal): Promise<CatalogModel[]> {
  const models: CatalogModel[] = [];
  const seen = new Set<string>();
  let pageToken = '';
  for (let page = 0; page < MAX_PAGES; page += 1) {
    const url = `${GEMINI_API_BASE_URL}/models?pageSize=1000${pageToken ? `&pageToken=${encodeURIComponent(pageToken)}` : ''}`;
    const response = await sendProviderRequest(
      async () => invalidKeyAs401(await fetch(url, { headers: headers(key, false), signal, redirect: 'error' })),
      { provider: BUSY_PROVIDER, signal, secrets: [key] },
    );
    const payload = await response.json().catch(() => ({})) as { models?: unknown; nextPageToken?: unknown };
    models.push(...parseGeminiModels(payload.models, seen));
    if (typeof payload.nextPageToken !== 'string' || !payload.nextPageToken) break;
    pageToken = payload.nextPageToken;
  }
  return sortGeminiModels(models);
}

type GeminiChunk = {
  candidates?: Array<{
    content?: { parts?: Array<{ text?: unknown; thought?: unknown }> };
    finishReason?: unknown;
    groundingMetadata?: { webSearchQueries?: unknown; groundingChunks?: unknown };
  }>;
  promptFeedback?: { blockReason?: unknown };
  usageMetadata?: { promptTokenCount?: unknown; candidatesTokenCount?: unknown; thoughtsTokenCount?: unknown };
  error?: unknown;
};

const count = (value: unknown) => (typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : undefined);

/** Streams POST models/{id}:streamGenerateContent as ChatEvents. System messages become `systemInstruction`. */
export async function* streamGemini(key: string, request: ChatRequest): AsyncGenerator<ChatEvent> {
  const system = request.messages.filter(message => message.role === 'system').map(message => message.content).join('\n\n');
  const level = geminiThinkingLevel(request.effort);
  const body = {
    contents: request.messages
      .filter(message => message.role !== 'system')
      .map(message => ({ role: message.role === 'assistant' ? 'model' : 'user', parts: [{ text: message.content }] })),
    ...(system ? { systemInstruction: { parts: [{ text: system }] } } : {}),
    // Google's own search tool: Google runs the searches and bills the key.
    ...(request.webSearch ? { tools: [{ googleSearch: {} }] } : {}),
    ...(level ? { generationConfig: { thinkingConfig: { thinkingLevel: level } } } : {}),
  };
  const url = `${GEMINI_API_BASE_URL}/${modelPath(request.model)}:streamGenerateContent?alt=sse`;
  const response = await sendProviderRequest(
    async () => invalidKeyAs401(await fetch(url, { method: 'POST', signal: request.signal, redirect: 'error', headers: headers(key, true), body: JSON.stringify(body) })),
    { provider: BUSY_PROVIDER, lane: request.lane, signal: request.signal, secrets: [key] },
  );
  if (!response.body) throw new ProviderRequestError('Gemini sent an empty response. Try again.', response.status);
  let wroteText = false;
  let declined = false;
  let usage: GeminiChunk['usageMetadata'];
  const queries = new Set<string>();
  const urls = new Set<string>();
  const reader = response.body.getReader();
  try {
    for await (const event of iterateSseEvents(reader)) {
      if (event.type !== 'data') continue;
      let chunk: GeminiChunk;
      try { chunk = JSON.parse(event.data) as GeminiChunk; } catch { continue; }
      if (chunk.error) throw new ProviderRequestError(safeProviderErrorText(chunk, key) ?? 'Gemini stopped with an error.', 200);
      const blockReason = chunk.promptFeedback?.blockReason;
      if (typeof blockReason === 'string' && blockReason && blockReason !== 'BLOCK_REASON_UNSPECIFIED') declined = true;
      if (chunk.usageMetadata) usage = chunk.usageMetadata;
      const candidate = chunk.candidates?.[0];
      if (!candidate) continue;
      if (typeof candidate.finishReason === 'string' && DECLINED_FINISH_REASONS.has(candidate.finishReason)) declined = true;
      for (const part of candidate.content?.parts ?? []) {
        if (typeof part?.text !== 'string' || !part.text) continue;
        if (part.thought === true) { yield { type: 'reasoning', text: part.text }; continue; }
        wroteText = true;
        yield { type: 'text', text: part.text };
      }
      const grounding = candidate.groundingMetadata;
      if (Array.isArray(grounding?.webSearchQueries)) {
        for (const query of grounding.webSearchQueries) {
          if (typeof query !== 'string' || !query.trim() || queries.has(query)) continue;
          queries.add(query);
          yield { type: 'search', query: query.trim().slice(0, 400) };
        }
      }
      if (Array.isArray(grounding?.groundingChunks)) {
        for (const item of grounding.groundingChunks as Array<{ web?: { uri?: unknown; title?: unknown } }>) {
          const uri = item?.web?.uri;
          if (typeof uri !== 'string' || !/^https?:\/\//i.test(uri) || urls.has(uri)) continue;
          urls.add(uri);
          const title = item?.web?.title;
          const source: WebSource = { url: uri, title: typeof title === 'string' && title.trim() ? title.trim() : uri };
          yield { type: 'source', source };
        }
      }
    }
  } finally {
    await reader.cancel().catch(() => undefined);
    try { reader.releaseLock(); } catch { /* A pending read releases it when settled. */ }
  }
  if (!wroteText) throw new ProviderRequestError(declined ? DECLINED_MESSAGE : emptyResponseMessage(BUSY_PROVIDER), 200);
  // Usage is cumulative and repeats on every chunk: one event, from the last.
  if (usage) {
    const candidates = count(usage.candidatesTokenCount);
    const thoughts = count(usage.thoughtsTokenCount);
    yield {
      type: 'usage',
      inputTokens: count(usage.promptTokenCount),
      outputTokens: candidates === undefined && thoughts === undefined ? undefined : (candidates ?? 0) + (thoughts ?? 0),
    };
  }
  yield { type: 'done' };
}

const API_KEY_METHOD: SignInMethod = {
  kind: 'api-key',
  hint: 'A Gemini API key from Google AI Studio (aistudio.google.com)',
  setup: [{ label: 'Create a Gemini API key', url: GEMINI_API_KEY_URL }],
};

/**
 * Gemini with an API key (pay-as-you-go or Google's free tier). A Google AI Pro/Ultra plan is not a
 * chat credential here; see the note at the top of this file.
 */
export function gemini(): ByosProvider {
  return {
    id: 'gemini',
    displayName: 'Gemini',
    signIn: [API_KEY_METHOD],
    availability: () => ({ available: true }),
    webSearch: true,
    listModels: (token, signal) => listGeminiModels(token, signal),
    stream: (token, request) => streamGemini(token, request),
  };
}

const bare = (id: string) => id.replace(/^models\//, '');

export type GeminiImageRequest = {
  prompt: string;
  /** 1 to 4; one call each. */
  n?: number;
  model?: string;
  /** Such as '1:1', '16:9' or '2:3'. The model's default (1:1) when omitted. */
  aspectRatio?: string;
  signal?: AbortSignal;
  fetch?: (input: string, init: RequestInit) => Promise<Response>;
};
export type GeminiImage = { mime: string; base64: string };

type Part = { text?: unknown; thought?: unknown; inlineData?: { mimeType?: unknown; data?: unknown }; inline_data?: { mime_type?: unknown; data?: unknown } };
const IMAGE_MIME = /^image\/(png|jpeg|webp|gif)$/;

/** The final image of one `generateContent` answer: the last image part that is not an interim thought. */
export function finalGeminiImage(payload: unknown): GeminiImage | undefined {
  const parts = (payload as { candidates?: Array<{ content?: { parts?: Part[] } }> })?.candidates?.[0]?.content?.parts;
  let found: GeminiImage | undefined;
  for (const part of Array.isArray(parts) ? parts : []) {
    if (part?.thought === true) continue;
    const mime = part.inlineData?.mimeType ?? part.inline_data?.mime_type;
    const data = part.inlineData?.data ?? part.inline_data?.data;
    if (typeof mime === 'string' && IMAGE_MIME.test(mime) && typeof data === 'string' && /^[A-Za-z0-9+/=]+$/.test(data)) found = { mime, base64: data };
  }
  return found;
}

/** Makes images with a Gemini image model (Nano Banana) on the key's project. */
export async function generateGeminiImages(apiKey: string, request: GeminiImageRequest): Promise<GeminiImage[]> {
  const n = request.n ?? 1;
  if (!request.prompt.trim()) throw new TypeError('A prompt is required.');
  if (!Number.isInteger(n) || n < 1 || n > 4) throw new TypeError('n must be 1 to 4.');
  const model = bare(request.model ?? GEMINI_DEFAULT_IMAGE_MODEL);
  if (!/^[a-z0-9][a-z0-9.-]{0,99}$/.test(model)) throw new TypeError('Invalid model.');
  if (request.aspectRatio !== undefined && !/^\d{1,2}:\d{1,2}$/.test(request.aspectRatio)) throw new TypeError('Invalid aspect ratio.');
  const send = request.fetch ?? ((input: string, init: RequestInit) => fetch(input, init));
  const body = JSON.stringify({
    contents: [{ parts: [{ text: request.prompt }] }],
    generationConfig: { responseModalities: ['IMAGE'], ...(request.aspectRatio ? { imageConfig: { aspectRatio: request.aspectRatio } } : {}) },
  });
  const images: GeminiImage[] = [];
  for (let i = 0; i < n; i++) {
    const response = await sendProviderRequest(async () => invalidKeyAs401(await send(`${GEMINI_API_BASE_URL}/models/${model}:generateContent`, {
      method: 'POST', signal: request.signal, redirect: 'error', credentials: 'omit',
      headers: headers(apiKey, true), body,
    })), { provider: BUSY_PROVIDER, signal: request.signal, secrets: [apiKey] });
    const image = finalGeminiImage(await response.json().catch(() => undefined));
    if (!image) throw new ProviderRequestError('Gemini answered without an image. Try a different prompt.', 502);
    images.push(image);
  }
  return images;
}
