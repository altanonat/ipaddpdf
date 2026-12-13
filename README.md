# Prink — a fast Rust-powered PDF reader for iPad with Apple Pencil notes

Read PDFs, annotate them with Apple Pencil (or finger, if enabled), and
export a flattened PDF with your notes baked in. All ink processing runs in
a Rust core (`rust-core/`) optimised for latency; the Swift shell only does
what must be Apple-native (PDF rendering, gestures, file UI).

## Architecture

```
┌────────────────────────────── iPad app (.ipa) ──────────────────────────────┐
│ Swift shell (App/)                                                          │
│  • FastReaderScrollView — pages rendered by PDFKit into cached UIImages     │
│    at the current zoom bucket; only visible pages exist in memory           │
│  • InkCanvasView — one per page; streams coalesced touches to Rust,         │
│    previews predicted touches, draws committed strokes as shape layers      │
│  • PDFExporter — flattens ink into a new PDF (CoreGraphics)                 │
├────────────────────────────── C ABI (prink.h) ──────────────────────────────┤
│ Rust core (rust-core/)                                                      │
│  • SoA stroke storage (x/y/pressure/width/t in separate buffers)            │
│  • Chaikin smoothing + Ramer–Douglas–Peucker simplification on pen-up       │
│  • Pressure+velocity stroke widths                                          │
│  • Spatial hash grid for eraser / visible-stroke queries                    │
│  • Tombstone undo/redo (no point-array cloning), atomic binary sidecar      │
│  • Display→native PDF coordinate conversion for export (0/90/180/270°)      │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Why this is fast

* **Rendering** is PDFKit's Quartz engine (the same one apps like Books
  use), rasterised lazily per visible page at the settled zoom level,
  cached with a cost limit. Pinch-zoom scales cached images on the GPU —
  zero main-thread work during the gesture.
* **Ink path**: touches are committed to Rust in batches of
  `coalescedTouches`. Rust appends to preallocated SoA buffers and computes
  provisional widths (pressure × velocity) with a 3-point moving average.
  Predicted touches are smoothed in Rust and shown on a preview layer, but
  never stored. On pen-up, one Chaikin pass + RDP simplification shrinks the
  stroke (typically 5–20× fewer points) before it is sealed into history.
* **Eraser** uses a 128 pt spatial hash grid built at finalize time — it only
  distance-tests strokes near the eraser, never the whole document.
* **Undo/redo** flips tombstone flags; point buffers are never cloned.
* **Save** serialises under the Rust mutex (fast bulk `memcpy` of SoA
  channels), then writes atomically (temp file + fsync + rename) on a
  background queue, debounced 0.6 s after editing stops.
* Release profile: `opt-level=3`, fat LTO, single codegen unit.

## Features

* Open PDFs from Files (imported copies + notes persist in a small library)
* Continuous vertical reading, pinch zoom (0.4×–6×), fit-width
* **Apple Pencil drawing** with pressure- and tilt-sensitive variable
  widths. Pencil and finger are recognised simultaneously: the pencil
  writes in Pen mode while a finger scrolls — no mode switching needed
  (optional finger-drawing toggle swaps the finger's role to writing)
* Tools: Navigate / Pen (colour + width + opacity) / Eraser, undo, redo,
  clear page. Double-tap the pencil to toggle pen/eraser
* Pencil settings (colour, width, opacity, tool, finger toggle) are
  remembered across launches
* Autosaved notes per document (reopen a PDF and your ink is there)
* **Blank pages, OneNote-style**: start a notebook from an empty page or
  insert a blank page before/after the current page (page menu), with
  selectable styles — Blank, Ruled, Squared, Dotted, Cornell — in A4 or
  Letter. Delete the current page from the same menu. Page order and
  styles persist per document; ink is keyed by stable page IDs, so
  inserting/deleting pages never disturbs other pages' notes
* **Export PDF with notes**: flattened, self-contained PDF (original
  annotations repainted too, blank pages exported with their templates),
  shareable via the iOS share sheet

Known limits of this first version: no text selection/search, no two-page
land­scape mode, whole-page rendering (not tiled) capped at 4096 px per
page edge, and the export repaints pages rather than editing them in place
(so very large files export at CPU speed — still seconds, off-main-thread).

## Build & install on iPad

Prerequisite: **Xcode** (free from the Mac App Store; the iOS SDKs and the
signing tools ship only with it). Rust is also required
(`curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh`) — the
Xcode project builds the Rust static library automatically on every build.

1. Install Xcode, open it once to finish the first-run setup.
2. Open `PDFReader.xcodeproj` in this folder.
3. Select the **PDFReader** target → Signing & Capabilities:
   * **Free**: sign in with your Apple ID, choose your personal team.
     Run to your iPad over USB (trust the Mac on the iPad first).
     The install expires after **7 days** — just rebuild/re-run to refresh.
   * **Paid ($99/yr Apple Developer)**: same steps, but installs via
     TestFlight/App Store don't expire.
4. Pick your iPad as the run destination and press **Run (⌘R)**.
   The first build compiles Rust for `aarch64-apple-ios` (a few seconds),
   then the Swift app. On the iPad, if prompted, trust the developer
   profile under Settings → General → VPN & Device Management.
5. In the app: **Open PDF** → choose a file → switch to the **Pen** tool and
   draw. **⋯ → Export PDF with notes** shares the flattened PDF.

Simulator: choose an iPad simulator destination instead — the build script
automatically targets `aarch64-apple-ios-sim`. The simulator has no Apple
Pencil; drawing with the mouse works there (and with the finger-draw
toggle on a real iPad).

### No local Xcode: build in GitHub Actions, sideload the .ipa

`.github/workflows/build-ios.yml` builds everything (Rust library + app,
unsigned) on a hosted GitHub macOS runner and uploads
`PDFReader-unsigned-ipa` as a downloadable artifact. To use it:

1. Create an **empty** GitHub repository (no README/LICENSE on GitHub's
   side). Public repos get free macOS runner minutes; private repos
   consume paid minutes.
2. From this folder:

   ```sh
   git add -A
   git commit -m "Prink iPad PDF reader (Rust + Swift)"
   git remote add origin https://github.com/<you>/<repo>.git
   git push -u origin main
   ```

   (Set `git config user.name/user.email` first if git asks.)
3. In the repo's **Actions** tab, the push triggers
   *Build iPad IPA (unsigned)* — or press **Run workflow** manually.
   When it goes green, download the `PDFReader-unsigned-ipa` artifact,
   unzip it, and install the `.ipa`:
   * **AltStore** (free Apple ID): set up AltServer on a Mac/Windows PC on
     the same Wi-Fi once, install AltStore on the iPad, then add the
     `.ipa` from Files. Refresh before 7 days pass.
   * **Sideloadly** (free Apple ID): drag the `.ipa` in, sign in, install,
     trust the profile in Settings → General → VPN & Device Management.
4. With a paid Apple Developer account you can instead re-sign/re-upload
   the same build to TestFlight from the CI job (add signing secrets to
   the workflow) — no local Xcode either way.

### Command-line checks (no Xcode needed)

```sh
make test      # Rust unit/integration tests (host)
make clippy    # clippy, release
make ios-device / make ios-sim   # cross-build the Rust lib (needs Xcode SDKs to link an app)
```

Note on this Mac: both Homebrew and rustup Rust exist. The build scripts
pin the rustup toolchain's `rustc` explicitly, because a Homebrew cargo on
`PATH` cannot see rustup-installed iOS targets.

## Layout

| Path | What |
|---|---|
| `rust-core/` | Rust ink engine: `ink.rs` (model), `geometry.rs`, `storage.rs`, `ffi.rs` (`prink_*` C ABI), `include/prink.h`, `tests/` |
| `App/` | SwiftUI shell: reader scroll view, pencil canvas, exporter, bridge |
| `PDFReader.xcodeproj` | Xcode project (Rust lib built by a run-script phase) |
| `scripts/build-rust.sh` | Builds `libprink_core.a` for the active destination |
| `BundleLibraries/` | Built `libprink_core.a` (regenerated by the build) |

## Sidecar format

Notes are stored next to the imported PDF as `<name>.ink` (magic
`PRINK001`): per stroke — id, page, ARGB colour, base width, opacity,
start time, point count, bounds, then channel arrays. See
`rust-core/src/storage.rs`. Loading validates lengths and rejects corrupt
files instead of crashing.
