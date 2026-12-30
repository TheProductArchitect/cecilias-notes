# Cecilia's Notes — Robustness & Threading Map

Last updated: 2026-12-30. Documents how major processes run, which thread owns them, known race/ANR/crash risks, and what was hardened in the robustness pass.

---

## Threading model (summary)

| Layer | Actor / thread | Rule |
|-------|----------------|------|
| SwiftUI views & `@Published` | `@MainActor` | Never mutate from UIKit/PencilKit delegates synchronously — defer with `Task { @MainActor in … }` |
| `StorageService` / SwiftData `mainContext` | `@MainActor` | All fetches and `context.save()` on main; heavy decode/export off-main |
| `StrokeCache` | `@MainActor` | Write-through on stroke edits; blob fetch AND `PKDrawing` decode on a background `ModelContext` (2026-07-10) |
| `MainThreadWatchdog` | Background queue | Records hangs synchronously via `SessionHealth`; DEBUG builds dump the MAIN thread's stack at hang time (SIGPROF + `backtrace()`) |
| `MetricKitCollector` | MetricKit background queue | Release-build eye: OS-collected hang/crash diagnostics (with stacks) written to `Documents/Diagnostics/*.json` on the launch after an incident |
| PDF import/export, `.ceciliabook` | Files, hashing, previews, ink and final write in `Task.detached`; rows and page drawing on main in small steps paced by `WorkPacer` | Never loop over pages on main without `breathe()`; `LargePDFResponsivenessTests` fails above 250 ms |
| MCP `.inkbook` export | `Task.detached` — build AND write on a background `ModelContext` | Pass notebook IDs across the boundary, never model objects |
| Vision / OCR / shape detect | `Task.detached` | Results applied on main only |
| UI tests (`-uiTesting`) | Main | Wipes store; CloudKit disabled in container |

---

## Process map

### 1. Cold launch

```
UIApplicationDelegate.didFinishLaunching
  → LaunchRecovery snapshot (app.shutdown.clean)
  → ModelContainer.truncateWALIfPresent [userInitiated queue, sync wait — always, any WAL size]
  → SessionHealth.consumeHadHangOnPriorSession()
  → ModelContainer.ceciliasNotesContainer() [WAL truncate again if delegate skipped — no-op when clean]
  → StorageService.init [@MainActor]
       → purgeDuplicateRows() [tombstone-aware, sync]
       → reconcileSoftDeleteFlags()  [deferred Task — not on launch critical path]
  → SwiftUI RootView → LibraryView.onAppear
       → drainPendingNotebookDeepLink() [launch resume missed by onChange]
       → runOneTimePageCountBackfillIfNeeded()
       → scheduleExportAll()  [entire build+write on a background ModelContext]
       → SearchIndexService.loadAsync()
```

**ANR risks:** Large notebook host rebuild; overlay `@ObservedObject viewModel` fan-out (Text/Sticky/Shape still full VM).

### 2. Editor open

```
Library tap → EditorViewModel.init
  → fetchPages + dedupe
  → StrokeCache.prewarmNotebook [detached decode, main insert]
ContinuousCanvasView.makeUIView
  → rebuildPageHosts [all page UIKit hosts + PageOverlaysContainer]
  → mountActivePageCanvasFirst [one PKCanvasView]
  → next runloop: updateCanvasMembership [remaining warm band]
mountCanvas
  → cache hit: sync assign drawing
  → cache miss: empty drawing + detached blob fetch (background ModelContext) + decode
       → generation guard + skip if isDirty before apply
```

**Mitigations applied:** Active-page-first canvas mount; async stroke blob fetch + decode with generation/isDirty guard (the blob READ used to run on main per mount — the 8-inked-pages scroll ANR); cached overlay fetches (Audio/Image/PDF/Highlight).

**Membership policy invariants (2026-07-15/16, device-log confirmed twice):**
mount and unmount bands MUST differ (hysteresis; keep band = warm band +
one viewport); mid-scroll canvases AND overlay trees are capped at 8 —
above the cap, only out-of-keep-band pages evict; at-rest trims are
budgeted (≤3 canvases + ≤3 overlays per pass, chained passes drain the
rest) because a one-frame mass teardown after a fling was a visible
hitch; at-rest warm-band mounts go through the one-per-runloop-tick
scheduler (a single-pass mount burst was the "laggy editor open").
Regressions here present as ACCUMULATION, not crashes — a DEBUG
tripwire logs `[Membership] INVARIANT VIOLATION` when mounted hosts
exceed cap+budget+2; treat any occurrence in a device log as a bug.

### 3. Drawing & autosave

```
PKCanvasViewDelegate.canvasViewDrawingDidChange   [USER ink only — see guard below]
  → hosts[i].isDirty = true
  → debounced 1.2s Task → savePageAsync
       → StrokeCache write-through (immediate, main)
       → PKDrawing.dataRepresentation() [Task.detached — 50-300 ms on inked pages]
       → re-fetch page by id → updatePageStrokes(strokeData:) → context.save [main]
```

**Programmatic-apply guard (2026-07-18, INVARIANT):** PencilKit fires
`canvasViewDrawingDidChange` for programmatic `canvas.drawing =`
assignments exactly as for user strokes. Every STORE-DERIVED apply in
the coordinator (mount cache/empty/decode, reload cache/fetch/empty)
must go through `applyDrawingProgrammatically { … }` —
`canvasViewDrawingDidChange` early-returns while the depth counter is
non-zero. Unguarded, a passive same-household device re-entered every
CloudKit-applied stroke as local ink: full re-save, OCR + AI-summary
rescheduling, a notebook-changed hint back at the sender, and a
live-ink REBROADCAST whose ghost overlay painted "faded ink" over the
sender's page (the echo loop). User-initiated programmatic mutations
in EditorViewModel (undo-all, clear page, lasso, highlighter, shape
recognition) stay UNGUARDED on purpose — that ink genuinely changed
and must save + stream. Live-ink ghost renders MUST pin
`UITraitCollection(userInterfaceStyle: .light)` via `performAsCurrent`
— off-main trait resolution under system dark mode turns black ink
white.

**Undo managers (2026-07-18):** each `CeciliasNotesPKCanvasView` owns
a private page-scoped `UndoManager` (window-shared managers interleave
pages). History dies with the canvas on unmount — accepted; reusing a
manager across remounts would leave entries targeting dead canvas
instances ("button lit, tap does nothing"). The toolbar's
enabled-state is a 200 ms poll PLUS a synchronous refresh inside the
undo()/redo() handlers — the poll alone left a fast undo→redo tapping
a still-disabled button (regression:
`test_undoRedo_eraseStroke_immediateRedo`).
Synchronous `savePage` survives ONLY for teardown/dismiss durability
(`flushAllDirty`, renderer dismantle).

**Post-save OCR (2026-07-10):** `SearchIndexService.runOCR` (2 s
after stroke quiet) reads the drawing cache-first — `savePageAsync`
write-through guarantees a warm `StrokeCache` right after drawing —
and on a miss fetches AND decodes the stroke blob on a background
`ModelContext`. It previously pulled the multi-MB blob out of
SQLite and decoded it on the main actor after every stroke burst.
`shouldOCR` is pure property reads: it used to fetch each page's
ENTIRE blob on main just to test non-emptiness, for every page of
every notebook per `refreshAll()` (launch, library events) — the
launch-time main-thread SQLite storm in the 2026-07-10 device
capture. Ink existence is checked inside `runOCR`'s background
fetch; blank pages get their index entry stamped (empty text) so
they don't re-queue.

**Stroke save ownership:** `EditorViewModel.performSave` / vm-level `flushPendingSaveSync` stroke path removed — only per-host debounce + `canvasFlushAllHandler` flush dirty pages.

**Race risks:** Single `viewModel.canvasView` pointer vs multi-page canvases — undo may target wrong page if user scrolls mid-stroke. **Open issue R2:** per-page canvas map.

**System undo gestures:** `CeciliasNotesPKCanvasView.editingInteractionConfiguration == .none` (2026-07-10) AND `NoSystemUndoHostingController` for the per-page overlay/template hosts (2026-07-11). iPadOS's three-finger gestures fire `undoManager.undo()` on the SHARED window undo manager (where PencilKit registers every stroke); the canvas-only opt-out left the full-page overlay hosts as a route in — phantom undo recurred until they opted out too. Do not remove either half. Toolbar/squeeze-wheel undo call `undoManager` directly and are unaffected; DEBUG builds log `[Undo] will UNDO/REDO — caller stack` for every undo any manager performs.

**Page-host reconcile (2026-07-10, device-log confirmed):** the editor diffs `viewModel.pages` and reuses hosts for surviving pages (`reconcilePageHosts`) — removed pages flush ink + tear down, added pages mount, survivors keep renderer/overlays/canvas/in-flight strokes and just re-frame. The old "rebuild from scratch on any list change" became a freeze loop when a Page row flapped in/out of the fetch (issue #3). From-scratch builds (empty host stack) still use the batched `rebuildPageHosts`. The reconcile logs `[Hosts] reconcile added=… removed=…` — the tripwire for the un-deleter. `fetchPages` sorts (pageNumber, createdAt, id) so equal page numbers can't flap order.

**Thumbnail keys (2026-07-10, device-log confirmed):** `PageThumbnailCache.Key` is `(pageId, page.updatedAt, pdfFingerprint)`. It used to fingerprint THE STROKE BYTES — every `composeKey` (per strip-row body eval / per save tick) pulled the full multi-MB stroke blob out of SQLite on the main actor, and the miss path fetched it a SECOND time. Console capture of the freeze showed continuous `sqlite3_step`/`performBlockAndWait` main-thread I/O faults while drawing. `composeKey` must stay a pure property read; render resolves strokes from `StrokeCache` (warm right after a save) or a background `ModelContext`, and `render` is explicitly `nonisolated` (an unannotated static func is MainActor-isolated under default isolation — awaiting it from the detached task hopped the PDF+ink rasterisation back onto main). Stroke rewrites that bypass `updatePageStrokes` (lasso move/delete, transform undo) must call `StrokeCommit.stampPage` or the thumbnail goes stale. `StrokeCache` prewarm now fetches+decodes on a background context too (was: all first-N page blobs read on main at editor open). Thumbnails composite image elements as of 2026-07-12 (fetched+decoded on the background context, z-ordered under the ink); image insert/delete and every `LassoTransformUndo.withUndo` commit call `StrokeCommit.stampPage` so the stamp-keyed cache refreshes.

**Multipeer sends (2026-07-10):** every `MCSession.send` egresses via `MultipeerSendQueue` (background serial, `MultipeerNotebookHint.swift`) — a `.reliable` send on a dying DTLS link blocks for seconds while the peer is still in `connectedPeers`; each debounced stroke save broadcast a hint on main, wedging draw sessions when a paired peer left the LAN ("No route to host" spam). Hints coalesced to leading+trailing per 3 s per notebook. `sendPayload` now means "handed to transport" — iCloud stays the durable path. `MultipeerPairingStore.sharedKey` is memory-cached (invalidated on store/forget) — the raw lookup is a synchronous `SecItemCopyMatching` XPC to securityd, previously paid per peer per hint.

**Shape recognition:** Pins `(canvas, pageId)` at stroke end; atomic undo grouping; `savePage` + cache write-through on apply; pill undo uses pinned `pageId` + `canvasForPageHandler`.

### 4. Lasso / stroke rewrite

```
Lasso commit → LassoGroupOps → SwiftData + StrokeCache
  → Notification.strokeContentRewritten
  → cancel pending host saves → reloadCanvases [authoritative cache apply]
```

### 5. Background / terminate

```
UIApplication.didEnterBackgroundNotification → EditorViewModel.handleAppBackground
  → flushPendingSaveSync → canvasFlushAllHandler → flushAllDirty
applicationDidEnterBackground
  → shutdown clean ONLY if !SessionHealth.hadHangThisSession
  → scheduleExportAll()
applicationWillTerminate
  → same hang guard for shutdown flag
  → scheduleExportAll() + RecordingSession.stop
```

**ANR recovery:** `ceciliasnotes.session.hadMainThreadHang` persisted from watchdog queue (not `main.async`) + dirty shutdown → library home, no auto-resume.

### 6. Foreground CloudKit / remote change

```
NSPersistentStoreRemoteChange → scheduleDuplicateSweep (2s debounce)
  → purgeDuplicateRows [tombstone wins over fresher shadow]
  → reconcileSoftDeleteFlags
```

**Churn risk:** REVERTED logs mean something un-deletes rows after reconcile — tombstone-aware dedupe + `deletedAt` belt on `fetchAllNotebooks` reduce resurrection; root reverter still TBD.

**Editor vanish guard (2026-07-17):** `EditorViewModel` holds a live
`Notebook` for its whole lifetime — a remote HARD delete invalidates
it and any later touch is an uncatchable SwiftData fatalError. The
editor listens for `NSPersistentStoreRemoteChange` (debounced 1 s)
and checks liveness by captured UUID via `fetchCount` (NEVER by
touching the held model; fetch failure = alive). Gone →
`.editorNotebookVanished` → LibraryView dismisses the editor. The Mac
editor needs no guard: it re-fetches by id per render and falls back
to "Notebook not found".

**Multipeer lane symmetry (2026-07-17, INVARIANT):** every in-app
device runs an advertiser (`MultipeerSyncService`) AND a browser
(`MultipeerSendService`); which session carries a payload depends on
who invited whom. Receivers MUST accept every message type they
implement on either end of either session — the browser lane
silently dropping `"file"` lost cross-account Send to Device while
the sender showed Sent. See MULTIPEER_SYNC_PROTOCOL §Transport.

---

## Severity matrix (open items)

| ID | Issue | Severity | Status |
|----|-------|----------|--------|
| R1 | WAL checkpoint blocking mainContext on relaunch | ANR | **Fixed** — always truncate pre-open on userInitiated queue (delegate + container) |
| R2 | Single `canvasView` for multi-page editor | Race | **Mitigated** — per-page canvas in overlay inputs; active-page-only `canvasView` binding; batched canvas mount on scroll-rest |
| R3 | Full `viewModel` on Text/Sticky/Shape overlays | ANR | **Mitigated** — `EditorPageOverlayInputs` + `Equatable`; thin `let viewModel` for mutations |
| R4 | Sync `savePage` on canvas unmount | ANR | **Fixed** — `savePageAsync`: encode off-main on unmount, draw-debounce, and deferred flush paths (2026-07-10) |
| R5 | Soft-delete REVERTED churn | Data + ANR | **Mitigated** — tombstone dedupe + deletedAt fetch belt |
| R6 | `pointHitsInteractiveElement` SwiftData fetch per tap | ANR micro | **Fixed** — per-page rect cache invalidated on element notifications |
| R7 | `@Published` from scroll delegate (some paths) | UI glitch | Partial |

### Fixed in robustness pass (2026-07-09)

| ID | Fix |
|----|-----|
| C1 | `SessionHealth` — `OSAllocatedUnfairLock` + synchronous UserDefaults from watchdog queue |
| C2 | `mountCanvas` — decode generation + `isDirty` guard; cancel decode on unmount |
| C3 | Retired vm-level stroke save; `handleAppBackground` → `flushPendingSaveSync` |
| C6 | `LibraryView.drainPendingNotebookDeepLink` on appear; launch resume gated on `resume.enabled` |
| C7 | Tombstone-aware `purgeDuplicates`; `fetchAllNotebooks` requires `deletedAt == nil` |
| C8 | Audio finger yield under drawing tools (`pointHitsAudioElement`) |
| — | Shape undo grouping + `PendingShapeReplacement.pageId` |
| — | Import `resetPages` deletes `PageElement` rows |
| — | Lasso `reloadCanvases` authoritative (no `isDirty` skip) |
| — | V5/V6 wipe uses correct `-wal` / `-shm` path suffix |
| — | Search index `refreshAll()` after `loadAsync()` on library mount |
| — | Per-page overlay canvas via `canvasForPageHandler`; Text/Sticky/Shape equatable inputs |
| — | Unmount saves batched via StrokeCache + deferred `savePage` |
| — | Interactive element hit-test rect cache per page |
| — | Launch WAL always truncated before container open (large sidecars no longer deferred) |
| — | Overlay hosts unmount off-band; tighter overlay warm band (0.25× viewport); `currentPageIndex` deferred until scroll-rest |
| — | Page hosts mount in batches of 3; canvas mounts deferred mid-scroll |
| — | Unmount stroke snapshots at capture time (fixes phantom undo on remount) |

---

## Removed test / diagnostic infrastructure

| Removed | Reason |
|---------|--------|
| `HostingHierarchyDiagnostics.swift` | Concluded investigation; swizzle overhead |
| `TouchPathLogger.swift` + attach sites | Touch-path probe no longer needed |
| `FourFingerTapDetector` in `RootView` | Dead code (empty handler) |
| Verbose `dlog` clusters | `[GestureAudit]`, `[StickyGesture]`, `[ImageGesture]`, `[AudioPlay]`, `[Pencil-diag]`, `[StateMachine-diag]`, `[BrandIcon][diag]`, `[RecordingMirror]` |

**Kept:** `dlog()` infra (DEBUG-only), `-uiTesting` / `resetForUITesting`, `MainThreadWatchdog`, `SessionHealth`, Mac DEBUG settings tab, `DebugLog.swift`.

---

## Tool-by-tool expectations

| Tool | Main-thread work | Failure mode | Guard |
|------|------------------|--------------|-------|
| Pen / pencil | PencilKit ink | ANR if overlays invalidate whole tree | Cached overlays; audio ticks isolated |
| Eraser | PK erase | — | Shape recognition skipped |
| Lasso | Selection + stroke rewrite | Stale canvas if reload races | Authoritative reload; cache write-through |
| Shape tool | SwiftUI drag → PageElement | — | Separate from stroke shape recognition |
| Shape recognition | 600ms timer + Vision | Phantom undo if cache stale | Cache + savePage on apply; undo grouping |
| Text / sticky | UITextView layout | TextKit compat warnings | — |
| Audio | AVAudioSession + 10Hz UI | Session conflicts; play blocked under pen | Finger yield on audio rects even in drawing mode |
| Highlighter | PDF text detect + element create | Undo grouping | `EditorViewModel+Highlighter` |
| Sync / export | SwiftData + JSON | Launch hitch | `scheduleExportAll` |

---

## Verification checklist

- [ ] Cold launch after force-quit during editor → library home, no auto-resume
- [ ] Open 3+ page notebook → first page interactive before siblings mount
- [ ] Draw + shape recognition → no phantom revert on scroll
- [ ] Background after normal session → clean shutdown, resume works
- [ ] Background after ANR → dirty shutdown, no resume
- [ ] Audio play button works while pen tool selected
- [ ] Lasso move → canvas matches model without next-stroke clobber
- [ ] UI tests still pass with `-uiTesting`
