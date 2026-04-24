# tmux -CC Integration — M5: Sizing and Crosshatch

**Goal:** Honor the multi-client sizing story — when multiple Ghostty clients attach to the same tmux session at different sizes, the focused client's size wins and other clients show crosshatch fill in the "out-of-bounds" region where tmux didn't draw.

**Architecture:** On attach, Session issues `set-option -t <session> window-size latest` so tmux picks the last-active client's size. PaneSurface's Tmux backend implements `resize`: it computes natural cell dims from the renderer's size and sends `refresh-client -C <cols>x<rows>` through Session.sendToController. Session keeps per-pane "authoritative size" map updated from `%layout-change` events (layout string encodes each pane's w×h). Renderer, when drawing a tmux-backed Surface, draws the Terminal grid only up to the authoritative size and fills the rest with a crosshatch pattern.

For M5 simplicity: focus claim is driven by **window-focus-gain** (Surface already has this event), NOT click-in-pane (which requires a deeper hook). The spec's "click-in-pane" is a future refinement.

---

## Task 1: Session issues `set-option window-size latest` on attach

**File:** `src/terminal/tmux/session.zig`

- Add `sendCommand(fmt, args)` helper that formats a single tmux command string (no `send-keys` wrapping; this is a control-protocol command) and forwards to `sendToController`.
- After session pointer is handed back (hard to hook — simpler: on first call to `onWindows`, if not already done, send the `set-option` command and flip a `configured: bool` flag).
- Commit.

## Task 2: Per-pane authoritative size tracking

**File:** `src/terminal/tmux/session.zig`

- Add `pane_sizes: AutoHashMapUnmanaged(u32, struct { cols: u32, rows: u32 })`.
- `updatePaneSize(pane_id, cols, rows)` setter — called from Viewer on `%layout-change`.
- Currently Viewer already parses layout for panes (has x/y/w/h per Pane). Extend M3b's `collectPaneIds` walker to also update `pane_sizes` from the Pane node.
- Renderer will later read this map via a new Session getter.
- Commit.

## Task 3: Tmux backend `resize` sends `refresh-client -C`

**File:** `src/termio/backend/Tmux.zig`

- `resize` method currently no-op. Implement: compute cols/rows from `grid_size` (renderer.GridSize has `columns` and `rows`), format `refresh-client -C <cols>x<rows>\n`, call `self.session.sendCommand(...)`.
- Only send if this backend is the focus claimant (M5 stub: assume always-claim for first pass — debounce later).
- Commit.

## Task 4: Crosshatch renderer primitive

**Files:** `src/renderer/*` (whichever renderer backend — probably Metal on macOS, OpenGL on GTK, and the shared code in renderer/).

- Add method `drawCrosshatch(rect: {x,y,w,h}, color)` that fills the cell-grid region with a diagonal-line pattern.
- Called from the main Surface render path when `tmux_pane` is set and the pane's authoritative size is less than the natural size.
- Simplest implementation: emit crosshatch as a special cell contents (e.g. `╳` U+2573 Box Drawing Light Diagonal Cross) in each cell of the out-of-bounds region.
- Commit.

## Task 5: Wire Surface to compute + render crosshatch

**File:** `src/Surface.zig`

- If `self.tmux_pane != null`: look up `self.tmux_pane.?.session.getPaneAuthoritativeSize(self.tmux_pane.?.pane_id)`.
- If it returns a size smaller than the Surface's renderer grid, pass the out-of-bounds rect to the renderer's crosshatch primitive during the draw cycle.
- Commit.

## Task 6: Milestone wrap-up
