# G-Pilot

Real-time computer-use agent for macOS, the eleventh model of the G family. It watches a live stream of the whole screen, listens while you speak, moves its own cursor, clicks, types and draws hints on the screen. Inspired by the interaction model of real-time screen agents: continuous screen stream instead of a screenshot loop, start acting before the request is finished, user input always wins.

Private, personal use. Code is public; data, recordings and weights are not.

## Architecture

```
 Mac (Intel MBP 2019)                         HP (RTX 3050, 4 GB)              Kaggle (batch only)
 ┌──────────────────────────────┐   LAN /     ┌──────────────────────┐        ┌─────────────────────────────┐
 │ Pilot.app (Swift)            │   hp-relay  │ llama-server          │        │ Teacher: Holo4-35B-A3B       │
 │  screen stream (SCK, 2-4 fps)├────────────►│  student model ≤2B    │        │  labels recordings, makes    │
 │  voice (streaming STT, PL)   │◄────────────┤  (Qwen3.5 family,     │        │  instructions + thoughts     │
 │  executor (CGEvent) + cursor │   actions   │  hybrid linear attn)  │        │  (PL + EN), grounding labels │
 │  overlay (circles, arrows)   │             └──────────▲───────────┘        │ Student training (LoRA/full) │
 │  safety pauses, takeover     │                        │ GGUF               │  → GGUF → HP                 │
 │  background recorder ────────┼── private dataset ─────┼───────────────────►│ Evals                        │
 └──────────────────────────────┘                        └────────────────────┴─────────────────────────────┘
```

- **Teacher** runs only as batch jobs on Kaggle. Kaggle's Acceptable Use Policy forbids server farming, so nothing on Kaggle is served live.
- **Student** is Holo-3.1-0.8B (Qwen3.5 base, already GUI-trained, chosen in M0), small enough to sit next to the other GPU load on the HP (about 2.8 GB of free VRAM). The Qwen3.5 family uses three linear-attention layers for each full-attention layer, so a long screen stream keeps a small, constant-size state.
- **Actions**: `click(x, y)`, `double_click`, `right_click`, `drag`, `scroll`, `type(text)`, `key(combo)`, `wait`, `draw(circle|arrow|label)`, `say(text)`, `done`. Coordinates are integers in `[0, 1000]` relative to the frame.
- **Safety**: moving the mouse or pressing Esc twice takes control back at once. The agent pauses for confirmation before payments, purchases, passwords, sending messages and deleting.

## Milestones

| | Goal | State |
|---|---|---|
| M0 | Measure latency and click accuracy of candidate students on the HP with real Mac screenshots | done: Holo-3.1-0.8B |
| M1 | Pilot.app skeleton: screen stream → HP → actions, own cursor, takeover, safety pauses (off-the-shelf student) | done, live click test pending |
| M2 | Live Polish voice, start acting mid-sentence; overlay drawing (teacher mode) | |
| M3 | Background recorder (frames on change, input events, AX element under each click, password fields and excluded apps cut) + AX crawler | |
| M4 | Teacher labelling on Kaggle, dataset build (PL + EN) | |
| M5 | Distil the student on Kaggle, export GGUF, G-Pilot Bench (real Mac tasks: success and time) | |
| M6 | Streaming mode: continuous frames with persistent model state, voice and screen in one context | |

## M0 benchmark

`tools/hp_bench/` runs on the HP through `hp` (`~/.claude/brain/bin/hp`):

```
hp put <staging>/gpilot-bench
hp run gpilot-bench --ram 900 'powershell -NoProfile -ExecutionPolicy Bypass -File pliki\gpilot-bench\bench.ps1'
hp get stacja/pliki/gpilot-bench/wyniki <local>
```

`bench.ps1` downloads llama.cpp (CUDA 12.4) and the candidate GGUFs, starts `llama-server` per model and runs `bench.mjs`, which asks for click positions of 26 targets (English and Polish) on two real screenshots in two resolutions, plus three single agent steps, and records latency and hits.

### Results (2026-12-15, RTX 3050 Laptop 4 GB, shared with another GPU app, llama.cpp b13331)

| Model | Frame | EN hits | PL hits | Median per click | Agent step (thought + action) |
|---|---|---|---|---|---|
| Holo-3.1-0.8B Q8_0 | 1280×800, ~1100 tokens | 13/15 | 10/11 | 0.66 s | 1.8 s, 2/3 |
| Holo-3.1-0.8B Q8_0 | 896×560, ~615 tokens | 5/15 | 7/11 | 0.40 s | |
| Qwen3.5-2B Q4_K_M | 1280×800, ~1100 tokens | 11/15 | 9/11 | 1.49 s | 2.6 s, 0/3 |
| Qwen3.5-2B Q4_K_M | 896×560, ~615 tokens | 1/15 | 1/11 | 0.94 s | |

- Student base: **Holo-3.1-0.8B**. It is 2.2× faster and more accurate, and it uses 1.35 GB of VRAM.
- Time per click: prefill of a 1100-token frame ≈ 0.5 s (≈2200 tok/s), decode ≈ 103 tok/s, so a 14-token click ≈ 0.13 s.
- Downscaling the frame halves accuracy. Keep full point resolution and save time elsewhere.
- Prompt prefix cache is not reused on the hybrid model (`cache_n = 0`): every request re-reads the frame. The streaming mode (M6) has to keep the model state alive between frames instead of resending history.
- Long free-text thoughts dominate agent latency (100+ tokens ≈ 1.2-1.5 s). The distilled student should emit terse actions.
- Misses: battery icon, `Pomoc` (Polish name for the English `Help` menu), window close button (hit the neighbouring button).

## M1: Pilot.app

```
cd app && ./build.sh install      # → /Applications/G-Pilot.app (fun.gzowo.gpilot, Apple Development signature keeps permissions)
```

- Needs Accessibility (clicks, typing) and Screen Recording (seeing). `gpilot://access` adds the app to both lists and opens Settings.
- ⌃⌥Space opens the panel. Enter flies the task, ⌥Enter only shows where Pilot would click (marker moves, the mouse does not).
- While flying: moving the mouse or pressing any key disengages the autopilot (`AP OFF`, resume from the panel), Esc twice or ⌃⌥Space stops.
- URLs: `gpilot://run?task=…`, `gpilot://show?task=…`, `gpilot://stop`, `gpilot://access`.
- HP link: the app runs `hp tunnel 8091`; if the model does not answer it queues `hp run gpilot-serve` (`tools/hp_server/serve.ps1`, upload with `hp put tools/hp_server stacja/gpilot/hp_server`), which stops itself after 10 idle minutes. Cold start ≈ 26 s, one step ≈ 1.6-2.4 s over the relay.
- Loop: freshest frame (ScreenCaptureKit, 1280 px, Pilot's own windows excluded) → one step from the model (JSON schema sent verbatim, thought first, ≤ 240 chars) → safety check → action with a gliding cursor and tagged events → wait until the screen settles → history line with "(no visible change)" when nothing happened. Stops after 30 steps or when the same action changes nothing three times.
- Safety: before a click on an element that sends, deletes or pays (model description plus the real AX element under the point), Enter in messengers and ⌘⌫, the panel asks `Nie / Pozwól`. Password fields stop the run; the user types the password.
- Logs: `~/Library/Application Support/G-Pilot/runs/<time>/` (frames and `steps.jsonl`), private, future training data.
- Look: `design/warianty.html` holds four working directions (A Autopilot is in the app; B Kreda, C Console, D Ślad).
- Known limits of the off-the-shelf 0.8B: it does not open apps on its own (ignores the ⌘Space hint), misses some small menu bar icons, and its long thoughts cost 1-1.5 s per step. Distillation (M3-M5) is meant to fix exactly this.
