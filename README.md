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
| M1 | Pilot.app skeleton: screen stream → HP → actions, own cursor, takeover, safety pauses (off-the-shelf student) | done |
| M1.5 | Speed: commands without the model, one-call fast path, decide + ground split, timings in every log | done, live-tested |
| M2 | Voice through Gemini Live (listens, acts, never speaks) and the on-screen board: notes, lists crossed out as tasks finish, circles, arrows, questions, the user's ink | v1 done, mic test pending |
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
- HP link: the app runs `hp tunnel 8091`; if the model does not answer it starts `hp desktop gpilot-serve` (`tools/hp_server/serve.ps1`, upload with `hp put tools/hp_server stacja/gpilot/hp_server`), which skips the HP job queue and stops itself after 10 idle minutes. Cold start ≈ 10-27 s; the first image after a start is spent on a throwaway call while the panel is open (`primeModel`).
- Loop: freshest frame (ScreenCaptureKit, 1280 px, up to 10 fps, Pilot's own windows excluded) → one step (see M1.5) → safety check → action with a gliding cursor and tagged events → wait until the screen settles (at most 0.8 s after the first change) → history line with "(no visible change)" when nothing happened. Stops after 30 steps or when the same action changes nothing three times.
- Safety: before a click on an element that sends, deletes or pays (model description plus the real AX element under the point), Enter in messengers and ⌘⌫, the panel asks `Nie / Pozwól`. Password fields stop the run; the user types the password.
- Logs: `~/Library/Application Support/G-Pilot/runs/<time>/` (frames and `steps.jsonl`), private, future training data.
- Look: `design/warianty.html` holds four working directions (A Autopilot is in the app; B Kreda, C Console, D Ślad).
- Known limits of the off-the-shelf 0.8B: it does not open apps on its own (ignores the ⌘Space hint), misses some small menu bar icons, and its long thoughts cost 1-1.5 s per step. Distillation (M3-M5) is meant to fix exactly this.

## M1.5: speed

`tools/hp_speed/` measures output formats, llama.cpp builds and quantizations on the HP (next to Roblox) with the M0 screenshots, 29 tasks (26 single targets as commands, 3 agent tasks). It runs on Jurek's desktop session through `hp desktop` so it does not wait in the job queue:

```
hp put <staging>/gpilot-speed stacja/pliki/
hp desktop --ram 700 gpilot-speed 'powershell -NoProfile -ExecutionPolicy Bypass -File pliki\gpilot-speed\speed.ps1 [labels...]'
hp get stacja/pliki/gpilot-speed/wyniki <local>
```

Results (2026-12-20, RTX 3050 shared with Roblox, Holo-3.1-0.8B):

| Format | Hits | Median (model only) | Output tokens |
|---|---|---|---|
| `app`: agent JSON with thought and coordinates (what M1 sent) | 16/29 | 1.95-2.14 s | 107 |
| `short`: same, prompt asks for an 8-word thought (ignored by the model) | 15/29 | 2.27 s | 96 |
| `nothought`: action with coordinates only | 13/29 | 1.46 s | 39 |
| **`ground`: Holo's own grounding prompt, the command is the target** | **25/29** | **0.68-0.75 s** | 14 |
| `decide` + `ground`: action and target in words, then ground the target | 18/29 | 2.54 s (both calls) | ~75 + 14 |
| `decide` with the image first (to reuse the image prefix) | 20/29 | 2.2 s | prefix cache still 0 on the hybrid model |

- Holo is far better at "where is X" than at writing coordinates inside an agent step: 25/29 vs 16/29, three times faster.
- llama.cpp b13540 vs b13331, `-fa on`, Q8/Q6/Q4 weights and a Q8 vision projector all land within noise (0.72-0.75 s for `ground`): the time is the ~0.5 s prefill of the 1100-token frame, not decoding. The student stays Q8_0 on b13331.
- The relay (Jurek away from home) adds 0.2-0.4 s per request; on home Wi-Fi it is a few ms.

What the app does with that, in order:

1. **Direct** (`Direct.swift`): commands that need no model run at once, the HP is not asked. "otwórz Kalkulator" (installed apps by English, localized and Polish names), "zamknij Safari" (polite quit), "zamknij okno" (⌘W), "naciśnij Enter / strzałkę w dół / cmd+c", "napisz „tekst”" (quoted text only), "przewiń w dół 5". Measured: 0-0.15 s.
2. **Fast path** (`FastPath` in `Action.swift`): one-target commands ("kliknij przycisk 7", "otwórz menu Window", "kliknij dwa razy …", "kliknij prawym …") go straight to one `ground` call and finish after the click, no second call to confirm. Commands with a second instruction ("i potem", "then", a second verb) take the normal loop. Measured live over the relay: 1.2-1.6 s from command to click (model 0.65-0.75 s, network 0.2-0.35 s, glide 0.16-0.35 s), 5/5 hits (menu Window, Calculator 7 × 8 = 56).
3. **Loop**: `decide` (thought ≤ 160 chars, action, target in words) then `ground` for every action that needs a point. More accurate than M1's coordinates, not faster: the off-the-shelf 0.8B still writes long thoughts and plans badly (live: "Otwórz Kalkulator" through the loop clicked Finder; through Direct it takes 0.15 s). Distillation (M3-M5) or a stronger planner is the fix.

Every run log now has `path` (direct, fast or loop), `decide_*_ms`, `ground_*_ms`, `act_ms`, `settle_ms`, `step_ms` and `frame_kb`. Other fixes: the cursor glide is clock-driven (fixed sleep steps made a 0.32 s glide last 0.6 s), runs started by a `gpilot://` link wait until the user's app is back in front before the first frame (the first test saw G-Pilot's own menu bar), and a cancelled run can no longer write into the next one.

Known risk of the fast path: grounding always returns a point, also when the target is not on the screen (then it clicks the closest-looking thing). A confidence check from token log-probabilities is the next step.

First real use (2026-12-20) and fixes:

- "Pokaż ustawienia" went to the loop, the 0.8B could not find a target and its first click landed on the red close button of the Claude window (looks like a crash), then it circled the Window menu for 11 steps. Now: clicks on a window's close, minimise, zoom or full-screen button need a yes unless the task asks for it (`Risk.window`, AX subrole under the point); the loop stops when it hits the same target or the same spot (< 25/1000) a third time in four steps, and after 15 steps instead of 30; "pokaż ustawienia" / "preferencje" is ⌘, without the model ("ustawienia systemowe" opens System Settings).
- "Pokaż przyszły tydzień" waited for a cold start: the HP server had stopped after 10 idle minutes. While the user is at the Mac (input in the last 20 min) the app sends a one-token request every 4 minutes so the server stays loaded; it never starts it.
- Errors are written to the run log, and a cancelled step no longer writes into the next task's log.
- Refusing targets that are not on the screen (Jurek: "powinien odmawiać, jak nie widzi"). Log-probabilities of the coordinates do not separate them (significant-digit mean: real median -0.66, absent median -1.02, heavy overlap; the last digit is always ~uniform). A yes/no question about a 360×220 crop around the grounded point with a red ring at its centre does (`tools/hp_speed/verify.py`, P(yes) from the answer token): real targets p25/p50 0.55/0.70, absent targets p50/p90 0.35/0.46, the 3 misses 0.35. `Brain.verify` runs after every grounding, below 0.5 the fast path says "Nie widzę na ekranie: …" and the loop records "looked for … but it is not on the screen" instead of clicking. Costs about 0.5 s over the relay (~0.1 s of model time). Live in show mode: menu Window 0.86, "Kup teraz" 0.435 (refused), "X zamykający okno Settings" with no Settings open 0.478 (refused at 0.5). About a fifth of real targets will be refused until the student is trained with negative examples.

## M2: voice and the board

Jurek's brief (2026-12-20): he talks, G-Pilot does. It never speaks and never writes on its own; it writes or draws only when asked ("wypisz na ekranie zasady dobrego przycisku"), crosses list items out as it finishes them, and asks a question on the screen only when it really has to. Jurek can draw on the screen to show it things.

- **⌃⌥V** starts or stops listening, **⌃⌥D** starts or stops drawing (pink ink, fades after a minute), menu: Słuchaj, Rysuj, Wyczyść tablicę. `gpilot://say?text=…` sends a typed request into the same session (no microphone), `gpilot://listen?on=1|0`.
- `Live.swift`: Gemini Live over WebSocket (`gemini-4-live`, fallback `gemini-3.1-flash-live-preview`). The live models only accept the AUDIO response modality; the audio is never played and the instructions forbid speech, so in tests it produced 0 bytes of audio and answered with tool calls only (0.55-0.8 s after the question). Input transcription shows what Jurek said in the listening pill. Context window compression and session resumption keep long sessions going.
- `Mic.swift`: microphone → 16 kHz PCM16, 100 ms chunks. `ScreenStream.liveJPEG`: 1024 px frames, up to 2 a second when the screen or the ink changed, otherwise one every 4 s, with the user's ink painted in (G-Pilot's own windows stay out of the frames). 5 quiet minutes stop listening.
- Who points: Gemini Live points well on a full inline screenshot (6/8 targets) but badly on realtime video frames (the Help menu came back at x 920/750/443 instead of ~255), so tools take targets in words and Holo on the HP grounds them, with the yes/no check from M1.5 (`Pilot.locate`).
- Tools (`Voice.swift`): `open_app`, `quit_app`, `click`, `type_text`, `press_keys`, `scroll`, `write_note`, `write_list`, `check_item`, `add_items`, `circle`, `arrow`, `ask`, `erase`, `clear_board`, `board_state`. Safety from M1 still asks before sending, paying, deleting, window buttons and ⌘Q; keys and text never go to G-Pilot itself.
- `Board.swift`: a click-through full-screen panel (status-bar level) shown only while something is on it. Notes and lists type themselves in, crossed-out items get an amber line drawn across and a ✓, circles and arrows draw themselves, labels sit in free space. Look is v1; the design session (`gpilot-design` branch) is collecting references and directions.

Tested with typed requests (2026-12-20): "Wypisz na ekranie 4 zasady dobrego przycisku" → a 4-item list top right; "Odhacz pierwszy i trzeci punkt" → both crossed out; "Zakreśl menu Window" → circle (first description refused as not visible, second one found); "Pokaż strzałką ikonę mikrofonu" → labelled arrow; "Otwórz Kalkulator i policz 12 razy 3" → `open_app` 0.8 s + `type_text "12*3"` with Enter, result 36; "Zamknij Kalkulator" → it used ⌘W then ⌘Q without checking which app was in front, hence `quit_app` and the ⌘Q confirmation. Board tools return in ~0 ms, tools that look at the screen in 2.7-4.4 s over the relay (ground + check). Not yet tested: the microphone itself (needs Jurek's permission) and drawing with the mouse.

First voice session by Jurek (2026-12-20, microphone allowed): he circled the README.md link in the Claude chat in pink and said "Co to jest? Otwórz mi ten plik w nowym Finderze". Gemini read the ink correctly ("link README.md") but had no file tools, so it right-clicked the link 15 times, walked a context menu (which had Delete) with arrows and Enter, opened Finder in Downloads and finally asked where the file is. Fixes:

- `reveal_file` / `open_file` (`Files.swift`): Spotlight by exact file name in the home folder, ranked by the hint (a project name on the screen), then Jurek's project folders (`~/Downloads/AI/`), then the most recent change; opened with `open -R` / `open` (`NSWorkspace.activateFileViewerSelecting` silently did nothing from the background app). Spotlight hides Downloads, Documents and Desktop from apps without access, so the first search lists those folders once and macOS asks for access; with a hint that matches nothing the tool says so instead of showing a random file.
- Brakes: the same action a third time within six, or 15 actions since Jurek last spoke, return "stopped: … ask the user". Enter or Space on a highlighted menu item named delete/send/pay needs a yes.
- Instructions: a question from the user ("co to jest?") is a request, so one short note next to the thing; pink lines are the user's drawing; files go through the file tools, never through chat links or menus; after two failed tries close the menu with Esc and ask.
- Tested with a typed request: "Co to jest README.md? I otwórz mi ten plik w nowym Finderze" → a one-line note top right and `reveal_file`.

Second voice round (2026-12-20, evening). "Otwórz plik README w folderze Michaela Jacksona w ChatGPT": the hint "ChatGPT" picked the newest README there (Caramel-2); Gemini also quit Finder and Xcode unasked and, in Calendar, looked for the month arrow on the wrong side, asked Jurek to click it himself and left the question on the screen. Fixes:

- Files: names without an extension match any extension; hint words must be whole words of the path ("25" no longer matches digits inside other names); several equally good files come back as a list instead of a guess; when the user's words match no folder, the result lists every project that has the file and every project without it, so the model can map "Michael Jackson" to `Motown 25` and say that this project has no README; `reveal_folder` opens a project folder; `path` picks one file from a list.
- `quit_app` closes without asking only apps the user named (heard words, English, localized or Polish name); anything else needs a yes.
- When the user starts speaking (or types into the panel while voice is on) the model gets a sharp 1440 px screenshot as context, old questions disappear, the date is in the context, and his words are written to the run log (`heard`). After every action the tool result goes back together with a fresh screenshot of the result. One question on the screen at a time. Text typed into the panel while voice is on goes to the voice session (a typed "tak" had been run as a new task and typed into Claude).
- `scroll` scrolls the middle of the screen when it cannot find the named area; "not visible" says what is at the spot instead.
- Verified: the README flow now ends with "W projekcie Motown 25 nie ma pliku README…" and "tak, otwórz ten folder" opens Motown 25 in Finder in 5 ms; "Otwórz Kalendarz…" uses shortcuts instead of clicks.
- Still failing: "Pokaż mi w Kalendarzu 30 stycznia". The go-to-date dialog misreads typed dates (landed on March 2027), and stepping months the model pressed cmd+left instead of cmd+right and then asked the user to scroll. gemini-4-live is weak at careful multi-step UI work; next options are a stronger planner for multi-step tasks (sharp screenshots, non-live model) or the distilled student.

Calendar by scrolling (Jurek: "czemu on nie może po prostu scrollować w dół?"). In Calendar's month view a scroll of 3 (9 line events) does not move it, 15 moves about two weeks, so `scroll` now accepts up to 40 and the instructions say: reach other dates by scrolling (8 ≈ a week, 30 ≈ a month), check the frame after each scroll, no month arrows and no go-to-date dialog. "Pokaż mi w Kalendarzu 30 stycznia" from today: three scrolls (30, 15, 20), 30 January on screen. Slow (5-6 s per scroll) because each scroll first tries to find the named area on the HP before falling back to the middle of the screen.

Also fixed: a `gpilot://` link that launched G-Pilot crashed it (`application(_:open:)` arrives before `applicationDidFinishLaunching`, implicitly unwrapped `pilot` was nil); links now wait until the app is set up.

Faster scrolling (Jurek: "przyspiesz to przewijanie"): a scroll was ~5.5 s, of which ~2.5-3 s went to grounding the named area on the HP only to fall back to the middle, and ~1.6 s to 90 single-line wheel events. Now `scroll` grounds a target only for a part of a window (sidebar, list, panel, popup) and otherwise scrolls the centre of the front window (AX focused window), and sends up to 8 lines per wheel event. A direct scroll of 15 moves Calendar the same two weeks in 0.4 s instead of 1.4 s; a voice scroll step including the fresh frame back to Gemini takes ~1.0-1.2 s. With the rule to read the day numbers in the grid rather than the header, "Pokaż mi w Kalendarzu 30 stycznia" is one scroll of 30 in 1.2 s and stops with 30 January on screen.

One gesture (Jurek: "wszystko ma być robione Control Option… przytrzymuję, mogę kursorem zaznaczyć i mówić, a agent już w trakcie robi"): `HoldKey.swift` watches ⌃⌥ alone (global and local flagsChanged/keyDown monitors). Both keys down starts the microphone at once (audio buffered, nothing sent), still held after 0.18 s with no other key = a hold: the board goes into drawing mode, a sharp frame goes to Gemini and the buffered and live audio stream in; Gemini's own voice activity detection acts on pauses while the key is still down. Let go: 0.3 s tail, `audioStreamEnd`, microphone off. ⌃⌥ with any other key (⌃⌥Space, other apps' shortcuts) is ignored. ⌃⌥V and ⌃⌥D are gone; the menu keeps "Słuchaj cały czas" and "Rysuj". `InkCatcher.swift` takes drags at the AppKit level because ⌃-click is a secondary click that SwiftUI's drag gesture never sees.

State: hold-to-talk works (Jurek's own hold at 18:09 was heard and answered). Drawing during the hold does not show ink yet in a synthetic test (CGEvent ⌃⌥ + drag); not debugged further yet.

Hold gesture fixes (Jurek: "jak robię control option, włącza się rysowanie, a nie mogę mówić… nie widać, czy słucha"):
- A voice session could look alive after its socket had closed (it had been started by a typed test), so held audio went nowhere. Every press now checks `Live.isOpen` and reconnects when needed; a release's delayed clean-up no longer stops the microphone of the next hold; every hold is logged (`hold` start/end, `chunks_sent`, `live_open`, `live_closed` reasons). Two holds in a row: 10 and 20 chunks sent, socket open.
- The pill: while ⌃⌥ is held it shows the voice bars plus a pink dot (drawing on); after the release it stays with still dots while the agent works (from the release, or the last transcript arriving after it, until the model ends its turn with no tool running; at most 15 s with no sign of work) and then goes. Holding ⌃⌥ hides the panel, because look E hides the pill under it.

Web services in the browser (Jurek: "powinien otwierać w przeglądarce rzeczy, np. gmaila"). The first voice mail ("napisz maila do Jana…") opened the Mail app, which has no account on this Mac, so ⌘N showed "Add Account" and the agent started typing the address there (stopped by the send confirmation, Jurek said no). Now:
- `Web` in `Direct.swift`: "otwórz Gmaila / YouTube / Kalendarz Google / Dysk / ChatGPT / GitHub / Instagram / Librus / Gzowo…" or a written address opens in the default browser (Apogee) without the model: "Otwórz Gmaila" took 127 ms.
- Voice tools `open_url` and `compose_email` (Gmail's compose window with to, subject and body filled in; it never sends, sending is a click on Wyślij that needs a yes). Instructions: web services in the browser, mail through Gmail, never the Mail app; stop at sign-in, add-account and password dialogs.
- ⌘↩ / ⌃↩ need a yes in every app (they send in Gmail and most web chats); the confirmation now says "Wpisać „…” i nacisnąć Enter w …? To może coś wysłać." instead of claiming it sends.

Separate pointer (Jurek: "dalej nie ma osobnego kursora"). The pilot no longer takes the user's mouse: only its own pointer (Marker) glides to the target, and the click happens without the cursor:
1. Accessibility first (`Executor.press`): the element under the point (or up to 3 parents, stopping at window, scroll and web areas) gets `AXPress`, `AXShowMenu` for a right click, or focus for a text field. Calculator AC, 4, 2 → 42 this way.
2. Where that is not possible (canvas, double click), a real click at the point and the cursor warped straight back to where the user had it. Scrolling works the same way (wheel at the point, cursor back).
3. Tried first and dropped: mouse events posted to the app's pid (`postToPid`): the cursor stayed, but Calculator ignored the clicks. Also on the way: Notification Center keeps an invisible full-screen window at layer 21, which made every point look like system UI.
Moving the mouse no longer stops the pilot (it is not using it); keys still do.

