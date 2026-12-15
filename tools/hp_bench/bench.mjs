// G-Pilot M0: latency and click accuracy of one llama-server model on real Mac screenshots.
import { readFileSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const [label, port = '8091', out = join(here, `${label}.json`)] = process.argv.slice(2);
const cases = JSON.parse(readFileSync(join(here, 'cases.json'), 'utf8'));
const url = `http://127.0.0.1:${port}/v1/chat/completions`;

const point = {
  type: 'object',
  properties: { x: { type: 'integer', minimum: 0, maximum: 1000 }, y: { type: 'integer', minimum: 0, maximum: 1000 } },
  required: ['x', 'y'],
};
const step = {
  type: 'object',
  properties: {
    thought: { type: 'string', maxLength: 300 },
    tool_call: {
      anyOf: [
        {
          type: 'object',
          properties: {
            tool_name: { const: 'click' },
            element: { type: 'string', maxLength: 120 },
            x: { type: 'integer', minimum: 0, maximum: 1000 },
            y: { type: 'integer', minimum: 0, maximum: 1000 },
          },
          required: ['tool_name', 'element', 'x', 'y'],
        },
        {
          type: 'object',
          properties: { tool_name: { const: 'write' }, content: { type: 'string', maxLength: 200 }, press_enter: { type: 'boolean' } },
          required: ['tool_name', 'content', 'press_enter'],
        },
        {
          type: 'object',
          properties: { tool_name: { const: 'answer' }, content: { type: 'string', maxLength: 200 } },
          required: ['tool_name', 'content'],
        },
      ],
    },
  },
  required: ['thought', 'tool_call'],
};

const groundPrompt = (t) =>
  `Localize an element on the GUI image according to the provided target and output a click position.\n * You must output a valid JSON following the format: ${JSON.stringify(point)}\n Your target is:\n${t}`;
const agentSystem =
  'You are a computer-use agent operating a macOS desktop for the user. Each turn you get the current screenshot inside <observation>. ' +
  'Decide the single next action. Coordinates are integers in [0, 1000] relative to the screenshot.\n' +
  `<output_format>\n\`\`\`json\n${JSON.stringify(step)}\n\`\`\`\n</output_format>`;

const image = (f) => `data:image/jpeg;base64,${readFileSync(join(here, 'shots', f)).toString('base64')}`;
const norm = (b, w, h) => [(b[0] / w) * 1000, (b[1] / h) * 1000, (b[2] / w) * 1000, (b[3] / h) * 1000];
const inside = (x, y, b) => x >= b[0] && x <= b[2] && y >= b[1] && y <= b[3];

async function call(messages, schema, maxTokens) {
  const body = {
    messages,
    temperature: 0,
    max_tokens: maxTokens,
    response_format: { type: 'json_schema', json_schema: { name: 'out', schema } },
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
  return { ms, text, parsed, timings: j.timings ?? null, error: j.error ?? null };
}

const ground = (img, t) =>
  call([{ role: 'user', content: [{ type: 'image_url', image_url: { url: img } }, { type: 'text', text: groundPrompt(t) }] }], point, 32);

const results = { label, ground: [], agent: [] };
const first = cases.shots[0];
const warm = await ground(image(first.files.small), 'the menu bar');
results.warmup = { ms: warm.ms, error: warm.error };

for (const size of ['big', 'small']) {
  for (const shot of cases.shots) {
    const img = image(shot.files[size]);
    for (const tg of shot.targets) {
      const r = await ground(img, tg.t);
      const box = norm(tg.box, shot.w, shot.h);
      const hit = r.parsed ? inside(r.parsed.x, r.parsed.y, box) : false;
      results.ground.push({ size, shot: shot.id, lang: tg.lang, t: tg.t, out: r.parsed ?? r.text, hit, ms: r.ms, timings: r.timings, error: r.error });
      console.log(`${label} ${size} ${shot.id} ${tg.lang} ${hit ? 'HIT ' : 'miss'} ${r.ms} ms  ${tg.t}  -> ${r.text}`);
    }
  }
}

for (const a of cases.agent) {
  const shot = cases.shots.find((s) => s.id === a.shot);
  const r = await call(
    [
      { role: 'system', content: agentSystem },
      {
        role: 'user',
        content: [
          { type: 'text', text: `Task: ${a.task}\n<observation>\n` },
          { type: 'image_url', image_url: { url: image(shot.files.big) } },
          { type: 'text', text: '\n</observation>' },
        ],
      },
    ],
    step,
    256,
  );
  const tc = r.parsed?.tool_call;
  const box = norm(a.box, shot.w, shot.h);
  const hit = tc?.tool_name === 'click' ? inside(tc.x, tc.y, box) : null;
  results.agent.push({ task: a.task, out: r.parsed ?? r.text, hit, ms: r.ms, timings: r.timings, error: r.error });
  console.log(`${label} agent ${hit} ${r.ms} ms  ${a.task}  -> ${r.text}`);
}

const pick = (rows) => {
  const ms = rows.map((r) => r.ms).sort((a, b) => a - b);
  return {
    n: rows.length,
    hit: rows.filter((r) => r.hit).length,
    median_ms: ms[Math.floor(ms.length / 2)],
    max_ms: ms[ms.length - 1],
    prompt_tokens: rows[0]?.timings?.prompt_n ?? null,
  };
};
results.summary = {};
for (const size of ['big', 'small'])
  for (const lang of ['en', 'pl'])
    results.summary[`${size}_${lang}`] = pick(results.ground.filter((r) => r.size === size && r.lang === lang));
results.summary.agent = pick(results.agent);
writeFileSync(out, JSON.stringify(results, null, 1));
console.log(JSON.stringify(results.summary));
