import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
// Built output: sources use NodeNext `.js` imports.
import { classifyProviderError, DEFAULT_SERVICE_ORDER, finalGeminiImage, gemini, GEMINI_API_BASE_URL, GEMINI_API_KEY_URL, GEMINI_DEFAULT_IMAGE_MODEL, geminiThinkingLevel, generateGeminiImages, ProviderRequestError } from '../dist/index.js';
import { providersForCredentialMode } from '@byos/core';

const KEY = 'synthetic-gemini-key-123';

type Call = { url: string; init?: RequestInit };
function fakeFetch(respond: (call: Call) => Response): Call[] {
  const calls: Call[] = [];
  globalThis.fetch = (async (url: string | URL, init?: RequestInit) => {
    const call = { url: String(url), init };
    calls.push(call);
    return respond(call);
  }) as typeof fetch;
  return calls;
}

const data = (value: unknown) => `data: ${JSON.stringify(value)}\n\n`;
function sse(chunks: string[]): Response {
  const encoder = new TextEncoder();
  return new Response(new ReadableStream<Uint8Array>({
    start(controller) { for (const chunk of chunks) controller.enqueue(encoder.encode(chunk)); controller.close(); },
  }), { status: 200 });
}
const json = (value: unknown, status = 200) => new Response(JSON.stringify(value), { status });
const part = (text: string, thought?: boolean) => ({ candidates: [{ content: { parts: [{ text, ...(thought ? { thought } : {}) }] } }] });

async function collect(request: Parameters<ReturnType<typeof gemini>['stream']>[1]) {
  const events = [];
  for await (const event of gemini().stream(KEY, request)) events.push(event);
  return events;
}

const INVALID_KEY = { error: { code: 400, status: 'INVALID_ARGUMENT', message: 'API key not valid. Please pass a valid API key.', details: [{ '@type': 'type.googleapis.com/google.rpc.ErrorInfo', reason: 'API_KEY_INVALID' }] } };
const hi = { model: 'gemini-3-flash', messages: [{ role: 'user' as const, content: 'hi' }] };

test('Gemini lists chat models across pages, filtered, deduped and newest first', async () => {
  const pages = [
    {
      models: [
        { name: 'models/gemini-2.5-flash-lite', displayName: 'Gemini 2.5 Flash-Lite', supportedGenerationMethods: ['generateContent'] },
        { name: 'models/gemini-3.6-flash-preview', supportedGenerationMethods: ['generateContent'], thinking: true },
        { name: 'models/embedding-001', supportedGenerationMethods: ['embedContent'] },
        { name: 'models/gemini-3.6-flash', displayName: 'Gemini 3.6 Flash', supportedGenerationMethods: ['generateContent', 'countTokens'], thinking: true },
        { name: 'models/imagen-4.0-generate', supportedGenerationMethods: ['generateContent'] },
      ],
      nextPageToken: 'next page/1',
    },
    {
      models: [
        { name: 'models/gemini-2.5-flash-lite', supportedGenerationMethods: ['generateContent'] },
        { name: 'models/gemini-4-hydrogen', supportedGenerationMethods: ['generateContent'] },
        { name: 'models/gemini-2.5-flash', supportedGenerationMethods: ['generateContent'], thinking: false },
      ],
    },
  ];
  let page = 0;
  const calls = fakeFetch(() => json(pages[page++]));
  const models = await gemini().listModels(KEY);
  assert.deepEqual(models.map(model => model.id), ['gemini-4-hydrogen', 'gemini-3.6-flash', 'gemini-3.6-flash-preview', 'gemini-2.5-flash-lite', 'gemini-2.5-flash']);
  assert.equal(models[1].name, 'Gemini 3.6 Flash');
  assert.equal(models[0].name, 'Gemini 4 Hydrogen');
  assert.deepEqual(models[1].reasoningEfforts, [{ effort: 'low' }, { effort: 'medium' }, { effort: 'high' }]);
  assert.equal(models[0].reasoningEfforts, undefined);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].url, 'https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000');
  assert.equal(calls[1].url, 'https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000&pageToken=next%20page%2F1');
  for (const call of calls) {
    assert.equal((call.init?.headers as Record<string, string>)['x-goog-api-key'], KEY);
    assert.equal(call.init?.redirect, 'error');
    assert.ok(!call.url.includes(KEY));
  }
});

test('Gemini model paging stops after five pages', async () => {
  const calls = fakeFetch(() => json({ models: [], nextPageToken: 'more' }));
  await gemini().listModels(KEY);
  assert.equal(calls.length, 5);
});

test('Gemini request body: roles, system, search and the key only in a header', async () => {
  const calls = fakeFetch(() => sse([data(part('ok'))]));
  await collect({
    model: 'models/gemini-3-flash',
    messages: [
      { role: 'system', content: 'Be brief.' },
      { role: 'user', content: 'Hello' },
      { role: 'assistant', content: 'Hi there' },
      { role: 'system', content: 'Use plain words.' },
      { role: 'user', content: 'Why?' },
    ],
    webSearch: true,
    effort: 'xhigh',
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash:streamGenerateContent?alt=sse');
  assert.ok(!calls[0].url.includes(KEY));
  const headers = calls[0].init?.headers as Record<string, string>;
  assert.equal(headers['x-goog-api-key'], KEY);
  assert.equal(headers['content-type'], 'application/json');
  assert.equal(calls[0].init?.method, 'POST');
  assert.equal(calls[0].init?.redirect, 'error');
  const body = JSON.parse(String(calls[0].init?.body));
  assert.deepEqual(body, {
    contents: [
      { role: 'user', parts: [{ text: 'Hello' }] },
      { role: 'model', parts: [{ text: 'Hi there' }] },
      { role: 'user', parts: [{ text: 'Why?' }] },
    ],
    systemInstruction: { parts: [{ text: 'Be brief.\n\nUse plain words.' }] },
    tools: [{ googleSearch: {} }],
    generationConfig: { thinkingConfig: { thinkingLevel: 'HIGH' } },
  });
  assert.ok(!String(calls[0].init?.body).includes(KEY));
});

test('Gemini omits system, tools and thinking when none were asked for', async () => {
  const calls = fakeFetch(() => sse([data(part('ok'))]));
  await collect(hi);
  assert.deepEqual(Object.keys(JSON.parse(String(calls[0].init?.body))), ['contents']);
  await collect({ ...hi, effort: 'none' });
  assert.equal(JSON.parse(String(calls[1].init?.body)).generationConfig, undefined);
});

test('Gemini maps every effort to a thinking level', () => {
  const levels = (['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra'] as const).map(effort => geminiThinkingLevel(effort));
  assert.deepEqual(levels, [undefined, 'LOW', 'LOW', 'MEDIUM', 'HIGH', 'HIGH', 'HIGH', 'HIGH']);
  assert.equal(geminiThinkingLevel(undefined), undefined);
});

test('Gemini rejects a model id that is not shaped like one', async () => {
  fakeFetch(() => sse([data(part('ok'))]));
  await assert.rejects(collect({ ...hi, model: 'gemini/../x?key=1' }), (error: ProviderRequestError) => error.status === 400);
  await assert.rejects(collect({ ...hi, model: '' }), (error: ProviderRequestError) => error.status === 400);
});

test('Gemini streams text and thoughts across split SSE chunks, with one usage event', async () => {
  const lines = [
    data({ ...part('Thinking', true), usageMetadata: { promptTokenCount: 5, thoughtsTokenCount: 1 } }),
    data({ ...part('Hel'), usageMetadata: { promptTokenCount: 5, candidatesTokenCount: 1, thoughtsTokenCount: 3 } }),
    data({ ...part('lo'), usageMetadata: { promptTokenCount: 5, candidatesTokenCount: 2, thoughtsTokenCount: 3 } }),
  ].join('');
  const cut = [Math.floor(lines.length / 3), Math.floor(lines.length * 0.7)];
  fakeFetch(() => sse([lines.slice(0, cut[0]), lines.slice(cut[0], cut[1]), lines.slice(cut[1])]));
  assert.deepEqual(await collect(hi), [
    { type: 'reasoning', text: 'Thinking' },
    { type: 'text', text: 'Hel' },
    { type: 'text', text: 'lo' },
    { type: 'usage', inputTokens: 5, outputTokens: 5 },
    { type: 'done' },
  ]);
});

test('Gemini reports searches and sources once each, http(s) only', async () => {
  const grounded = (queries: string[], uris: string[]) => ({
    candidates: [{ content: { parts: [{ text: 'x' }] }, groundingMetadata: { webSearchQueries: queries, groundingChunks: uris.map(uri => ({ web: { uri, title: uri.includes('a.example') ? 'A' : undefined } })) } }],
  });
  fakeFetch(() => sse([
    data(grounded(['weather'], ['https://a.example/1', 'javascript:alert(1)'])),
    data(grounded(['weather', 'news'], ['https://a.example/1', 'https://b.example/2'])),
  ]));
  const events = await collect({ ...hi, webSearch: true });
  assert.deepEqual(events.filter(event => event.type === 'search'), [{ type: 'search', query: 'weather' }, { type: 'search', query: 'news' }]);
  assert.deepEqual(events.filter(event => event.type === 'source').map(event => (event as { source: unknown }).source), [
    { url: 'https://a.example/1', title: 'A' },
    { url: 'https://b.example/2', title: 'https://b.example/2' },
  ]);
});

test('Gemini maps its invalid-key 400 to a 401 the UI reads as auth, for both calls', async () => {
  for (const run of [() => gemini().listModels(KEY), () => collect(hi)]) {
    fakeFetch(() => json(INVALID_KEY, 400));
    await assert.rejects(run(), (error: ProviderRequestError) => {
      assert.equal(error.status, 401);
      assert.equal(error.message, 'Gemini rejected the API key. Check it in Settings.');
      assert.equal(classifyProviderError(error).kind, 'auth');
      return true;
    });
  }
});

test('Gemini leaves other 400s as 400 and never echoes the key', async () => {
  const other = { error: { code: 400, status: 'INVALID_ARGUMENT', message: `Unknown name for ${KEY}`, details: [{ reason: 'SOMETHING_ELSE' }] } };
  for (const run of [() => gemini().listModels(KEY), () => collect(hi)]) {
    fakeFetch(() => json(other, 400));
    await assert.rejects(run(), (error: ProviderRequestError) => {
      assert.equal(error.status, 400);
      assert.equal(classifyProviderError(error).kind, 'unavailable');
      assert.ok(!error.message.includes(KEY));
      return true;
    });
  }
  fakeFetch(() => new Response('not json', { status: 400 }));
  await assert.rejects(collect(hi), (error: ProviderRequestError) => error.status === 400);
});

test('Gemini redacts the key from an error sent inside the stream', async () => {
  fakeFetch(() => sse([data({ error: { message: `Quota hit for ${KEY}` } })]));
  await assert.rejects(collect(hi), (error: ProviderRequestError) => !error.message.includes(KEY) && error.message.includes('[redacted]'));
});

test('Gemini says in plain words when it declined, and when the answer was empty', async () => {
  fakeFetch(() => sse([data({ promptFeedback: { blockReason: 'PROHIBITED_CONTENT: leaked detail' } })]));
  await assert.rejects(collect(hi), (error: ProviderRequestError) => error.message === 'Gemini declined to answer this. Try rephrasing the question.' && !error.message.includes('leaked'));
  for (const finishReason of ['SAFETY', 'PROHIBITED_CONTENT', 'BLOCKLIST', 'SPII', 'RECITATION']) {
    fakeFetch(() => sse([data({ candidates: [{ finishReason }] })]));
    await assert.rejects(collect(hi), (error: ProviderRequestError) => error.message.startsWith('Gemini declined to answer'));
  }
  fakeFetch(() => sse([data({ candidates: [{ finishReason: 'STOP' }] })]));
  await assert.rejects(collect(hi), (error: ProviderRequestError) => error.message === 'Gemini sent back an empty answer. Try again.');
  // Thoughts alone are not an answer.
  fakeFetch(() => sse([data(part('only thinking', true))]));
  await assert.rejects(collect(hi), (error: ProviderRequestError) => error.message === 'Gemini sent back an empty answer. Try again.');
});

test('Gemini is an API-key-only provider that a subscription-only app drops, and sits after Grok', () => {
  const provider = gemini();
  assert.equal(provider.id, 'gemini');
  assert.equal(provider.displayName, 'Gemini');
  assert.equal(provider.webSearch, true);
  assert.deepEqual(provider.availability(), { available: true });
  assert.deepEqual(provider.signIn, [{ kind: 'api-key', hint: 'A Gemini API key from Google AI Studio (aistudio.google.com)', setup: [{ label: 'Create a Gemini API key', url: 'https://aistudio.google.com/apikey' }] }]);
  assert.deepEqual(providersForCredentialMode([provider], 'subscription'), []);
  assert.equal(providersForCredentialMode([provider], 'api-key')[0], provider);
  assert.equal(DEFAULT_SERVICE_ORDER.indexOf('gemini'), DEFAULT_SERVICE_ORDER.indexOf('grok') + 1);
});

test('an image comes from generateContent, the final non-thought image part, with the key only in its header', async () => {
  const calls = fakeFetch(() => json({ candidates: [{ content: { parts: [
    { text: 'here you go' },
    { thought: true, inlineData: { mimeType: 'image/png', data: 'dGhvdWdodA==' } },
    { inlineData: { mimeType: 'image/png', data: 'ZmluYWw=' } },
  ] } }] }));
  const images = await generateGeminiImages(KEY, { prompt: 'a small owl', n: 2, aspectRatio: '16:9' });
  assert.deepEqual(images, [{ mime: 'image/png', base64: 'ZmluYWw=' }, { mime: 'image/png', base64: 'ZmluYWw=' }]);
  assert.equal(calls.length, 2);
  assert.equal(calls[0]!.url, `https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_DEFAULT_IMAGE_MODEL}:generateContent`);
  assert.ok(!calls[0]!.url.includes(KEY));
  assert.equal((calls[0]!.init!.headers as Record<string, string>)['x-goog-api-key'], KEY);
  const body = JSON.parse(String(calls[0]!.init!.body));
  assert.deepEqual(body.generationConfig.responseModalities, ['IMAGE']);
  // Google refuses '16:9' under responseFormat.image (an enum there); imageConfig takes it as written.
  assert.deepEqual(body.generationConfig, { responseModalities: ['IMAGE'], imageConfig: { aspectRatio: '16:9' } });
  assert.equal(body.contents[0].parts[0].text, 'a small owl');
});

test('a refusal never repeats the key, and an answer with no image says so', async () => {
  fakeFetch(() => json({ error: { message: `API key ${KEY} not valid` } }, 400));
  await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl' }), (e: Error) => !e.message.includes(KEY));
  fakeFetch(() => json({ candidates: [{ content: { parts: [{ text: 'I cannot draw that' }] } }] }));
  await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl' }), /without an image/);
  assert.equal(finalGeminiImage({ candidates: [{ content: { parts: [{ inline_data: { mime_type: 'image/webp', data: 'AAAA' } }] } }] })?.mime, 'image/webp');
  assert.equal(finalGeminiImage({ candidates: [{ content: { parts: [{ inlineData: { mimeType: 'text/html', data: 'AAAA' } }] } }] }), undefined);
  await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl', model: '../evil' }), TypeError);
});

test('an image request with a bad key reads as a rejected key', async () => {
  fakeFetch(() => json(INVALID_KEY, 400));
  await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl' }), (e: unknown) => classifyProviderError(e).kind === 'auth');
});

// Vectors shared with the Swift package (ByosCore GeminiAPITests): the same rules in both languages.
const vectors = JSON.parse(readFileSync(new URL('../../core/conformance/gemini.json', import.meta.url), 'utf8'));

test('shared vectors: key, constants and thinking levels', () => {
  assert.equal(vectors.key, KEY);
  assert.equal(GEMINI_API_KEY_URL, vectors.constants.apiKeyUrl);
  assert.equal(GEMINI_API_BASE_URL, vectors.constants.baseUrl);
  assert.equal(GEMINI_DEFAULT_IMAGE_MODEL, vectors.constants.defaultImageModel);
  for (const row of vectors.thinkingLevels) assert.equal(geminiThinkingLevel(row.effort ?? undefined), row.expect ?? undefined, String(row.effort));
});

test('shared vectors: chat bodies and urls', async () => {
  for (const row of vectors.chatBodies) {
    const calls = fakeFetch(() => sse([data(part('ok'))]));
    await collect({ model: row.model, messages: row.messages, webSearch: row.webSearch, effort: row.effort });
    assert.equal(calls[0].url, row.expectUrl, row.name);
    assert.deepEqual(JSON.parse(String(calls[0].init?.body)), row.expect, row.name);
  }
  for (const model of vectors.invalidModelIds) {
    fakeFetch(() => sse([data(part('ok'))]));
    await assert.rejects(collect({ ...hi, model }), (error: ProviderRequestError) => error.status === 400, model);
  }
});

test('shared vectors: the model list', async () => {
  let page = 0;
  const calls = fakeFetch(() => json(vectors.models.pages[page++]));
  const models = await gemini().listModels(KEY);
  assert.deepEqual(models.map(model => ({ id: model.id, name: model.name, ...(model.reasoningEfforts ? { reasoningEfforts: model.reasoningEfforts.map(item => item.effort) } : {}) })), vectors.models.expect);
  assert.deepEqual(calls.map(call => call.url), vectors.models.expectUrls);
});

test('shared vectors: which answers read as a rejected key', async () => {
  for (const row of vectors.invalidKeyStatus) {
    fakeFetch(() => new Response(row.body, { status: row.status }));
    await assert.rejects(collect(hi), (error: ProviderRequestError) => error.status === row.expect, row.name);
  }
});

test('shared vectors: streams', async () => {
  for (const row of vectors.streams) {
    fakeFetch(() => sse(row.chunks));
    if (row.expectError) {
      await assert.rejects(collect(hi), (error: ProviderRequestError) => error.message === row.expectError, row.name);
      continue;
    }
    const events = (await collect(hi)).map(event => (event.type === 'source' ? { type: 'source', ...event.source } : event));
    assert.deepEqual(events, row.expect, row.name);
  }
});

test('shared vectors: image bodies, arguments and extraction', async () => {
  for (const row of vectors.imageBodies) {
    const calls = fakeFetch(() => json({ candidates: [{ content: { parts: [{ inlineData: { mimeType: 'image/png', data: 'ZmluYWw=' } }] } }] }));
    await generateGeminiImages(KEY, { prompt: row.prompt, aspectRatio: row.aspectRatio, model: row.model });
    assert.equal(calls[0].url, row.expectUrl, row.name);
    assert.deepEqual(JSON.parse(String(calls[0].init?.body)), row.expect, row.name);
  }
  for (const model of vectors.invalidImageModels) await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl', model }), TypeError, model);
  for (const aspectRatio of vectors.invalidAspectRatios) await assert.rejects(generateGeminiImages(KEY, { prompt: 'owl', aspectRatio }), TypeError, aspectRatio);
  for (const row of vectors.imageExtraction) assert.deepEqual(finalGeminiImage(row.payload), row.expect ?? undefined, row.name);
});
