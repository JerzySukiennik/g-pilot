# G-Pilot on-screen UI: "Czarny i cichy" (direction E)

Approved by Jurek on 2026-12-20. This replaces the "Autopilot" look (AP annunciator, mode words, step counter, thought line) and the earlier explorations in `warianty.html` (A-D), which are kept only in git history.

**Implemented natively** (no HTML prototype, at Jurek's request): `app/Sources/Pilot/Look.swift` (tokens, text written on the screen, marks, ink, voice bars, shared `LookState`), the views in `Board.swift`, `Marker.swift` (the pointer), `PanelView` in `Panel.swift`, and `wireLook()` in `App.swift` (ink colour from the live frames via `ScreenStream.luminance`, pointer think / pause / shake from `Pilot.phase`). To see every state on the real screen without the model: `G-Pilot.app/Contents/MacOS/Pilot --look-demo` (`LookDemo.swift`; it puts up a black desktop and a sample page, never clicks, lets clicks through and quits after about 40 s).

Measured on the Intel MacBook Pro 2019 (macOS 26): GPU 0 % while the list, the pointer and the quiet pill sit on screen, 0-6 % while things animate.

## 1. Principles

1. **Pitch black.** Every surface G-Pilot owns is `#000000`. No greys pretending to be black.
2. **Quiet.** While the pilot works, nothing on screen says what it is doing in words. Jurek sees it in the pointer moving and in what it writes. Text appears only when Jurek asked for it, when the pilot needs an answer (a question, a consent), or when it cannot find something.
3. **Written straight on the screen.** No plates, cards, bubbles or frames around text. Legibility comes from a halo around the letters (section 4).
4. **Plain Polish, no codes.** Never `AP`, `HOLD`, `NO TGT`, `THINK`, `CLICK`, step numbers or timings in the UI. Those belong in the run log.
5. **Light on the GPU** (Intel MacBook Pro 2019): small windows, Core Animation layers (`CAShapeLayer`, a rasterised text layer), no `NSVisualEffectView`, no backdrop blur, no full-screen redraw. Static ink is rasterised once (`shouldRasterize = true`) and only moving layers update.

## 2. Tokens

| Token | Value | Use |
|---|---|---|
| `black` | `#000000` | pill, pill buttons (secondary uses `raised`) |
| `raised` | `#2A2A2C` | secondary pill button |
| `ring` | `rgba(255,255,255,0.20)`, 1 pt, inside the capsule | pill outline, so the pill is visible on a black desktop |
| `ink.dark` | `#FFFFFF` | pilot ink and text over dark backgrounds |
| `ink.light` | `#111111` | pilot ink and text over light backgrounds |
| `halo.dark` | black: 1 pt at 90 %, 2 pt at 90 %, 6 pt blur at 75 %, 14 pt blur at 55 % (y +2) | around white ink |
| `halo.light` | white: 1 pt at 95 %, 3 pt at 95 %, 8 pt blur at 85 % | around dark ink |
| `user` | `#FF375F` (systemPink, dark), 4.5 pt; under-stroke `rgba(0,0,0,0.35)` 9 pt | Jurek's own ink |
| `dim` | `#8D8D93` | placeholder text in the input pill only |

**Adaptive ink.** When a text block or a mark appears, sample the mean luminance of the current screen frame under its bounding box (the app already streams frames). Luminance above 0.55 means a light background: use `ink.light` with `halo.light`; otherwise `ink.dark` with `halo.dark`. Decide once per element when it appears and never flip it while it is visible. The pointer trail uses the same rule, re-sampled at most every 100 ms.

Halo in AppKit: draw the text with Core Text twice into one layer, first a stroke pass (`.strokeWidth` positive, halo colour, round joins, 2 pt) then the fill pass; set the layer's `shadowColor` to the halo colour, `shadowRadius` 6, `shadowOpacity` 0.75, `shadowOffset` (0, -2), and rasterise. Strokes (rings, arrows) get the halo as a wider under-stroke: same path, halo colour, line width + 4 pt.

## 3. Type

All text is **SF Pro Rounded Semibold** (system font with the `.rounded` design, weight `.semibold`), tracking 0. It covers Polish letters and ships with macOS, nothing to bundle.

| Role | Size / line height | Notes |
|---|---|---|
| List title | 27 pt / 1.2 | tracking -0.2 pt, 6 pt gap below |
| List item, body text | 20 pt / 1.34 | no bullets; numbered lists use "1." at 50 % opacity |
| Question next to a thing | 21 pt / 1.3 | |
| Short note ("Nie widzę …") | 18 pt / 1.3 | |
| Pill text | 13 pt | buttons 13 pt, 22 pt tall |
| Input placeholder | 17 pt regular, `dim` | "Co mam zrobić?" |

Text blocks wrap at 360 pt and are left-aligned. A done item keeps its text and gets a 2.5 pt strike line; the item drops to 50 % opacity.

## 4. The pill (voice and the few states that need words)

One small black capsule, centred at the bottom of the main screen, `visibleFrame.minY + 24` pt (above the Dock when the Dock is visible). Voice bars, quiet dots and the drawing indicator are drawn by the board's click-through overlay. Everything that needs words or buttons (input, consent, pause, results, problems) is the panel window in the same spot: an **opaque** black window (Jurek's rule: app windows stay opaque, a transparent one with glass measured 60-95 % GPU) sized to its content, whose own rounded corners make it a capsule. While the panel is on screen (`LookState.panelVisible`) the board's pill steps aside, so only one capsule shows.

- **Shape:** capsule, height 30 pt, corner radius 15, fill `black`, 1 pt `ring` inside, layer shadow `0 8 24 rgba(0,0,0,0.5)` with an explicit `shadowPath`.
- **Bars:** 7 bars, 3 pt wide, 3 pt apart, corner radius 1.5, white. Heights 3-18 pt from the microphone level (7 frequency bands or 7 delayed copies of the RMS). Attack 60 ms, release 140 ms, redraw at most 30 fps and only when a height changes. Base size 66 × 30 pt.

| State | Pill content | When |
|---|---|---|
| hidden | nothing | idle, microphone off |
| listening | 7 live bars | Jurek is speaking |
| quiet | 7 dots (bars at 3 pt) | microphone on but silent, or the pilot is working |
| input | 520 × 44 pt, text field "Co mam zrobić?" (SF Pro Rounded 17 regular) | ⌃⌥Space; Enter sends, ⌥Enter only shows |
| pause | `⏸ Pauza` + **[Wznów]** (white button, black text) | Jurek moved the mouse or typed while the pilot worked |
| consent | `Kliknąć „Zamów wydruk”?` + **[Nie]** + **[Tak]** | before buying, sending, deleting, passwords; Esc = Nie, Return = Tak |
| done | `✓ Gotowe` | 1.2 s after a task ends, then back to quiet or hidden |
| problem | one short sentence, e.g. `Brak połączenia z HP` | connection or permission errors, 3 s |

Consent text is the action and the thing, nothing else ("Wysłać wiadomość do Rysia?", "Usunąć 3 pliki?"). The cost or detail goes in only if it fits in 40 characters.

**Motion.**
- Enter: from 8 pt lower and opacity 0, spring damping 1.0, response 0.35 s.
- Exit: opacity to 0 and 6 pt down, 160 ms, `cubic-bezier(.55,.055,.675,.19)` (exits are faster than enters).
- State change: the capsule width follows a spring (damping 1.0, response 0.32 s); old content fades out in 120 ms, new content fades in over 180 ms `cubic-bezier(.165,.84,.44,1)` with scale 0.96 → 1. No blur.
- Button press: scale 0.96 on mouse-down, 100 ms ease-out, back on release.

## 5. The pilot's pointer

A rounded arrow, about 1.3 times the size of the system pointer, white with a dark rim, so it is never confused with Jurek's black system pointer.

- **Path** (20 × 20 pt box, hotspot = tip at 0,0): `M0 0 L19.5 7.4 L11 10.8 L7.6 19.4 Z`. Corners are rounded by stroking the same path in the fill colour, 2.6 pt, round joins. Under it the rim: same path, `rgba(0,0,0,0.55)`, 5.5 pt, round joins. Drop shadow `0 1.5 2.5 rgba(0,0,0,0.35)`. Draw at scale 1.3 (about 26 pt).
- **Window:** one borderless, click-through window over the main screen, level `.screenSaver`; the pointer, its trail and its rings are small layers in a flipped sublayer (top-left origin, the same coordinates as Executor). Nothing redraws while the pointer stands still.
- **Flight:** while the pilot drives the real mouse, the pointer rides on Executor's glide (`move(to:)`). When it flies on its own (`glide`, the "only show" mode, and later the separate pointer), independent springs on x and y, damping 1.0, response `clamp(0.18 + distance / 2400, 0.22, 0.55)` s.
- **Trail:** the tip positions of the last 140 ms, drawn as one tapered polygon, 0.6 pt wide at the tail and 5 pt at the head, filled with a gradient from 0 % to 32 % of the trail colour (white on dark, `#111111` on light). Only while the speed is above 300 pt/s; when it stops, the trail shrinks into the tip over 120 ms. Off with Reduce Motion.
- **Click:** the pointer scales to 0.88 in 60 ms (ease-out), then springs back (damping 0.8, response 0.2 s). A ring at the tip grows from 12 to 22 pt radius while fading from 35 % to 0, 260 ms `cubic-bezier(.165,.84,.44,1)`.
- **Thinking** (waiting for the model): two rings around the tip, 13 pt (2 pt line, 30 %) and 20 pt (6 pt line, 18 %), breathing between 60 % and 100 % opacity with a 1.6 s period, ease-in-out.
- **Paused:** the pointer stays where it stopped at 40 % opacity; no trail.
- **Cannot find the target:** the pointer shakes ±4 pt horizontally, 3 cycles in 300 ms, and the pilot writes the note `Nie widzę „Eksportuj”` (18 pt) 12 pt to the side of the pointer, away from the screen edge. The note stays 4 s and fades over 300 ms. No other refusal text.
- **Idle:** hidden (fade 150 ms).

## 6. Writing on the screen (the whiteboard)

One transparent, click-through window per screen (`ignoresMouseEvents = true`, level `.floating`), holding only small layers. Nothing in it redraws unless it animates.

**Where.** Next to what the text is about, in the emptiest and darkest nearby area of the current frame, 24 pt from screen edges, never over the pill, never over the target itself, never under the pilot's pointer. Lists Jurek asked for ("wypisz zasady dobrego przycisku") go to the largest empty area. At most 3 text blocks on screen at once.

**Write-on.** Text appears character by character at 38 characters per second (26 ms each), line by line. Implement it as a mask that uncovers the already laid-out line, not by re-laying the text each frame. A **pen dot** (a circle 0.4 em wide, same ink colour and halo) sits right after the last uncovered character and jumps to the start of the next line; it disappears 150 ms after the block is complete.

**Strike-through when an item is done.**
1. A 2.5 pt line with round caps draws from the left edge of the item's text to its right edge, at the middle of the lowercase letters (baseline + 0.32 em), in 320 ms, `cubic-bezier(.65,0,.35,1)`.
2. From 240 ms the item fades from 100 % to 50 % opacity over 200 ms, ease-out.
3. An item that wraps strikes line by line, 220 ms per line, 40 ms apart.

**Marks.** All marks use the ink colour of their background (section 2), 3 pt, round caps and joins, and draw on with `strokeEnd` 0 → 1.

| Mark | Geometry | Draw-on |
|---|---|---|
| Ring around a control | ellipse rx = w/2 + 16, ry = h/2 + 12, starts at -126°, runs 1.08 turns with the radius growing 7 %, so the ends overlap like a hand-drawn loop | 420 ms, `cubic-bezier(.65,0,.35,1)` |
| Arrow | quadratic curve bent 25-35 % of its length to one side; head = two 13 pt strokes at ±29° | body 300 ms, head 120 ms after it |
| Underline (highlight a word or a field) | 3 pt line 4 pt under the bounding box, with a slight 1 pt bow | 240 ms ease-out |
| Consent target | rounded rectangle 8 pt outside the target, radius 14, dashed 6/5 | appears with the consent pill, 180 ms fade |

**A question about a thing** is just text written under it (21 pt, 40 pt below the point, above it when there is no room) with a short arrow up to the thing. It stays until Jurek answers by voice or clicks one of the things, then fades over 200 ms.

**Lifetime.** Lists stay until Jurek says to clear them ("wyczyść") or the task ends and he looks away for 10 s; everything fades over 300 ms. Notes stay 4 s.

## 7. Jurek's ink

When Jurek draws on the screen to show the pilot something:

- Stroke `user` (#FF375F), 4.5 pt, round caps and joins, over a 9 pt `rgba(0,0,0,0.35)` under-stroke, so it reads on light and dark.
- Tracks the pointer 1:1 with no animation while drawing; points are smoothed with Catmull-Rom (or quadratic midpoints) only for display.
- After the pilot has used the drawing (it moved to it or answered), the ink fades over 400 ms. Unused ink fades after 8 s.

## 8. Phase mapping (`Pilot.Phase`)

| Phase | Pill | Pointer | Writing |
|---|---|---|---|
| `idle` | hidden (quiet if the microphone is on) | hidden | lists may stay |
| `needsAccess` | panel: "Potrzebuję dwóch zgód…" + **[Dostępność] [Nagrywanie ekranu] [Sprawdź]** | hidden | none |
| `connecting` | quiet | hidden | none |
| `thinking` | quiet / listening | breathing rings | none |
| `acting` | quiet / listening | flies, clicks | marks if asked |
| `confirming(label)` | consent | at the target | dashed consent target |
| `paused` | pause | 40 % | stays |
| `done(s)` | panel: "✓ Gotowe" for short results, the text itself for answers | fades | lists stay |
| `failed(s)` | panel with the sentence | shakes when it starts with "Nie widzę" | none |

Removed from the UI: AP annunciator, mode words, target readout, step number, step time, the thought line, the live transcript, the `busy` status text and the speed menu in the panel. Speed is now in the app menu ("Prędkość myszy"); the thought stays in the run log.

## 9. Keyboard

Unchanged: ⌃⌥Space opens the input (or stops a running task), Enter sends, ⌥Enter only shows, Esc twice stops, any mouse move or key while the pilot works = pause, ⌃⌥V listens, ⌃⌥D draws.

## 10. Reduced motion and accessibility

With `accessibilityDisplayShouldReduceMotion`: no trail, the pointer cross-fades to the target in 120 ms instead of flying, text appears line by line with a 150 ms fade, strikes and marks appear with a 150 ms fade instead of drawing on. Breathing rings become static rings. Pill states keep their fades. With Increase Contrast: halo opacities go to 100 % and the pill ring to 40 %.

## 11. Performance budget

- Pill: 7 bars in the board overlay, a 30 fps timeline only while the microphone is live (paused for the quiet dots).
- Pointer: layers in one overlay window, updated only while moving or animating.
- Whiteboard: rasterised text layers; only the layer that is drawing on or striking animates.
- No blur anywhere. Target: GPU near 0 % when nothing moves (as measured for the current marker).
