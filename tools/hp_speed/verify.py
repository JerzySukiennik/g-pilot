"""G-Pilot: does a yes/no check on a crop around the grounded point tell real targets from absent ones?

Reads the rows of confidence.mjs (target, grounded point, kind hit/miss/absent), crops the screenshot around each point,
asks the student on the HP (hp tunnel 8091) whether the crop's centre is the target and records P(yes).
Usage: python3 verify.py <shots dir> <cases.json> <confidence.json> <out.json>
"""
import base64
import io
import json
import math
import sys
import time
import urllib.request

from PIL import Image, ImageDraw

shots_dir, cases_file, rows_file, out_file = sys.argv[1:5]
cases = json.load(open(cases_file))
rows = json.load(open(rows_file))
files = {s["id"]: s["files"]["big"] for s in cases["shots"]}
URL = "http://127.0.0.1:8091/v1/chat/completions"
SCHEMA = {"type": "object", "properties": {"answer": {"enum": ["yes", "no"]}}, "required": ["answer"]}


def crop(img, x, y, w=360, h=220):
    px, py = x / 1000 * img.width, y / 1000 * img.height
    box = (int(px - w / 2), int(py - h / 2), int(px + w / 2), int(py + h / 2))
    c = Image.new("RGB", (w, h), (0, 0, 0))
    c.paste(img.crop(box), (0, 0))
    d = ImageDraw.Draw(c)
    d.ellipse((w / 2 - 22, h / 2 - 22, w / 2 + 22, h / 2 + 22), outline=(255, 40, 40), width=3)
    buf = io.BytesIO()
    c.save(buf, "JPEG", quality=85)
    return base64.b64encode(buf.getvalue()).decode()


def ask(b64, target):
    q = (f"The red circle marks the spot where a click would land. Is the element inside the red circle this target: {target}? "
         "Answer yes only if that exact element is inside the circle.")
    body = {"messages": [{"role": "user", "content": [{"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b64}},
                                                      {"type": "text", "text": q}]}],
            "temperature": 0, "max_tokens": 8, "logprobs": True, "top_logprobs": 5,
            "response_format": {"type": "json_schema", "json_schema": {"name": "v", "schema": SCHEMA}},
            "chat_template_kwargs": {"enable_thinking": False}}
    t0 = time.time()
    req = urllib.request.Request(URL, data=json.dumps(body).encode(), headers={"content-type": "application/json"})
    j = json.load(urllib.request.urlopen(req, timeout=60))
    ms = int((time.time() - t0) * 1000)
    text = j["choices"][0]["message"]["content"]
    p_yes = None
    for t in j["choices"][0].get("logprobs", {}).get("content", []):
        tops = {x["token"].strip().strip('"'): x["logprob"] for x in t.get("top_logprobs", [])}
        if "yes" in tops or "no" in tops:
            y, n = math.exp(tops.get("yes", -30)), math.exp(tops.get("no", -30))
            p_yes = y / (y + n)
            break
    return text, p_yes, ms, j.get("timings", {}).get("prompt_ms")


out = []
images = {k: Image.open(f"{shots_dir}/{v}").convert("RGB") for k, v in files.items()}
for r in rows:
    if not r.get("p"):
        continue
    text, p, ms, pre = ask(crop(images[r["shot"]], r["p"]["x"], r["p"]["y"]), r["target"])
    out.append({**{k: r[k] for k in ("kind", "shot", "target", "p")}, "answer": text, "p_yes": p, "ms": ms, "prefill_ms": pre})
    print(f"{r['kind']:6} p_yes {p if p is None else round(p, 3)}  {ms} ms  {r['target']}")
json.dump(out, open(out_file, "w"), indent=1, ensure_ascii=False)
for k in ("hit", "miss", "absent"):
    v = sorted(o["p_yes"] for o in out if o["kind"] == k and o["p_yes"] is not None)
    if v:
        q = lambda f: v[min(len(v) - 1, int(f * (len(v) - 1)))]
        print(f"{k:6} n={len(v)} p10 {q(.1):.3f} p25 {q(.25):.3f} p50 {q(.5):.3f} p75 {q(.75):.3f} p90 {q(.9):.3f}  "
              f"yes={sum(1 for o in out if o['kind'] == k and 'yes' in o['answer'])}")
