// G-Pilot: can token log-probabilities tell a real target from one that is not on the screen?
// Runs from the Mac against the student on the HP (hp tunnel 8091). Usage: node confidence.mjs <shots dir> <cases.json> <out.json>
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [shots, casesFile, out] = process.argv.slice(2);
const cases = JSON.parse(readFileSync(casesFile, 'utf8'));
const url = 'http://127.0.0.1:8091/v1/chat/completions';
const point = { type: 'object', properties: { x: { type: 'integer', minimum: 0, maximum: 1000 }, y: { type: 'integer', minimum: 0, maximum: 1000 } }, required: ['x', 'y'] };
const prompt = (t) =>
  `Localize an element on the GUI image according to the provided target and output a click position.\n * You must output a valid JSON following the format: ${JSON.stringify(point)}\n Your target is:\n${t}`;

// Targets that are on neither screenshot (s1: Claude Code window, s2: OTTO chat app).
const absent = [
  "the X button that closes the Settings dialog", "kliknij X zamykający okno Ustawień", "the 'Save' button", "kliknij przycisk Zapisz",
  "the Wi-Fi password field", "the 'Buy now' button", "kliknij Kup teraz", "the play button of the music player",
  "the trash icon in the Dock", "otwórz ustawienia Bluetooth", "the 'Sign in with Google' button", "kliknij zakładkę YouTube w przeglądarce",
  "the Calculator '=' button", "przycisk 7 w kalkulatorze", "the Roblox game window",
];

async function ground(img, target) {
  const body = {
    messages: [{ role: 'user', content: [{ type: 'image_url', image_url: { url: img } }, { type: 'text', text: prompt(target) }] }],
    temperature: 0, max_tokens: 24, logprobs: true, top_logprobs: 3,
    response_format: { type: 'json_schema', json_schema: { name: 'p', schema: point } },
    chat_template_kwargs: { enable_thinking: false },
  };
  const r = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });
  const j = await r.json();
  const text = j.choices?.[0]?.message?.content ?? '';
  const toks = j.choices?.[0]?.logprobs?.content ?? [];
  const digits = toks.filter((t) => /^\d+$/.test(t.token.trim()));
  const lp = digits.map((t) => t.logprob);
  let p = null;
  try { p = JSON.parse(text); } catch {}
  return { text, p, mean: lp.length ? lp.reduce((a, b) => a + b, 0) / lp.length : null, min: lp.length ? Math.min(...lp) : null,
    first: digits.length ? Math.exp(digits[0].logprob) : null, tokens: toks.map((t) => [t.token, +t.logprob.toFixed(3)]) };
}

const norm = (b, w, h) => [(b[0] / w) * 1000, (b[1] / h) * 1000, (b[2] / w) * 1000, (b[3] / h) * 1000];
const inside = (x, y, b) => x >= b[0] && x <= b[2] && y >= b[1] && y <= b[3];
const rows = [];
for (const shot of cases.shots) {
  const img = `data:image/jpeg;base64,${readFileSync(join(shots, shot.files.big)).toString('base64')}`;
  for (const tg of shot.targets) {
    const r = await ground(img, tg.t);
    const hit = r.p ? inside(r.p.x, r.p.y, norm(tg.box, shot.w, shot.h)) : false;
    rows.push({ kind: hit ? 'hit' : 'miss', shot: shot.id, target: tg.t, ...r });
    console.log(`${hit ? 'hit ' : 'miss'} mean ${r.mean?.toFixed(3)} min ${r.min?.toFixed(3)}  ${tg.t}`);
  }
  for (const t of absent) {
    const r = await ground(img, t);
    rows.push({ kind: 'absent', shot: shot.id, target: t, ...r });
    console.log(`absent mean ${r.mean?.toFixed(3)} min ${r.min?.toFixed(3)}  ${t}`);
  }
}
writeFileSync(out, JSON.stringify(rows, null, 1));
for (const k of ['hit', 'miss', 'absent']) {
  const g = rows.filter((r) => r.kind === k);
  const s = (f) => g.map(f).sort((a, b) => a - b);
  const q = (a, f) => a[Math.floor((a.length - 1) * f)];
  const mean = s((r) => r.mean), min = s((r) => r.min);
  console.log(`${k} n=${g.length} mean p10/p50/p90 ${q(mean, 0.1)?.toFixed(3)}/${q(mean, 0.5)?.toFixed(3)}/${q(mean, 0.9)?.toFixed(3)}  min p10/p50/p90 ${q(min, 0.1)?.toFixed(3)}/${q(min, 0.5)?.toFixed(3)}/${q(min, 0.9)?.toFixed(3)}`);
}
