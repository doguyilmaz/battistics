# Editor end-to-end verification

The product under test is this Next.js editor template. `promo/` demo applications are outside this suite. Every scaffold copies the config, tests, fixtures, harnesses and its own GitHub Actions workflow.

## Run it

Requires Node.js >=22.12, Bun 1.3.9 and installed Google Chrome. App runtime itself supports Node >=20.9. Tester Army is pinned to `e2e@0.16.0`, `@e2e-dev/web@0.11.2`, `playwright@1.63.0`. No `agent.*` steps or model credentials are used in this deterministic suite.

```bash
bun install --frozen-lockfile
bun run typecheck
bun run build
bun run test:e2e:list
bun run test:e2e
SCREENSHOTS_E2E_PRODUCTION=1 bun run test:e2e
```

`bun run test:e2e` runs 58 tests: 55 tests that directly drive/inspect the product with Tester Army (30 in `tests/editor.e2e.ts`, 11 for Style Lab, Scene Playground and the magnifier in `tests/scene-style-lab.e2e.ts`, 14 for iPhone Duo, App Store creatives and the issue 41 export regression in `tests/targets.e2e.ts`), plus three tests that run 56 existing regression groups (35 browser/export, 12 UI, nine API). Nested loops cover every advertised device size, layout, orientation, theme and built-in font. Counts refer to test/group definitions, not every loop iteration.

For one direct regression:

```bash
E2E_TELEMETRY_DISABLED=1 npx e2e run tests/editor.e2e.ts --grep 'watchos opens'
```

For the existing harnesses against a server you have already started in a **disposable** project:

```bash
bun run test:regression http://localhost:4312
BUG_BASH_FILTER='connected overlays' node tests/harness/bug-bash.cjs http://localhost:4312
```

These manual commands write the supplied server's disk project and uploads; the normal Tester Army command creates that disposable server automatically.

To exercise cold dev compilation after API-only traffic, start `node e2e-army/server.cjs 4312` from this template in one terminal, then run `node scripts/api-bug-bash.cjs http://localhost:4312` from the repository root in another. The server makes a disposable copy; stop it with Ctrl-C afterward. The equivalent standalone-scaffold command is `node tests/harness/api-bug-bash.cjs http://localhost:4312`. Run this before a browser requests the page so it covers the native ESM Tailwind config-loading regression.

## Isolation and artifacts

The runner starts `e2e-army/server.cjs` on port 4312. It makes a unique system temporary directory containing the app, symlinks only `node_modules`, then starts Next with that directory as cwd. `/api/project`, image uploads, font uploads and runtime asset routes therefore read/write the disposable copy. Teardown removes the copy. An already occupied port causes a startup failure: the config never silently reuses a live editor. Run suites sequentially because API and export harnesses mutate their isolated server project. Tests restore the API project after mutations too.

The browser provider uses Playwright's `channel: 'chrome'` to launch installed **Google Chrome**, then leases its CDP endpoint through the published `BrowserProvider` contract. No Chromium fallback. `SCREENSHOTS_E2E_HEADED=1` opens visible Chrome. Dev mode uses `next dev --webpack`; Turbopack refuses dependency symlinks outside the temporary copy. Production mode copies `.next` from the built template and runs `next start`.

The default `.e2e/` output contains:

- `report.json`: selected tests, status, steps, errors, counts and artifact links.
- `summary.md` and `junit.xml`: readable and CI summaries.
- `artifacts/`: real exported ZIP downloads, failure screenshots and retained failure traces.
- `logs/app.log`, `logs/{api-bug-bash,ui-bug-bash,bug-bash}.log`: application and individual regression group output.

Use the default output directory for this suite's ZIP-content checks; the published download fixture returns an attempt-relative path, so the ZIP helper finds that path beneath `.e2e/artifacts` without assuming runner-generated test IDs. CI uploads the output directory on success and failure and runs dev and production with Chrome. Dependencies install with the frozen Bun lockfile.

## Flow matrix

| Product flow | Verification |
| --- | --- |
| iOS, Mac, Android tabs and last selected device | Direct tab round-trip verifies device and preserved copy; UI harness verifies all combinations. |
| iPhone, iPad, iPhone Duo (4 decks), Apple TV, Watch, CarPlay, Mac, Android phone, 7-inch/10-inch tablets, feature graphic, App Store creatives (3 decks) | Seventeen direct deck tests edit/create/undo on each device; browser harness exports every device at every advertised size and checks screenshot pixels. |
| iPhone Duo orientations and displays | Direct test switches outer portrait → landscape → inner landscape → inner portrait → outer, edits copy, checks each deck keeps its own copy and a hand-placed rotated transform, the saved device/orientation, and reload. UI harness iterates every layout on both Duo displays in both orientations. |
| iPhone Duo and creative export sizes | Seven direct ZIP tests check exact 1398×2034, 2034×1398, 2007×2853, 2853×2007, 5244×2950, 3840×1646, 3840×2560 and 1920×1280 PNGs, file paths, PNG color type 2 and no alpha. |
| Legacy project upgrade | Direct v2 project with a hand-placed caption saves as v3 with the existing deck unchanged and every new deck present. |
| Creative guides | Direct test finds the safe-area guide and both placement previews on the editable canvas only, never in the export canvas. |
| Issue 41: cleared copy in exports | Direct test confirms the editable canvas shows the `LABEL` / `Headline goes here` hints, then exports a cleared screen and a zero-width-space screen and requires them to be pixel-identical. Against the unfixed CSS it failed with 14,379 differing bytes; it passes with the fix. |
| Portrait/landscape and every layout | UI harness iterates devices/layouts and both supported tablet orientations, checks editing/persistence. |
| Screen create, select, duplicate, delete, empty state, reorder | Direct CRUD and keyboard reorder assertions; UI harness pointer/keyboard ordering, selected copy, final-slide deletion/undo and usable empty states. |
| Undo/redo, cross-deck editing, shortcuts | Direct regression proves rapid copy edit + Add screen preserves copy after Undo on ten decks; harness checks typing, menu arrows, cross-deck history and undo/redo. |
| Inspector/canvas label, headline/tagline, copy ideas | Direct editable headline formula, locale edits and deck editing; harness inline clearing/retyping, plain paste, fallback behavior and caption appearance. |
| Text/image elements, size, transforms, layering | UI harness adds/selects/deletes text and image elements; actual pointer drag/resize; rotation, fit, fade, stacking and undo; draft-size Escape cancels. |
| Layout/background/text contrast/theme/font menus | UI harness explores layouts, secondary screenshot preservation, custom backgrounds and draft hex, typography reset; iterates built-in themes/fonts and preserves content; browser harness verifies feature-graphic contrast. |
| Screenshot picker/upload, secondary screenshots, icons | Actual PNG/JPEG round trips, inspector picker, feature graphic icon PNG composition, reloading uploaded assets; invalid files retain previous selection; race/clear latest upload wins. |
| Font import, errors and overlapping imports | Valid real WOFF2 upload/browser decode/reload/export; invalid/truncated containers rejected; latest response wins; font-load timeout unlocks controls. |
| Locale and RTL | Direct EN/DE/AR editing and computed Arabic direction; browser harness checks inline locale clearing/fallback and independent Hebrew/Latin direction. ZIP tests assert per-locale names/counts. |
| Autosave, reload, local cache, retry, concurrent revision conflict | Direct real disk edit/reload/cache and stale API revision; browser harness serialized slow saves, queued revision advance, two real tabs, invalid project load, failed-save retry, beforeunload warning. |
| Connected/isolated crops and off-canvas transforms | Direct mode toggle/undo/redo; browser harness decodes exported PNG pixels across a boundary in both modes and compares out-of-bounds composition. |
| Export ZIP/files/count/dimensions/RGB and screenshot composition | Direct real 24-PNG Watch ZIP validates filenames, EN/DE, advertised dimensions, PNG color type 2 and nonuniform pixels; harness every device/file resolution and screenshot/overlay/icon pixels. |
| Export lock, progress, failure and fallback | Harness editor becomes inert immediately through ZIP completion, downloads once, unlocks; missing/corrupt/stalled assets/font fail with actionable messages; failing/silent/throwing workers use inline encoder; encoding failure is observed safely. |
| Narrow viewport, touch, keyboard access | Direct 390px layout and keyboard reordering; UI harness 390–1440px screenshots/layout, scrollable inspector, touch actions without hover, keyboard canvas image focus and Fit active screen recentering. |
| API inputs, origin, limits, asset serving and migration | Direct invalid project/no mutation, stale conflict, corrupt image/font and foreign origins; API harness exact JSON type/origin, request byte limits including chunked upload, concurrent atomic uploads, runtime filename/traversal rejection and legacy migration. Root repository reads the live skill migration; standalone scaffold uses the bundled recipe fixture. |
| Scene Playground | Direct backdrop/flow/decoration/tilt/case edits render on every screen, persist, undo/redo as one step and reset to the classic scene; ZIP test decodes a tilted, glowing, spotlit export at exact size; a flowing spotlight deck is checked for equal brightness on every exported screen. |
| Style Lab looks, locks, saved looks, comparison | Direct four-look listing, Apply as one undo step keeping copy and layouts restorable, Colors/Layout locks across Shuffle, all-locked disables Shuffle, per-screen headline sizes survive a look, the Apply toast's Undo refuses to revert a later edit, saved looks survive reload/apply/remove, comparison PNG download is a real tall PNG. |
| Magnifier | Direct add, keyboard focus, zoom, shape, remove; ZIP export with a magnifier; partial callouts accepted by the API and completed; malformed scene/savedLooks/callout rejected; out-of-range values clamped on load. |
| Reset and cancel reset | Harness reset-all preserves app/theme/locales, editor confirmation allows cancellation; structural reset has separate undo boundary. |

## Honest limits

- Apple's iPhone Duo bezels are not in the repository (licence) and were not used: bezel measurement and the real-bezel render/export path were verified with a synthetic bezel PNG of known geometry, not Apple's files.
- Universal creative header/search crops are centred estimates, not Apple's published crop. The art safe areas come from Apple's templates.

- Chrome on a local desktop and emulated touch/viewport sizes are verified. Real iOS/Android hardware, WebKit/Firefox rendering and installed macOS system fonts on other operating systems are not covered.
- This is flow/regression coverage, not a complete accessibility audit, visual pixel-baseline suite, load test, or exhaustive security scan. Keyboard actions and responsive overflow are exercised; screen readers, every contrast combination and every tab sequence are not exhaustively judged.
- Export exposes a busy/progress state and error recovery. The product has no export-cancel control; no cancellation test is presented as covered. Reset dialog cancellation is a separate flow.
- Font coverage uses valid bundled WOFF2 and corrupt containers. It does not enumerate every licensed TTF/OTF/WOFF binary or font family.
- The suite never submits to App Store Connect or Google Play. It validates the editor's declared export contract; hosted store acceptance is not verified.
- Existing harnesses retain fixed short waits from the previous regression work. New direct Tester Army flows use readiness assertions/responses/download events. All selected tests must pass; there are no skip declarations disguising untested areas.
