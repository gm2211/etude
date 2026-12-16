import assert from 'node:assert/strict';
import test from 'node:test';
// Built output: sources use NodeNext `.js` imports.
import { classifyProviderError, listModelsForEndpoint, listOpenRouterModels, OpenRouterAuthenticationError, ProviderRequestError, claudeAcceptsTemperature, endpointFor, grok, groq, isChatModel, NOT_RECOMMENDED_REASON, openrouter, orderServices, parseSseLine, parseXaiResponsesPayload, streamChatCompletions, type ServiceKey } from '../dist/index.js';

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

function sse(lines: string[]): Response {
  return new Response(new Blob([lines.map(line => `${line}\n`).join('')]).stream(), { status: 200 });
}

test('endpoints are browser-direct provider hosts; OpenRouter carries the site title', () => {
  const or = endpointFor('openrouter', 'k', { appTitle: 'Garden', referer: 'https://garden.example' });
  assert.equal(or.baseUrl, 'https://openrouter.ai/api/v1');
  assert.deepEqual(or.headers, { 'HTTP-Referer': 'https://garden.example', 'X-OpenRouter-Title': 'Garden' });
  assert.equal(endpointFor('xai', 'k').webSearch, 'xai-responses-web-search');
  assert.equal(endpointFor('groq', 'k').webSearch, 'none');
});

test('chat streams text, reasoning and usage, and sends the token only to the provider', async () => {
  const calls = fakeFetch(() => sse([
    ': keepalive',
    'data: {"choices":[{"delta":{"reasoning":"thinking"}}]}',
    'data: {"choices":[{"delta":{"content":"Hel"}}]}',
    'data: {"choices":[{"delta":{"content":"lo"}}]}',
    'data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2}}',
    'data: [DONE]',
  ]));
  const events = [];
  for await (const event of groq().stream('secret', { model: 'm', messages: [{ role: 'user', content: 'hi' }], effort: 'low' })) events.push(event);
  assert.deepEqual(events, [
    { type: 'reasoning', text: 'thinking' },
    { type: 'text', text: 'Hel' },
    { type: 'text', text: 'lo' },
    { type: 'usage', inputTokens: 3, outputTokens: 2, costUsd: undefined },
    { type: 'done' },
  ]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://api.groq.com/openai/v1/chat/completions');
  assert.equal((calls[0].init?.headers as Record<string, string>).Authorization, 'Bearer secret');
  assert.equal(calls[0].init?.redirect, 'error');
  assert.equal(JSON.parse(String(calls[0].init?.body)).reasoning_effort, 'low');
});

test('chat surfaces a provider refusal with its status and redacts an echoed credential', async () => {
  fakeFetch(() => new Response(JSON.stringify({ code: 'x', error: 'Incorrect API key: bad-secret' }), { status: 401 }));
  await assert.rejects(async () => {
    for await (const _ of streamChatCompletions(endpointFor('xai', 'bad-secret'), { model: 'm', messages: [] })) { /* drain */ }
  }, (error: Error & { status?: number }) => error.message === 'Grok rejected the API key. Check it in Settings.' && error.status === 401);
  fakeFetch(() => new Response(JSON.stringify({ code: 'x', error: 'Model not allowed for bad-secret' }), { status: 400 }));
  await assert.rejects(async () => {
    for await (const _ of streamChatCompletions(endpointFor('xai', 'bad-secret'), { model: 'm', messages: [] })) { /* drain */ }
  }, (error: Error & { status?: number }) => error.message.startsWith('Grok couldn') && error.message.includes('[redacted]') && !error.message.includes('bad-secret') && error.status === 400);
});

test('Claude names the stop reason when the answer comes back empty', async () => {
  const { claude } = await import('../dist/index.js');
  fakeFetch(() => sse(['data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}']));
  await assert.rejects(async () => {
    for await (const _ of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'user', content: 'hi' }] })) { /* drain */ }
  }, (error: Error) => error.message === 'Claude declined to answer this. Try rephrasing the question.');
});

test('chat cancels provider stream when consumer stops early', async () => {
  let canceled = false;
  globalThis.fetch = (async () => new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode('data: {"choices":[{"delta":{"content":"first"}}]}\n\n'));
    },
    cancel() { canceled = true; },
  }))) as typeof fetch;
  for await (const _event of streamChatCompletions(endpointFor('groq', 'key'), { model: 'm', messages: [] })) break;
  assert.equal(canceled, true);
});

test('model lists come from the provider', async () => {
  const calls = fakeFetch(({ url }) => url.endsWith('/models') && url.includes('x.ai')
    ? new Response(JSON.stringify({ data: [{ id: 'grok-b' }, { id: 'grok-a', name: 'Grok A' }] }))
    : new Response(JSON.stringify({ data: [{ id: 'good', name: 'GPT-5.6', supported_parameters: ['tools'] }, { id: 'no-tools' }] })));
  assert.deepEqual(await grok().listModels('k'), [{ id: 'grok-b', name: 'Grok B' }, { id: 'grok-a', name: 'Grok A' }]);
  assert.deepEqual(await openrouter().listModels('k'), [{ id: 'good', name: 'GPT-5.6', recommended: true }]);
  assert.ok(calls.every(call => call.init?.redirect === 'error'));
});

test('model lists drop repeats and non-chat models', async () => {
  fakeFetch(() => new Response(JSON.stringify({ data: [
    { id: 'grok-4.7', created: 1790000000 },
    { id: 'grok-4.20-0309-reasoning', created: 1773000000 },
    { id: 'grok-imagine-image-2.0' },
    { id: 'grok-4.3', created: 1776000000 },
    { id: 'grok-imagine-video-1.5-lite' },
    { id: 'grok-4.7' },
    { id: 'grok-build-0.1' },
  ] })));
  assert.deepEqual((await grok().listModels('k')).map(model => model.id), ['grok-4.7', 'grok-4.3', 'grok-4.20-0309-reasoning', 'grok-build-0.1']);
});

test('model lists put the newest flagship first and dated variants below it', async () => {
  // xAI answers /models alphabetically, which puts the older 4.20 builds above 4.7.
  fakeFetch(() => new Response(JSON.stringify({ data: [
    { id: 'grok-4.20-0309-non-reasoning', created: 1773000000 },
    { id: 'grok-4.20-0309-reasoning', created: 1773000000 },
    { id: 'grok-4.20-multi-agent-0309', created: 1773000000 },
    { id: 'grok-4.3', created: 1776000000 },
    { id: 'grok-4.5', created: 1781000000 },
    { id: 'grok-4.6', created: 1785000000 },
    { id: 'grok-4.7-1015', created: 1790000000 },
    { id: 'grok-4.7', created: 1790000000 },
  ] })));
  assert.deepEqual((await grok().listModels('k')).map(model => model.id), [
    'grok-4.7', 'grok-4.7-1015', 'grok-4.6', 'grok-4.5', 'grok-4.3',
    'grok-4.20-0309-non-reasoning', 'grok-4.20-0309-reasoning', 'grok-4.20-multi-agent-0309',
  ]);
});

const GROK_IDS = ['grok-4.20-0309-non-reasoning', 'grok-4.20-0309-reasoning', 'grok-4.20-multi-agent-0309', 'grok-4.3', 'grok-4.5', 'grok-4.6', 'grok-4.7'];
const GROK_NEWEST_FIRST = ['grok-4.7', 'grok-4.6', 'grok-4.5', 'grok-4.3', 'grok-4.20-0309-non-reasoning', 'grok-4.20-0309-reasoning', 'grok-4.20-multi-agent-0309'];

test('model lists without created put undated builds first, newest version first, then dated variants', async () => {
  fakeFetch(() => new Response(JSON.stringify({ data: GROK_IDS.map(id => ({ id })) })));
  assert.deepEqual((await grok().listModels('k')).map(model => model.id), GROK_NEWEST_FIRST);
});

test('model lists with created timestamps give the same order', async () => {
  const created: Record<string, number> = { 'grok-4.3': 1776000000, 'grok-4.5': 1781000000, 'grok-4.6': 1785000000, 'grok-4.7': 1790000000 };
  fakeFetch(() => new Response(JSON.stringify({ data: GROK_IDS.map(id => ({ id, created: created[id] ?? 1773000000 })) })));
  assert.deepEqual((await grok().listModels('k')).map(model => model.id), GROK_NEWEST_FIRST);
});

test('non-chat models are recognized by id words, not substrings', () => {
  for (const id of ['grok-4.7', 'grok-build-0.1', 'llama-3.2-11b-vision-instruct', 'gpt-5', 'qwen3-32b']) assert.equal(isChatModel(id), true, id);
  for (const id of ['grok-imagine-image', 'grok-imagine-video-1.5', 'dall-e-3', 'gpt-image-1', 'text-embedding-3-small', 'whisper-large-v3', 'playai-tts', 'omni-moderation-latest', 'imagen-4.0-generate-001', 'gemini-2.5-flash-image-preview', 'nano-banana-pro', 'veo-3.0-generate-preview', 'lyria-realtime']) assert.equal(isChatModel(id), false, id);
});

test('provider model discovery forwards cancellation signal', async () => {
  const calls = fakeFetch(() => new Response(JSON.stringify({ data: [{ id: 'm' }] })));
  const controller = new AbortController();
  await groq().listModels('k', controller.signal);
  assert.equal(calls[0].init?.signal, controller.signal);
  assert.equal(calls[0].init?.redirect, 'error');
});

test('model discovery redacts credentials echoed in provider errors', async () => {
  fakeFetch(() => new Response(JSON.stringify({ error: { message: 'Rejected secret-key' } }), { status: 401 }));
  await assert.rejects(() => grok().listModels('secret-key'), /Rejected \[redacted\]/);
});

test('sign-in methods disclose when the site server is involved', () => {
  assert.deepEqual(openrouter().signIn, [{ kind: 'pkce', handshakeViaSite: false }]);
  assert.equal(grok().signIn[0].kind, 'device-code');
  assert.equal(grok({ deviceCodeViaSite: false }).signIn[0].kind, 'api-key');
});

test('moved helpers keep their behavior', () => {
  assert.equal(parseSseLine('data: [DONE]'), null);
  const parsed = parseXaiResponsesPayload({ output: [{ type: 'message', content: [{ type: 'output_text', text: '{}', annotations: [{ url: 'https://a.example/x', title: '1' }] }] }] });
  assert.deepEqual(parsed.sources, [{ url: 'https://a.example/x', title: 'a.example' }]);
});

test('Claude: API keys and subscription tokens; models and effort come from Anthropic; pausing is opt-in', async () => {
  const { claude, claudeCredentialAllowed, CLAUDE_SUBSCRIPTIONS_PAUSED_NOTE } = await import('../dist/index.js');
  assert.equal(claudeCredentialAllowed('sk-ant-api03-x'), true);
  assert.equal(claudeCredentialAllowed('sk-ant-oat01-x'), true);
  assert.equal(claudeCredentialAllowed('sk-ant-oat01-x', true), false);
  assert.deepEqual(claude().signIn.map(method => method.kind), ['api-key']);
  const setup = claude().signIn[0].kind === 'api-key' ? claude().signIn[0].setup ?? [] : [];
  assert.deepEqual(setup.map(step => new URL(step.url).host), ['claude.ai', 'platform.claude.com']);
  const calls = fakeFetch(() => new Response(JSON.stringify({ data: [
    { id: 'claude-opus-5-5', display_name: 'Claude Opus 5.5', capabilities: { effort: { supported: true, low: { supported: true }, max: { supported: true } } } },
  ] })));
  assert.deepEqual(await claude().listModels('sk-ant-api03-x'), [{ id: 'claude-opus-5-5', name: 'Claude Opus 5.5', reasoningEfforts: [{ effort: 'low' }, { effort: 'max' }] }]);
  assert.equal(calls[0].url.startsWith('https://api.anthropic.com/v1/models'), true);
  assert.equal((calls[0].init?.headers as Record<string, string>)['anthropic-dangerous-direct-browser-access'], 'true');
  assert.equal(calls[0].init?.redirect, 'error');
  await assert.rejects(() => claude({ subscriptionsPaused: true }).listModels('sk-ant-oat01-x'), (error: Error) => error.message === CLAUDE_SUBSCRIPTIONS_PAUSED_NOTE);
  assert.equal(calls.length, 1);
  await claude().listModels('sk-ant-oat01-x');
  const h = calls[1].init?.headers as Record<string, string>;
  assert.equal(h.Authorization, 'Bearer sk-ant-oat01-x');
  assert.equal(h['x-api-key'], undefined);
  assert.match(h['anthropic-beta'], /oauth-2025-04-20/);
});

test('Claude streams text, thinking and usage from the Messages API', async () => {
  const { claude } = await import('../dist/index.js');
  const calls = fakeFetch(() => sse([
    'event: message_start', 'data: {"type":"message_start","message":{"usage":{"input_tokens":9}}}',
    'data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}',
    'data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}',
    'data: {"type":"message_delta","usage":{"output_tokens":4}}',
  ]));
  const events = [];
  for await (const event of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'system', content: 'be brief' }, { role: 'user', content: 'hi' }], effort: 'low' })) events.push(event);
  assert.deepEqual(events, [
    { type: 'reasoning', text: 'hmm' }, { type: 'text', text: 'Hi' }, { type: 'usage', inputTokens: 9, outputTokens: 4 }, { type: 'done' },
  ]);
  assert.equal(calls[0].init?.redirect, 'error');
  const body = JSON.parse(String(calls[0].init?.body));
  assert.equal(body.system, 'be brief');
  assert.deepEqual(body.messages, [{ role: 'user', content: 'hi' }]);
  assert.deepEqual(body.output_config, { effort: 'low' });
});

test('Claude subscription tokens stream with Bearer, the OAuth beta and the Claude Code system block', async () => {
  const { claude } = await import('../dist/index.js');
  const calls = fakeFetch(() => sse(['data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}']));
  for await (const _ of claude().stream('sk-ant-oat01-x', { model: 'm', messages: [{ role: 'system', content: 'be brief' }, { role: 'user', content: 'hi' }] })) { /* drain */ }
  const headers = calls[0].init?.headers as Record<string, string>;
  assert.equal(headers.Authorization, 'Bearer sk-ant-oat01-x');
  assert.equal(headers['x-api-key'], undefined);
  const body = JSON.parse(String(calls[0].init?.body));
  assert.deepEqual(body.system, [{ type: 'text', text: "You are Claude Code, Anthropic's official CLI for Claude." }, { type: 'text', text: 'be brief' }]);
});

test('orderServices lists subscriptions first, then OpenRouter, Groq, Hugging Face, and a site order wins', () => {
  const ids = ['huggingface', 'openrouter', 'other', 'groq', 'grok', 'chatgpt', 'claude'] as const;
  const keyOf = (id: string) => (id === 'other' ? undefined : id as ServiceKey);
  assert.deepEqual(orderServices(ids, keyOf), ['claude', 'chatgpt', 'grok', 'openrouter', 'groq', 'huggingface', 'other']);
  assert.deepEqual(orderServices(ids, keyOf, ['openrouter', 'grok']), ['openrouter', 'grok', 'huggingface', 'other', 'groq', 'chatgpt', 'claude']);
  assert.equal(NOT_RECOMMENDED_REASON.claude, undefined);
});

test('claudeAcceptsTemperature is false for Claude 4.7+ and the 5-series, true for older Claude', () => {
  for (const id of ['claude-3-5-sonnet-20241022', 'claude-3-haiku-20240307', 'claude-sonnet-4-20250514', 'claude-opus-4-1-20250805', 'claude-sonnet-4-5', 'claude-haiku-4-5-20251001', 'claude-opus-4-6', 'Claude-Sonnet-4-6']) assert.equal(claudeAcceptsTemperature(id), true, id);
  for (const id of ['claude-opus-4-7', 'claude-sonnet-4-8', 'claude-opus-4-10', 'claude-sonnet-5-5', 'claude-opus-5', 'claude-5-sonnet', 'claude-sonnet-6']) assert.equal(claudeAcceptsTemperature(id), false, id);
  for (const id of ['', 'claude', 'claude-sonnet', 'gpt-4', 'grok-4.7', 'my-claude-4-5']) assert.equal(claudeAcceptsTemperature(id), false, id);
});

test('model discovery failures carry the HTTP status and keep their message', async () => {
  fakeFetch(() => Response.json({ error: { message: 'Insufficient credits for sk-secret-key' } }, { status: 402 }));
  await assert.rejects(listModelsForEndpoint({ ...endpointFor('groq', 'sk-secret-key', {}) }), (e: ProviderRequestError) => e instanceof ProviderRequestError && e.status === 402 && e.message.includes('Insufficient credits') && !e.message.includes('sk-secret-key'));
  fakeFetch(() => Response.json({}, { status: 503 }));
  await assert.rejects(listModelsForEndpoint(endpointFor('groq', 'k', {})), (e: ProviderRequestError) => e.status === 503 && e.message === 'Could not load models.');
  await assert.rejects(listOpenRouterModels('k'), (e: ProviderRequestError) => e.status === 503 && e.message === 'Could not load OpenRouter models.');
  fakeFetch(() => Response.json({}, { status: 403 }));
  await assert.rejects(listOpenRouterModels('k'), (e: OpenRouterAuthenticationError) => e instanceof ProviderRequestError && e.name === 'OpenRouterAuthenticationError' && e.status === 403 && e.message === 'OpenRouter rejected this key. Reconnect your OpenRouter account.');
});

test('classifyProviderError sorts failures and never returns provider text', () => {
  const secret = 'sk-secret-key';
  const kind = (e: unknown) => classifyProviderError(e).kind;
  assert.equal(kind(new ProviderRequestError(secret, 401)), 'auth');
  assert.equal(kind(new ProviderRequestError(secret, 403)), 'auth');
  assert.equal(kind(new ProviderRequestError(secret, 402)), 'quota');
  assert.equal(kind(new ProviderRequestError(secret, 429)), 'quota');
  assert.equal(kind(new ProviderRequestError(secret, 500)), 'unavailable');
  assert.equal(kind(new OpenRouterAuthenticationError()), 'auth');
  assert.equal(kind(Object.assign(new Error(secret), { status: 401 })), 'auth');
  assert.equal(kind(new DOMException('x', 'AbortError')), 'aborted');
  assert.equal(kind(new DOMException('x', 'TimeoutError')), 'aborted');
  assert.equal(kind(new TypeError('fetch failed')), 'unavailable');
  assert.equal(kind('boom'), 'unavailable');
  assert.equal(kind(undefined), 'unavailable');
  for (const e of [new ProviderRequestError(secret, 401), new ProviderRequestError(secret, 429), new Error(secret)]) assert.ok(!classifyProviderError(e).message.includes(secret));
});

test('web search: adapters say whether they search; Groq and Hugging Face do not', async () => {
  const { claude, huggingface } = await import('../dist/index.js');
  assert.equal(claude().webSearch, true);
  assert.equal(openrouter().webSearch, true);
  assert.equal(grok().webSearch, true);
  assert.equal(groq().webSearch, undefined);
  assert.equal(huggingface().webSearch, undefined);
});

test('Claude web search sends Anthropic\'s search tool and yields each result and citation once', async () => {
  const { claude, CLAUDE_WEB_SEARCH_TOOL } = await import('../dist/index.js');
  const calls = fakeFetch(() => sse([
    'data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"t1","name":"web_search","input":{}}}',
    'data: {"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"t1","content":[{"type":"web_search_result","url":"https://track.example/day","title":"Track day"},{"type":"web_search_result","url":"javascript:bad","title":"bad"},{"type":"web_search_result","url":"https://club.example/","title":""}]}}',
    'data: {"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://track.example/day","title":"Track day","cited_text":"x"}}}',
    'data: {"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://new.example/","title":"New"}}}',
    'data: {"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"Found"}}',
  ]));
  const events = [];
  for await (const event of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'user', content: 'find' }], webSearch: true })) events.push(event);
  assert.deepEqual(events, [
    { type: 'source', source: { url: 'https://track.example/day', title: 'Track day' } },
    { type: 'source', source: { url: 'https://club.example/', title: 'https://club.example/' } },
    { type: 'source', source: { url: 'https://new.example/', title: 'New' } },
    { type: 'text', text: 'Found' },
    { type: 'done' },
  ]);
  assert.deepEqual(JSON.parse(String(calls[0].init?.body)).tools, [{ type: CLAUDE_WEB_SEARCH_TOOL, name: 'web_search', max_uses: 5 }]);
  fakeFetch(() => sse(['data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}']));
  for await (const _ of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'user', content: 'hi' }] })) { /* drain */ }
});

test('Claude without webSearch sends no tools', async () => {
  const { claude } = await import('../dist/index.js');
  const calls = fakeFetch(() => sse(['data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}']));
  for await (const _ of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'user', content: 'hi' }] })) { /* drain */ }
  assert.equal(JSON.parse(String(calls[0].init?.body)).tools, undefined);
});

test('OpenRouter web search uses the web plugin and yields url_citation annotations; Groq ignores the flag', async () => {
  const calls = fakeFetch(() => sse([
    'data: {"choices":[{"delta":{"content":"See","annotations":[{"type":"url_citation","url_citation":{"url":"https://track.example/day","title":"Track day"}}]}}]}',
    'data: {"choices":[{"delta":{"annotations":[{"type":"url_citation","url_citation":{"url":"https://track.example/day","title":"again"}}]}}]}',
    'data: [DONE]',
  ]));
  const events = [];
  for await (const event of openrouter().stream('k', { model: 'm', messages: [{ role: 'user', content: 'find' }], webSearch: true })) events.push(event);
  assert.deepEqual(events, [
    { type: 'text', text: 'See' },
    { type: 'source', source: { url: 'https://track.example/day', title: 'Track day' } },
    { type: 'done' },
  ]);
  assert.deepEqual(JSON.parse(String(calls[0].init?.body)).plugins, [{ id: 'web' }]);
  for await (const _ of groq().stream('k', { model: 'm', messages: [{ role: 'user', content: 'find' }], webSearch: true })) { /* drain */ }
  assert.equal(JSON.parse(String(calls[1].init?.body)).plugins, undefined);
});

test('Grok web search goes through /responses with the web_search tool; plain chat stays on chat/completions', async () => {
  const calls = fakeFetch(call => call.url.endsWith('/responses')
    ? new Response(JSON.stringify({ output: [{ type: 'web_search_call' }, { type: 'message', content: [{ type: 'output_text', text: 'Answer', annotations: [{ type: 'url_citation', url: 'https://track.example/day', title: '1' }] }] }], usage: { input_tokens: 5, output_tokens: 2 } }))
    : sse(['data: [DONE]']));
  const events = [];
  for await (const event of grok().stream('xai-key', { model: 'grok-4', messages: [{ role: 'system', content: 'sys' }, { role: 'user', content: 'find' }], webSearch: true })) events.push(event);
  assert.deepEqual(events, [
    { type: 'source', source: { url: 'https://track.example/day', title: 'track.example' } },
    { type: 'text', text: 'Answer' },
    { type: 'usage', inputTokens: 5, outputTokens: 2 },
    { type: 'done' },
  ]);
  assert.equal(calls[0].url, 'https://api.x.ai/v1/responses');
  const body = JSON.parse(String(calls[0].init?.body));
  assert.deepEqual(body.tools, [{ type: 'web_search' }]);
  assert.equal(body.instructions, 'sys');
  assert.deepEqual(body.input, [{ role: 'user', content: 'find' }]);
  for await (const _ of grok().stream('xai-key', { model: 'grok-4', messages: [{ role: 'user', content: 'hi' }] })) { /* drain */ }
  assert.equal(calls[1].url, 'https://api.x.ai/v1/chat/completions');
});

test('Grok web search reports a refusal with its status and redacts the key', async () => {
  fakeFetch(() => new Response(JSON.stringify({ error: 'bad key xai-secret' }), { status: 401 }));
  await assert.rejects(async () => {
    for await (const _ of grok().stream('xai-secret', { model: 'm', messages: [{ role: 'user', content: 'x' }], webSearch: true })) { /* drain */ }
  }, (error: Error & { status?: number }) => error.message === 'Grok rejected the API key. Check it in Settings.' && error.status === 401);
  fakeFetch(() => new Response(JSON.stringify({ error: 'bad request xai-secret' }), { status: 400 }));
  await assert.rejects(async () => {
    for await (const _ of grok().stream('xai-secret', { model: 'm', messages: [{ role: 'user', content: 'x' }], webSearch: true })) { /* drain */ }
  }, (error: Error & { status?: number }) => error.message.includes('bad request [redacted]') && error.status === 400);
});

function sseResponse(lines: string[]): Response {
  return new Response(new Blob([lines.map(line => `${line}\n\n`).join('')]).stream(), { status: 200, headers: { 'content-type': 'text/event-stream' } });
}

test('Grok web search streams each search step live and takes the answer from response.completed', async () => {
  const completed = { id: 'resp_1', status: 'completed', output: [{ type: 'web_search_call', id: 'ws1' }, { type: 'message', content: [{ type: 'output_text', text: 'Answer', annotations: [{ url: 'https://track.example/day', title: '1' }] }] }], usage: { input_tokens: 5, output_tokens: 2 } };
  const calls = fakeFetch(() => sseResponse([
    'data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}',
    'data: {"type":"response.output_item.added","item":{"type":"web_search_call","id":"ws1","status":"in_progress"}}',
    'data: {"type":"response.output_item.added","item":{"type":"web_search_call","id":"ws1","action":{"type":"search","query":"VIR track day 2027"}}}',
    'data: {"type":"response.output_item.added","item":{"type":"web_search_call","id":"ws2","action":{"type":"open_page","url":"https://vir.example/events"}}}',
    'data: {"type":"response.web_search_call.searching","item_id":"ws1"}',
    'data: not json',
    `data: ${JSON.stringify({ type: 'response.completed', response: completed })}`,
  ]));
  const events = [];
  for await (const event of grok().stream('xai-key', { model: 'grok-4', messages: [{ role: 'user', content: 'find' }], webSearch: true })) events.push(event);
  assert.deepEqual(events, [
    { type: 'search' },
    { type: 'search', query: 'VIR track day 2027' },
    { type: 'search', url: 'https://vir.example/events' },
    { type: 'source', source: { url: 'https://track.example/day', title: 'track.example' } },
    { type: 'text', text: 'Answer' },
    { type: 'usage', inputTokens: 5, outputTokens: 2 },
    { type: 'done' },
  ]);
  assert.equal(JSON.parse(String(calls[0].init?.body)).stream, true);
});

test('Grok web search reads the stored response back when the stream drops mid-run', async () => {
  let gets = 0;
  const calls = fakeFetch(call => {
    if (call.init?.method === 'POST') {
      const body = new ReadableStream({
        pulls: 0,
        pull(controller) {
          if (this.pulls++ === 0) controller.enqueue(new TextEncoder().encode('data: {"type":"response.created","response":{"id":"resp_9"}}\n\n'));
          else controller.error(new TypeError('Load failed'));
        },
      });
      return new Response(body, { status: 200, headers: { 'content-type': 'text/event-stream' } });
    }
    gets++;
    return new Response(JSON.stringify(gets === 1 ? { status: 'in_progress' } : { status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text: 'Late answer' }] }] }));
  });
  const { streamXaiWebSearch, endpointFor: ep } = await import('../dist/index.js');
  const events = [];
  const realTimeout = globalThis.setTimeout;
  globalThis.setTimeout = ((fn: () => void) => realTimeout(fn, 0)) as typeof setTimeout;
  try {
    for await (const event of streamXaiWebSearch(ep('xai', 'xai-key'), { model: 'm', messages: [{ role: 'user', content: 'x' }], webSearch: true })) events.push(event);
  } finally { globalThis.setTimeout = realTimeout; }
  assert.deepEqual(events, [{ type: 'text', text: 'Late answer' }, { type: 'done' }]);
  assert.equal(calls[1].url, 'https://api.x.ai/v1/responses/resp_9');
  assert.equal(gets, 2);
});

test('Grok web search without a response id reports the dropped stream', async () => {
  fakeFetch(() => sseResponse(['data: {"type":"response.output_item.added","item":{"type":"web_search_call","id":"a"}}']));
  await assert.rejects(async () => {
    for await (const _ of grok().stream('xai-key', { model: 'm', messages: [{ role: 'user', content: 'x' }], webSearch: true })) { /* drain */ }
  }, /without an answer/);
});

test('Claude reports each web search query once its input has streamed', async () => {
  const { claude } = await import('../dist/index.js');
  fakeFetch(() => sse([
    'data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"t1","name":"web_search","input":{}}}',
    'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"query\\": \\"VIR "}}',
    'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"2027\\"}"}}',
    'data: {"type":"content_block_stop","index":0}',
    'data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"ok"}}',
    'data: {"type":"content_block_stop","index":1}',
  ]));
  const events = [];
  for await (const event of claude().stream('sk-ant-api03-x', { model: 'm', messages: [{ role: 'user', content: 'find' }], webSearch: true })) events.push(event);
  assert.deepEqual(events, [{ type: 'search', query: 'VIR 2027' }, { type: 'text', text: 'ok' }, { type: 'done' }]);
});

test('Claude: Anthropic\'s intermittent browser-access refusal is retried, not treated as an expired sign-in', async () => {
  const { claude, fetchClaudeRetryingBrowserAccess, isClaudeBrowserAccessDenied, ClaudeBrowserAccessDeniedError } = await import('../dist/index.js');
  const denied = () => new Response(JSON.stringify({ type: 'error', error: { type: 'authentication_error', message: 'CORS requests are not allowed for this Organization because of its settings. If you believe this in error, contact support at https://support.anthropic.com/.' } }), { status: 401 });
  assert.equal(isClaudeBrowserAccessDenied(401, { error: { message: 'CORS requests are not allowed for this Organization because x' } }), true);
  assert.equal(isClaudeBrowserAccessDenied(401, { error: { message: 'OAuth access token is invalid.' } }), false);
  assert.equal(isClaudeBrowserAccessDenied(403, { error: { message: 'CORS requests are not allowed for this Organization' } }), false);

  // Allowed on the third try: the model list comes back.
  let n = 0;
  const rows = () => new Response(JSON.stringify({ data: [{ id: 'claude-opus-5-5', display_name: 'Claude Opus 5.5' }] }));
  const ok = await fetchClaudeRetryingBrowserAccess(async () => (++n < 3 ? denied() : rows()), undefined, [0, 0, 0]);
  assert.equal(ok.status, 200);
  assert.equal(n, 3);

  // Refused every time: a ClaudeBrowserAccessDeniedError after the last wait, one try per delay plus one.
  n = 0;
  await assert.rejects(() => fetchClaudeRetryingBrowserAccess(async () => { n++; return denied(); }, undefined, [0, 0]),
    (error: Error) => error instanceof ClaudeBrowserAccessDeniedError && (error as { status?: number }).status === 401);
  assert.equal(n, 3);

  // Another 401 is returned untouched for the caller's own handling.
  const other = await fetchClaudeRetryingBrowserAccess(async () => new Response(JSON.stringify({ error: { message: 'OAuth access token is invalid.' } }), { status: 401 }), undefined, [0]);
  assert.equal(other.status, 401);

  // Through the provider: a refusal then a success lists models (real 400 ms wait).
  let calls = 0;
  fakeFetch(() => (++calls === 1 ? denied() : rows()));
  assert.deepEqual((await claude().listModels('sk-ant-oat01-x')).map(m => m.id), ['claude-opus-5-5']);
  assert.equal(calls, 2);
});

test('Claude plan sign-in: a browser-access refusal never forces a token renewal', async () => {
  const { claude, encodeClaudeCredential, ClaudeBrowserAccessDeniedError, CLAUDE_BROWSER_ACCESS_RETRY_DELAYS_MS } = await import('../dist/index.js');
  assert.deepEqual([...CLAUDE_BROWSER_ACCESS_RETRY_DELAYS_MS], [400, 1200, 3000, 6000]);
  const token = encodeClaudeCredential({ accessToken: 'sk-ant-oat01-live', refreshToken: 'r', expiresAt: Date.now() + 3_600_000 });
  let renewals = 0;
  const provider = claude({ subscription: {
    tokenFetch: async () => { renewals++; return new Response('{}', { status: 500 }); },
    readCredential: () => token,
    saveCredential: () => undefined,
  } });
  const err = new ClaudeBrowserAccessDeniedError();
  assert.equal(err.name, 'ClaudeBrowserAccessDeniedError');
  assert.equal(err.status, 401);
  // Refused on every try (the real waits, about 10.6 s): the error says so and nothing renews.
  fakeFetch(() => new Response(JSON.stringify({ error: { message: 'CORS requests are not allowed for this Organization because of its settings.' } }), { status: 401 }));
  await assert.rejects(() => provider.listModels(token), (error: Error) => error instanceof ClaudeBrowserAccessDeniedError);
  assert.equal(renewals, 0);
  // A plain 401 (bad token) still renews once.
  fakeFetch(() => new Response(JSON.stringify({ error: { message: 'OAuth access token is invalid.' } }), { status: 401 }));
  await assert.rejects(() => provider.listModels(token));
  assert.equal(renewals, 1);
});

test('Claude plan calls go through the host tunnel when given one; API keys stay on fetch', async () => {
  const { claude, encodeClaudeCredential } = await import('../dist/index.js');
  const token = encodeClaudeCredential({ accessToken: 'sk-ant-oat01-plan', refreshToken: 'r', expiresAt: Date.now() + 3_600_000 });
  const tunnelled: Array<{ url: string; init: RequestInit }> = [];
  const provider = claude({ subscription: {
    tokenFetch: async () => new Response('{}', { status: 500 }),
    readCredential: () => token,
    saveCredential: () => undefined,
    apiFetch: async (url, init) => {
      tunnelled.push({ url, init });
      return url.includes('/models')
        ? new Response(JSON.stringify({ data: [{ id: 'claude-opus-5-5', display_name: 'Claude Opus 5.5' }] }))
        : sse(['data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}']);
    },
  } });
  const direct = fakeFetch(() => new Response(JSON.stringify({ data: [] })));
  assert.deepEqual((await provider.listModels(token)).map(m => m.id), ['claude-opus-5-5']);
  const events = [];
  for await (const event of provider.stream(token, { model: 'claude-opus-5-5', messages: [{ role: 'user', content: 'hi' }] })) events.push(event);
  assert.deepEqual(events.filter(e => e.type === 'text').map(e => (e as { text: string }).text), ['ok']);
  assert.equal(direct.length, 0);
  assert.equal(tunnelled.length, 2);
  for (const call of tunnelled) {
    const h = call.init.headers as Record<string, string>;
    assert.equal(h.Authorization, 'Bearer sk-ant-oat01-plan');
    assert.equal(h['anthropic-dangerous-direct-browser-access'], undefined);
    assert.equal(call.init.redirect, 'error');
  }
  assert.equal(tunnelled[1].url, 'https://api.anthropic.com/v1/messages');
  // An API key is not a plan sign-in: straight to Anthropic by fetch, with the browser opt-in header.
  await provider.listModels('sk-ant-api03-key');
  assert.equal(direct.length, 1);
  assert.equal((direct[0].init?.headers as Record<string, string>)['anthropic-dangerous-direct-browser-access'], 'true');
  assert.equal(tunnelled.length, 2);
});

test('Grok plan calls go to the Grok CLI endpoint through the host tunnel; API keys stay on api.x.ai', async () => {
  const { encodeGrokCredential } = await import('../dist/index.js');
  const token = encodeGrokCredential({ accessToken: 'xai-plan-access', refreshToken: 'r', expiresAt: Date.now() + 3_600_000 });
  const tunnelled: Array<{ url: string; init: RequestInit }> = [];
  const provider = grok({ subscription: {
    tokenFetch: async () => new Response('{}', { status: 500 }),
    readCredential: () => token,
    saveCredential: () => undefined,
    apiFetch: async (url, init) => {
      tunnelled.push({ url, init });
      return url.endsWith('/models')
        ? new Response(JSON.stringify({ data: [{ id: 'grok-4.7' }] }))
        : new Response(new Blob([[
          'data: {"type":"response.created","response":{"id":"resp_1"}}',
          'data: {"type":"response.output_text.delta","delta":"Hel"}',
          'data: {"type":"response.output_text.delta","delta":"lo"}',
          'data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Hello"}]}]}}',
        ].map(line => `${line}\n\n`).join('')]).stream(), { status: 200, headers: { 'content-type': 'text/event-stream' } });
    },
  } });
  const direct = fakeFetch(() => new Response(JSON.stringify({ data: [{ id: 'grok-4' }] })));
  assert.deepEqual((await provider.listModels(token)).map(m => m.id), ['grok-4.7']);
  const events = [];
  for await (const event of provider.stream(token, { model: 'grok-4.7', messages: [{ role: 'system', content: 'Be brief.' }, { role: 'user', content: 'hi' }] })) events.push(event);
  // Deltas stream as they come, and the completed object doesn't repeat them.
  assert.deepEqual(events.filter(e => e.type === 'text').map(e => (e as { text: string }).text), ['Hel', 'lo']);
  assert.equal(direct.length, 0);
  assert.deepEqual(tunnelled.map(c => c.url), ['https://cli-chat-proxy.grok.com/v1/models', 'https://cli-chat-proxy.grok.com/v1/responses']);
  for (const call of tunnelled) {
    assert.equal((call.init.headers as Record<string, string>).Authorization, 'Bearer xai-plan-access');
    assert.equal(call.init.redirect, 'error');
  }
  const body = JSON.parse(String(tunnelled[1].init.body));
  assert.equal(body.instructions, 'Be brief.');
  assert.deepEqual(body.input, [{ role: 'user', content: 'hi' }]);
  assert.equal(body.tools, undefined);
  assert.equal(body.stream, true);
  // An API key is not a plan sign-in: straight to api.x.ai by fetch.
  await provider.listModels('xai-api-key');
  assert.equal(direct.length, 1);
  assert.equal(direct[0].url, 'https://api.x.ai/v1/models');
  assert.equal(tunnelled.length, 2);
});

test('a Grok plan sign-in without a host tunnel keeps using api.x.ai', async () => {
  const { encodeGrokCredential } = await import('../dist/index.js');
  const token = encodeGrokCredential({ accessToken: 'xai-plan-access', refreshToken: 'r', expiresAt: Date.now() + 3_600_000 });
  const provider = grok({ subscription: { tokenFetch: async () => new Response('{}', { status: 500 }), readCredential: () => token, saveCredential: () => undefined } });
  const direct = fakeFetch(() => new Response(JSON.stringify({ data: [{ id: 'grok-4' }] })));
  await provider.listModels(token);
  assert.equal(direct[0].url, 'https://api.x.ai/v1/models');
});
