# Open issues — unresolved

Status tracker for bugs and gaps that are **known but not yet
fixed**. Last reviewed 2026-12-30 (branch `release-3.1`).
Resolved items should be deleted from this file, not struck
through — git history is the archive.

Each entry: what's wrong, what's been tried, what's in place now,
and the next concrete step. Severity is the user-facing impact,
not the engineering effort.

---

## 1. Race-condition warning system (feature) — LOW

**Concept.** The dictation freeze, the ruler-touch lockout, and
the various "do A then B fast and the app dies" reports share a
shape: the user repeats a sequence we already know is risky.
The app could keep a registry of known-bad sequences, watch for
the user replaying one, and warn before the second-to-last step.

**Sketch.**
  - `KnownRaceRegistry`: a small `[KnownRace]` table compiled in
    at build time. Each entry has a name, a short user-visible
    description, an arming predicate (e.g. "ruler was the last
    tool active within 5s"), and a triggering predicate
    ("startDictation called").
  - `RaceWatchdog` observes the same notifications the editor /
    recording system already post (`.toolDidChange`,
    `[Dictation] startDictationRecording`, etc.), feeds them into
    the registry, and surfaces a non-blocking toast when a known
    pattern arms.
  - Telemetry: log each match locally so the user can review
    "things I've nearly hit" in Debug Settings. No remote
    reporting in v1.

**Why deferred.** Each landed fix eliminates one race; the
registry is most useful for the long tail. Build it once we have
≥3 concrete patterns to seed with. Currently 1 mitigated
(`ruler → dictation`) and a handful of suspicions — not enough
to pay the registry's complexity cost.

**Next step.** Catalogue two more known-bad sequences from
device logs, then build the registry against those three.

---

## 2. "Publishing changes from within view updates" warnings — LOW

**Symptom.** Up to ~12 SwiftUI "Publishing changes from within
view updates" warnings have been logged on dictation start
across the project's history. Re-baseline still pending — recent
fixes (below) may have collapsed several. A 2026-07-10 device
log shows one firing during page scroll (amid `TextCatcher
onAppear` lines), so at least one site is on the editor
scroll/mount path, not the dictation path. **2026-07-18
re-check:** still firing ~once per overlay mount during scroll
(device log: after `TextCatcher onAppear` and
`AudioElementStripContent.onAppear` lines). The audio strip's
own publishes are already deferred a tick, so the remaining
publisher is another member of the overlay mount transaction —
unattributed; candidates are the active-page/overlay-input
publishes on the mount path. Each occurrence is a re-entrant
render pass mid-scroll, so this is also a (minor) scroll-feel
item.

**In place now.**
  - The `navigateToPage` cluster in `startDictationRecording` —
    `refreshPages()` + `currentPageIndex` + `pendingScrollPageIndex` —
    is wrapped in `Task { @MainActor in }` (`91b0617`).
  - Three additional synchronous `objectWillChange.send()` sites
    deferred to next runloop tick because each is fired from a
    SwiftUI `Binding` setter (auto-hide pref toggle, pixel-eraser
    width slider, `applyToolToCanvas` after a colour/width/opacity
    swap). The trigger was a slider/toggle binding, so the
    synchronous send was landing inside the active view-update
    pass. `RecordingSession.state` remains deliberately undeferred
    — the dictation state machine depends on it being set
    synchronously.

  - 2026-12-30: scroll-to-page requests in
    `ContinuousCanvasView.updateUIView` run on the next runloop; they
    published the current page during the update.

**Why still open.** Above two fixes account for the deferrable
publish sites we can identify by inspection. Any remaining
warnings need device call-stacks to pin (the synchronous binding
sites above were also identified that way).

**Next step.** Re-baseline on device under the Swift 6 build to
see whether any of the 12 warnings persist. If yes, capture
`Thread.callStackSymbols` at the offending publish sites and
defer only the genuinely-safe ones (never `state`).

---

## 3. iCloud changes while the app is open — UNVERIFIED

The push entitlement CloudKit needs to announce remote changes was
missing and was added on 2026-12-30 (iOS and macOS). Not measured yet:
no test device was signed in to iCloud.

**Next step.** With the TestFlight build on two signed-in devices, time
an edit from one to the other while both are open.

---

## 4. Closed — in-app feedback address

Now the published support address. Web pages: see the website repo.

---

## 5. Pencil "shadow" lingers briefly after pen lift — LOW
 
**Symptom (2026-07-12).** "The pen shadow is a bit slow — I can
still see the shadow sometimes after lifting the pen." The app
draws no custom pen shadow; candidates are the system Pencil
hover preview or PencilKit's wet-ink/predicted-stroke layer
lagging its swap to the committed render under load.

**Identified (2026-07-12 screenshot).** It is the Apple Pencil
Pro HOVER TIP SHADOW — an OS-composited hardware feature that
shows a realistic pencil-tip shadow whenever the Pencil is within
hover range (~12 mm). Not app-drawn; persisting after "lift" is
expected while the tip stays near the glass.

**Next step.** Compare tracking in Apple Notes. Identical lag →
system behaviour, close this entry. Notably snappier in Notes →
our `CeciliasNotesPKCanvasView` hover-recogniser rejection (added
for the stroke-shift bug) is degrading hover tracking, and that
tradeoff needs revisiting (scope the rejection to the layout
side-effect instead of the whole recogniser).

---

## 6. Crash "post dictation and summary" (v3.0 report) — HIGH

**Symptom.** User reports the app crashed after a dictation
finished and the summary appeared, on a v3.0 build. No crash
report is in Organizer yet (devices offline; Organizer sync
lags), so the exact frame is unconfirmed.

**Fixed candidates (2026-07-09).** Full audit of everything that
runs in that window found two real defects, both fixed:

1. *Poisoned geometry from the summary prepend.* An element
   sitting below 92% page height made `0.92 - normalizedY`
   negative, and a zero page height made the measured height
   infinite — `prependSummary` wrote either straight into
   `normalizedHeight`, corrupting every later render of the
   block. Now clamped; `MeetingSummaryCommitTests` locks it in.
2. *Deleted-instance renders after the duplicate purge.* The
   debounced sweep fires ~2 s after any save burst — exactly the
   finalize→structure→summary burst of a dictation stop — and
   deleted stale duplicate rows WITHOUT telling the element
   overlays, which fetch manually (not `@Query`). They kept
   rendering the deleted `PageElement` instances; property access
   on a deleted SwiftData model traps. `purgeDuplicateRows` now
   posts every element-overlay refresh notification whenever it
   actually deletes rows.

**Third candidate (2026-12-30).** The speech callbacks could resume the
same continuation twice (a final result followed by a daemon error),
which traps. Now once-only (`SpeechResultOnce`). Not proven to be the
reported crash.

**Fourth candidate (2026-12-30), fixed.** Once a dictation filled its
first page, every speech update added another page and blocked the main
thread almost continuously (64 of 65 s in a simulated run). iOS ends an
app that stays blocked, which looks like a crash. Not proven either.

**To confirm the true frame.** On the iPad: Settings → Privacy &
Security → Analytics & Improvements → Analytics Data → search
"CeciliasNotes" → share the newest `.ips`. Or connect the iPad
and let Xcode's Organizer sync. If the log shows jetsam
(EXC_RESOURCE / memory), the suspect shifts to model-inference
memory pressure during summarization, not a code defect.

**Known non-crash limitation in the same window.** If the user
is actively editing the transcript block when the summary lands
(~5–20 s after stop), the editor deliberately doesn't reload
mid-edit, and the user's subsequent persist overwrites the
summary — silent loss, not a crash. Revisit if reported.

---

## 7. Notebook open mounts pages it immediately unmounts — LOW

**Symptom.** 2026-07-18 device log: opening a notebook whose
resume page is deep in the document mounts + stroke-decodes pages
0–7 from offset 0, then unmounts all of them when the resume-page
jump lands. One-time wasted decode/mount work per open — part of
the "still a bit laggy" feel on open, bounded by the mid-scroll
canvas cap.

**Next step.** Apply the resume offset BEFORE the first
membership pass (seed the scroll offset in `makeUIView` /
first layout instead of jumping after the initial mount pass).

---

## 8. Stroke undo history dies when a page's canvas unmounts — LOW (accepted)

**Symptom.** Undo/redo for strokes is scoped per page canvas
(deliberate — a shared window manager interleaved pages). The
membership engine unmounts canvases outside the keep-band, and
the page's `UndoManager` dies with the canvas: scroll far away
and back, and undo/redo for that page starts empty.

**Why accepted.** Reusing a manager across remounts leaves
entries targeting dead canvas instances — the "undo button lit,
tap does nothing" bug class the per-canvas design eliminated.
The active page's canvas never unmounts while the user is on it,
so in-place work always has its history; only leave-and-return
loses it. Documented in ROBUSTNESS §3. Revisit only if users
report it in practice (the 2026-07-18 undo reports were the
button-state poll race — fixed — not this).

---

## 9. Library scroll: "not laggy, but not smooth" — LOW (accepted for now)

**Symptom (2026-07-18).** After the July editor-scroll work the
library grid is acceptable but not butter. User-accepted unless
cheap.

**Candidates (unprofiled).**
  - One 12pt-radius `.shadow` per notebook card
    (`NotebookCardView` ~line 193) — offscreen render pass per
    card per frame while scrolling. A `.compositingGroup()`
    before the shadow, or rasterising the card, are the usual
    wins — but both can shift visual fidelity, so profile first.
  - The overlay-mount publish warnings (issue 2) also fire on
    library surfaces via the shared card/summary publishers.

**Next step.** Instruments (Core Animation FPS + SwiftUI view
body counts) on device while scrolling a 20+-notebook grid;
change nothing without numbers.

---

## 10. Translucent-ink opacity shifts wet→dry + "text flickers under the brush" — LOW (inherent, accepted)

**Symptom (2026-07-24).** With a semi-transparent ink (brush /
watercolor at 0.85, or any tool with the opacity slider below 1)
the stroke looks one opacity *while writing* and settles to
another *on pen-lift*; existing text underneath appears to
"flicker" while a brush stroke is drawn over it.

**Root cause (confirmed, not a state bug).** The `PKCanvasView`
is transparent (`isOpaque = false`) and mounted **above** the
per-page overlays (`ContinuousCanvasView` ~line 2093), so ink
draws over text. PencilKit renders a translucent stroke's *wet*
(in-progress) form by compositing each predicted sub-segment
source-over — overlaps within the one stroke accumulate alpha and
read darker/uneven — then re-flattens to a single uniform alpha
layer on lift (the *dry* form). Text visible *through* the
translucent wet ink changes as the stroke re-renders each frame,
which reads as flicker. Both are the documented wet/dry behaviour
of `PKInkingTool` with `color.alpha < 1`; there is no public API
to render the wet stroke pre-flattened.

**Why accepted.** The only avoidance is forcing opaque ink (alpha
== 1) on those tools, which removes the feature the user asked
for. Same family as issue #5 (wet-ink shadow). Revisit only if a
future PencilKit exposes wet-compositing control.

---

## 11. Editor scroll: "slight ad-hoc lag, not butter" — PARTIALLY FIXED (big stalls gone; steady-state profiled)

**Symptom (2026-07-24).** Continuous-canvas scrolling is
acceptable but not perfectly smooth. Sibling of the library-scroll
item (#9).

**Profiled (Instruments "Animation Hitches", M4 iPad Pro, 74s
scroll).** Two distinct problems, both on the main thread:

  1. **~50 hangs, incl. 300–421 ms "Microhangs"** — root-caused to
     the **CloudKit duplicate sweep**. `scheduleDuplicateSweep()`
     fires 2 s after every `NSPersistentStoreRemoteChange`, and
     `StorageService.purgeDuplicateRows()` fetched EVERY row of five
     model types (no predicate — it can't know which ids are
     duplicated without materialising them), which on a large
     library materialised the whole `PageElement` table on the main
     actor (289 ms in the inverted call tree). On a synced device it
     landed mid-scroll. **FIXED:** the mid-session sweep now runs on
     a private background `ModelContext`
     (`purgeDuplicateRowsOffMain()`); only the overlay-refresh
     notifications stay on main. Launch still uses the main-context
     path (no UI up yet). Pinned by `StorageServiceTests`
     (`test_runDuplicatePurge_*`).

  2. **Steady 60/40 fps (16.7 / 25 ms frames on a 120 Hz panel)** —
     the remaining "not butter". Next main-thread costs in the same
     trace: `StorageService.fetchPages(in:)` (242 ms — whole-notebook
     page fetch with sort, called on the synchronous page-load path)
     and smaller per-page fetches (`fetchAudioElements` 59 ms,
     `fetchSubjects` 36 ms) plus live-canvas compositing.

**Next step.** `fetchPages(in:)` is the biggest remaining
main-thread item, but it returns `[Page]` used synchronously by
the page-host builder — making it async ripples widely, so it needs
its own focused pass (cache the sorted page list per notebook and
invalidate on page add/delete/reorder, rather than re-fetching+re-
sorting on every rebuild). The membership throttles from the prior
round are already in place; don't touch them without a fresh trace.

---

## Large text setting is ignored

Checked 2026-12-30 at the largest accessibility size: nothing breaks,
but the app uses fixed font sizes, so text does not grow.

## Nearby devices: text and new pages wait for iCloud

Same-account devices pair by themselves and live ink shows at once.
Typed text, moved items and new pages only send a "changed" hint; the
content comes through iCloud. After 5 failed tries a device is not
invited again until relaunch. Sending rows directly must not create a
second copy of a row that CloudKit also delivers.
