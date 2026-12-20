// G-Pilot speed bench: which output format, quantization and llama.cpp build give the fastest correct agent step on the HP.
// Usage: node speed.mjs <label> <port> <out.json> <variant,variant,...>
// Variants: app (the format Pilot.app sends today), short (same schema, thought capped at 8 words by the prompt),
// nothought (action only), ground (point only, the task text is the target), twostage (app, then ground its element),
// decide (thought + action + element without coordinates, then ground the element), decideimg (decide with the image
// first and no system message, so the ground call can reuse the cached image prefix).
import { readFileSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const [label, port = '8095', out = join(here, `${label}.json`), list = 'app,short,nothought,ground'] = process.argv.slice(2);
const variants = list.split(',');
const cases = JSON.parse(readFileSync(join(here, 'cases.json'), 'utf8'));
const url = `http://127.0.0.1:${port}/v1/chat/completions`;

// Kept in sync with app/Sources/Pilot/Action.swift (Protocol.schemaJSON and Protocol.system).
const xy = { x: { type: 'integer', minimum: 0, maximum: 1000 }, y: { type: 'integer', minimum: 0, maximum: 1000 } };
const el = { element: { type: 'string', maxLength: 80 } };
const calls = [
  { type: 'object', properties: { tool_name: { const: 'click' }, ...el, ...xy }, required: ['tool_name', 'element', 'x', 'y'] },
  { type: 'object', properties: { tool_name: { const: 'double_click' }, ...el, ...xy }, required: ['tool_name', 'element', 'x', 'y'] },
  { type: 'object', properties: { tool_name: { const: 'right_click' }, ...el, ...xy }, required: ['tool_name', 'element', 'x', 'y'] },
  { type: 'object', properties: { tool_name: { const: 'write' }, content: { type: 'string', maxLength: 300 }, press_enter: { type: 'boolean' } }, required: ['tool_name', 'content', 'press_enter'] },
  { type: 'object', properties: { tool_name: { const: 'key' }, combo: { type: 'string', maxLength: 24 } }, required: ['tool_name', 'combo'] },
  { type: 'object', properties: { tool_name: { const: 'scroll' }, direction: { enum: ['up', 'down', 'left', 'right'] }, amount: { type: 'integer', minimum: 1, maximum: 10 }, ...xy }, required: ['tool_name', 'direction', 'amount', 'x', 'y'] },
  { type: 'object', properties: { tool_name: { const: 'drag' }, ...el, ...xy, to_x: xy.x, to_y: xy.y }, required: ['tool_name', 'element', 'x', 'y', 'to_x', 'to_y'] },
  { type: 'object', properties: { tool_name: { const: 'wait' } }, required: ['tool_name'] },
  { type: 'object', properties: { tool_name: { const: 'answer' }, content: { type: 'string', maxLength: 300 } }, required: ['tool_name', 'content'] },
];
const withThought = { type: 'object', properties: { thought: { type: 'string', maxLength: 240 }, tool_call: { anyOf: calls } }, required: ['thought', 'tool_call'] };
const noThought = { type: 'object', properties: { tool_call: { anyOf: calls } }, required: ['tool_call'] };
const point = { type: 'object', properties: xy, required: ['x', 'y'] };
const elx = { element: { type: 'string', maxLength: 90 } };
const decideCalls = [
  { type: 'object', properties: { tool_name: { const: 'click' }, ...elx }, required: ['tool_name', 'element'] },
  { type: 'object', properties: { tool_name: { const: 'double_click' }, ...elx }, required: ['tool_name', 'element'] },
  { type: 'object', properties: { tool_name: { const: 'right_click' }, ...elx }, required: ['tool_name', 'element'] },
  calls[3], calls[4],
  { type: 'object', properties: { tool_name: { const: 'scroll' }, direction: { enum: ['up', 'down', 'left', 'right'] }, amount: { type: 'integer', minimum: 1, maximum: 10 }, ...elx }, required: ['tool_name', 'direction', 'amount', 'element'] },
  { type: 'object', properties: { tool_name: { const: 'drag' }, ...elx, to_element: { type: 'string', maxLength: 90 } }, required: ['tool_name', 'element', 'to_element'] },
  calls[7], calls[8],
];
const decideSchema = { type: 'object', properties: { thought: { type: 'string', maxLength: 160 }, tool_call: { anyOf: decideCalls } }, required: ['thought', 'tool_call'] };
const decide60Schema = { type: 'object', properties: { thought: { type: 'string', maxLength: 60 }, tool_call: { anyOf: decideCalls } }, required: ['thought', 'tool_call'] };
const decideBareSchema = { type: 'object', properties: { tool_call: { anyOf: decideCalls } }, required: ['tool_call'] };
const decideRules =
  'You are G-Pilot, a computer-use agent that operates the user\'s Mac (macOS) in real time. ' +
  'You see the current screen and the actions you already took. Choose exactly one next action that moves the task forward.\nRules:\n' +
  '- "thought" is one short sentence.\n' +
  '- For click, double_click, right_click, scroll and drag, "element" names the target by its visible text or icon and its place on the screen, for example "the \'Help\' menu in the menu bar". Another model finds it on the screen.\n' +
  '- To open an app, press key "cmd+space", write its name and press enter.\n' +
  '- "write" types into the focused field; click the field first if it is not focused.\n' +
  '- If an action had no visible effect, try something different.\n' +
  '- Use "answer" when the task is done or when you need the user. Answer in the user\'s language.\n' +
  '<output_format>\n```json\n' + JSON.stringify(decideSchema) + '\n```\n</output_format>';
const decideVariants = {
  decide: [decideRules, decideSchema],
  decide60: [decideRules.replace(JSON.stringify(decideSchema), JSON.stringify(decide60Schema)), decide60Schema],
  decidebare: [decideRules.replace('- "thought" is one short sentence.\n', '').replace(JSON.stringify(decideSchema), JSON.stringify(decideBareSchema)), decideBareSchema],
};

const rules = (thoughtRule) =>
  'You are G-Pilot, a computer-use agent that operates the user\'s Mac (macOS) in real time. ' +
  'Each turn you see the current screen inside <observation> and the actions you already took. ' +
  'Choose exactly one next action that moves the task forward.\nRules:\n' +
  '- Coordinates are integers in [0, 1000] relative to the screenshot: x from the left edge, y from the top edge.\n' +
  (thoughtRule ? thoughtRule + '\n' : '') +
  '- To open an app, press key "cmd+space", write its name and press enter.\n' +
  '- "write" types into the focused field; click the field first if it is not focused.\n' +
  '- If an action had no visible effect, try something different.\n' +
  '- Use "answer" when the task is done or when you need the user. Answer in the user\'s language.\n';
const system = {
  app: rules('- "thought" is one short sentence of at most 20 words.') + '<output_format>\n```json\n' + JSON.stringify(withThought) + '\n```\n</output_format>',
  short: rules('- "thought" names what you will do in at most 8 words.') + '<output_format>\n```json\n' + JSON.stringify(withThought) + '\n```\n</output_format>',
  nothought: rules('') + '<output_format>\n```json\n' + JSON.stringify(noThought) + '\n```\n</output_format>',
};
const groundPrompt = (t) =>
  `Localize an element on the GUI image according to the provided target and output a click position.\n * You must output a valid JSON following the format: ${JSON.stringify(point)}\n Your target is:\n${t}`;

const image = (f) => `data:image/jpeg;base64,${readFileSync(join(here, 'shots', f)).toString('base64')}`;
const norm = (b, w, h) => [(b[0] / w) * 1000, (b[1] / h) * 1000, (b[2] / w) * 1000, (b[3] / h) * 1000];
const inside = (x, y, b) => x >= b[0] && x <= b[2] && y >= b[1] && y <= b[3];

async function call(messages, schema, maxTokens) {
  const body = {
    messages,
    temperature: 0,
    max_tokens: maxTokens,
    response_format: { type: 'json_schema', json_schema: { name: 'step', schema } },
    chat_template_kwargs: { enable_thinking: false },
    cache_prompt: true,
  };
  const t0 = performance.now();
  const r = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });
  const j = await r.json();
  const ms = Math.round(performance.now() - t0);
  const text = j.choices?.[0]?.message?.content ?? '';
  let parsed = null;
  try { parsed = JSON.parse(text); } catch {}
  const t = j.timings ?? {};
  return { ms, text, parsed, prompt_ms: Math.round(t.prompt_ms ?? 0), gen_n: t.predicted_n ?? 0, gen_ms: Math.round(t.predicted_ms ?? 0), cache_n: t.cache_n ?? 0, error: j.error ?? null };
}

const tasks = [];
for (const shot of cases.shots) {
  for (const tg of shot.targets) {
    const task = tg.lang === 'pl' ? tg.t.charAt(0).toUpperCase() + tg.t.slice(1) + '.' : `Click ${tg.t}.`;
    tasks.push({ shot, lang: tg.lang, task, target: tg.t, box: tg.box });
  }
}
for (const a of cases.agent) {
  const shot = cases.shots.find((s) => s.id === a.shot);
  tasks.push({ shot, lang: 'agent', task: a.task, target: a.task, box: a.box, write: a.write ?? null });
}

const results = { label, rows: [] };
await call([{ role: 'user', content: [{ type: 'image_url', image_url: { url: image(cases.shots[0].files.big) } }, { type: 'text', text: groundPrompt('the menu bar') }] }], point, 16);

for (const v of variants) {
  for (const k of tasks) {
    const img = image(k.shot.files.big);
    const box = norm(k.box, k.shot.w, k.shot.h);
    let r, x = null, y = null, wrote = null, tool = null, extra = null;
    const groundAt = async (target) => {
      const g = await call([{ role: 'user', content: [{ type: 'image_url', image_url: { url: img } }, { type: 'text', text: groundPrompt(target) }] }], point, 24);
      extra = { ground_ms: g.ms, ground_prefill_ms: g.prompt_ms, ground_cache_n: g.cache_n, ground_out: g.text };
      r.ms += g.ms;
      if (g.parsed) { x = g.parsed.x; y = g.parsed.y; }
    };
    if (v in decideVariants || v === 'decideimg') {
      const task = `Task: ${k.task}\nPrevious actions:\nnone`;
      const [rulesText, schema] = decideVariants[v] ?? decideVariants.decide;
      r = v !== 'decideimg'
        ? await call([{ role: 'system', content: rulesText }, { role: 'user', content: [{ type: 'text', text: task + '\n<observation>\n' }, { type: 'image_url', image_url: { url: img } }, { type: 'text', text: '\n</observation>' }] }], schema, 200)
        : await call([{ role: 'user', content: [{ type: 'image_url', image_url: { url: img } }, { type: 'text', text: decideRules + '\n' + task }] }], decideSchema, 200);
      const tc = r.parsed?.tool_call;
      tool = tc?.tool_name ?? null;
      if (tc?.tool_name === 'write') wrote = tc.content;
      if (tc?.element) await groundAt(tc.element);
    } else if (v === 'ground') {
      r = await call([{ role: 'user', content: [{ type: 'image_url', image_url: { url: img } }, { type: 'text', text: groundPrompt(k.target) }] }], point, 24);
      if (r.parsed) { x = r.parsed.x; y = r.parsed.y; tool = 'click'; }
    } else {
      r = await call(
        [
          { role: 'system', content: system[v === 'twostage' ? 'app' : v] },
          { role: 'user', content: [{ type: 'text', text: `Task: ${k.task}\nPrevious actions:\nnone\n<observation>\n` }, { type: 'image_url', image_url: { url: img } }, { type: 'text', text: '\n</observation>' }] },
        ],
        v === 'nothought' ? noThought : withThought,
        256,
      );
      const tc = r.parsed?.tool_call;
      tool = tc?.tool_name ?? null;
      if (tc && 'x' in tc) { x = tc.x; y = tc.y; }
      if (tc?.tool_name === 'write') wrote = tc.content;
      if (v === 'twostage' && tc?.element) await groundAt(tc.element);
    }
    const hit = (x !== null && tool !== 'scroll' && inside(x, y, box)) || (k.write && wrote ? wrote.toLowerCase().includes(k.write) : false);
    results.rows.push({ variant: v, lang: k.lang, task: k.task, hit, tool, x, y, ms: r.ms, prompt_ms: r.prompt_ms, gen_n: r.gen_n, gen_ms: r.gen_ms, cache_n: r.cache_n, ...extra, out: r.text, error: r.error });
    console.log(`${label} ${v} ${k.lang} ${hit ? 'HIT ' : 'miss'} ${r.ms} ms (prefill ${r.prompt_ms}, ${r.gen_n} tok ${r.gen_ms} ms${extra ? `, ground ${extra.ground_ms} ms cache ${extra.ground_cache_n}` : ''})  ${k.task}  -> ${r.text.slice(0, 140)}`);
  }
}

const med = (a) => { const s = [...a].sort((p, q) => p - q); return s[Math.floor(s.length / 2)] ?? null; };
results.summary = {};
for (const v of variants) {
  const rows = results.rows.filter((r) => r.variant === v);
  results.summary[v] = {
    hits: `${rows.filter((r) => r.hit).length}/${rows.length}`,
    median_ms: med(rows.map((r) => r.ms)),
    median_prefill_ms: med(rows.map((r) => r.prompt_ms)),
    median_tokens: med(rows.map((r) => r.gen_n)),
    median_gen_ms: med(rows.map((r) => r.gen_ms)),
    agent_hits: `${rows.filter((r) => r.lang === 'agent' && r.hit).length}/${rows.filter((r) => r.lang === 'agent').length}`,
    median_ground_ms: med(rows.filter((r) => r.ground_ms).map((r) => r.ground_ms)),
    median_ground_cache_n: med(rows.filter((r) => r.ground_ms).map((r) => r.ground_cache_n)),
  };
}
writeFileSync(out, JSON.stringify(results, null, 1));
console.log(`${label} SUMMARY ${JSON.stringify(results.summary)}`);
