//! The ink document model.
//!
//! Design choices aimed at keeping the pen path allocation-free after warm-up:
//!
//! * **Structure-of-arrays points** — each stroke stores `x`, `y`, `pressure`,
//!   `width` and `t_ms` in separate contiguous `Vec<f32>`/`Vec<u32>` buffers,
//!   so smoothing/simplification streams through cache-friendly memory and the
//!   Swift side can copy a channel into a reused buffer with one `memcpy`.
//! * **Append-only stroke arena with tombstones** — undo/redo/erase never move
//!   or clone point arrays; they flip a `deleted` flag. Point buffers are only
//!   freed on save/load compaction.
//! * **Spatial hash grid** (128 pt cells) over stroke bounds for fast
//!   visible-page and eraser candidate queries — the eraser never scans the
//!   whole document.
//! * **Ids-only undo history** — cheap to record per stroke, no cloning.

use std::collections::{HashMap, HashSet};

use crate::geometry;

pub const MAX_POINTS_PER_STROKE: usize = 1_000_000;
pub const GRID_CELL: f32 = 128.0;

/// Point data for one stroke in structure-of-arrays layout.
#[derive(Clone, Default, Debug)]
pub struct StrokePoints {
    pub x: Vec<f32>,
    pub y: Vec<f32>,
    pub pressure: Vec<f32>,
    pub width: Vec<f32>,
    /// Milliseconds since the first sample of the stroke.
    pub t_ms: Vec<u32>,
}

impl StrokePoints {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn len(&self) -> usize {
        self.x.len()
    }
    pub fn is_empty(&self) -> bool {
        self.x.is_empty()
    }

    /// Minimum distance from point `p` to this stroke's polyline (segments
    /// between consecutive samples; a lone point is handled too).
    pub fn distance_to(&self, px: f32, py: f32) -> f32 {
        let n = self.len();
        if n == 0 {
            return f32::INFINITY;
        }
        if n == 1 {
            let dx = self.x[0] - px;
            let dy = self.y[0] - py;
            return (dx * dx + dy * dy).sqrt();
        }
        let mut best = f32::INFINITY;
        for i in 0..(n - 1) {
            let d = geometry::point_segment_distance(
                px, py, self.x[i], self.y[i], self.x[i + 1], self.y[i + 1],
            );
            if d < best {
                best = d;
                if best <= 0.0 {
                    break;
                }
            }
        }
        best
    }

    /// Minimum distance from line segment `(ax, ay)–(bx, by)` to this
    /// stroke's polyline.
    pub fn distance_to_segment(&self, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
        let n = self.len();
        if n == 0 {
            return f32::INFINITY;
        }
        if n == 1 {
            return geometry::point_segment_distance(self.x[0], self.y[0], ax, ay, bx, by);
        }
        let mut best = f32::INFINITY;
        for i in 0..(n - 1) {
            let d = geometry::segment_segment_distance(
                ax,
                ay,
                bx,
                by,
                self.x[i],
                self.y[i],
                self.x[i + 1],
                self.y[i + 1],
            );
            if d < best {
                best = d;
                if best <= 0.0 {
                    break;
                }
            }
        }
        best
    }

    /// Width of the stroke at sample `i`, used by the eraser tolerance.
    pub fn width_at(&self, i: usize) -> f32 {
        self.width.get(i).copied().unwrap_or(1.0)
    }
}

#[derive(Clone, Debug)]
pub struct Stroke {
    pub id: u64,
    pub page: u32,
    /// Packed 0xAARRGGBB.
    pub color_argb: u32,
    pub base_width: f32,
    /// 0.0..=1.0
    pub opacity: f32,
    pub start_time_ms: u64,
    pub points: StrokePoints,
    /// Centerline bounds expanded by half the maximum width.
    pub bounds: (f32, f32, f32, f32),
    /// Cached maximum sample width (eraser tolerance without rescanning).
    pub max_width: f32,
    /// Last smoothed writing velocity (pt/sec) during live input so samples
    /// with equal integer timestamps carry velocity forward instead of spiking
    /// to zero.
    pub(crate) last_velocity: f32,
    /// Tombstone flag: deleted strokes keep their slot (and id stability)
    /// until the next save/load compaction.
    pub deleted: bool,
}

impl Stroke {
    fn new(id: u64, page: u32, color_argb: u32, base_width: f32, opacity: f32, start_time_ms: u64) -> Self {
        Self {
            id,
            page,
            color_argb,
            base_width,
            opacity,
            start_time_ms,
            points: StrokePoints::new(),
            bounds: (f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY),
            max_width: 0.0,
            last_velocity: 0.0,
            deleted: false,
        }
    }

    fn expand_bounds(&mut self, x: f32, y: f32, half_width: f32) {
        let b = &mut self.bounds;
        if x - half_width < b.0 {
            b.0 = x - half_width;
        }
        if y - half_width < b.1 {
            b.1 = y - half_width;
        }
        if x + half_width > b.2 {
            b.2 = x + half_width;
        }
        if y + half_width > b.3 {
            b.3 = y + half_width;
        }
    }

    fn recompute_bounds(&mut self) {
        let mut minx = f32::INFINITY;
        let mut miny = f32::INFINITY;
        let mut maxx = f32::NEG_INFINITY;
        let mut maxy = f32::NEG_INFINITY;
        let mut max_width = 0.0f32;
        for i in 0..self.points.len() {
            let w = self.points.width_at(i);
            if w > max_width {
                max_width = w;
            }
            let hw = w * 0.5;
            let (x, y) = (self.points.x[i], self.points.y[i]);
            if x - hw < minx {
                minx = x - hw;
            }
            if y - hw < miny {
                miny = y - hw;
            }
            if x + hw > maxx {
                maxx = x + hw;
            }
            if y + hw > maxy {
                maxy = y + hw;
            }
        }
        self.bounds = (minx, miny, maxx, maxy);
        self.max_width = max_width;
    }
}

fn grid_cell(v: f32) -> i32 {
    (v / GRID_CELL).floor() as i32
}

#[derive(Clone, Debug)]
enum HistoryOp {
    /// Stroke with this id was added.
    Added(u64),
    /// Strokes with these ids were removed (erase / clear page).
    Removed(Vec<u64>),
}

#[derive(Debug, Default)]
pub struct InkDocument {
    arena: Vec<Stroke>,
    by_id: HashMap<u64, usize>,
    page_index: HashMap<u32, Vec<u64>>,
    grid: HashMap<(u32, i32, i32), Vec<u64>>,
    next_id: u64,
    undo_stack: Vec<HistoryOp>,
    redo_stack: Vec<HistoryOp>,
    version: u64,
}

impl InkDocument {
    pub fn new() -> Self {
        Self {
            next_id: 1,
            ..Self::default()
        }
    }

    pub fn version(&self) -> u64 {
        self.version
    }

    pub fn next_id(&self) -> u64 {
        self.next_id
    }

    pub(crate) fn bump_next_id(&mut self, min_next_id: u64) {
        if min_next_id > self.next_id {
            self.next_id = min_next_id;
        }
    }

    pub fn stroke_count(&self) -> usize {
        self.arena.iter().filter(|s| !s.deleted).count()
    }

    pub fn get(&self, id: u64) -> Option<&Stroke> {
        self.by_id.get(&id).map(|&i| &self.arena[i])
    }

    pub fn get_mut(&mut self, id: u64) -> Option<&mut Stroke> {
        let idx = *self.by_id.get(&id)?;
        Some(&mut self.arena[idx])
    }

    fn grid_insert(&mut self, s: &Stroke) {
        self.grid_insert_values(s.page, s.id, s.bounds);
    }

    fn grid_insert_values(&mut self, page: u32, id: u64, bounds: (f32, f32, f32, f32)) {
        if !bounds.0.is_finite() {
            return;
        }
        let (x0, y0, x1, y1) = bounds;
        let cx0 = grid_cell(x0);
        let cx1 = grid_cell(x1);
        let cy0 = grid_cell(y0);
        let cy1 = grid_cell(y1);
        // Guard against pathological bounds creating enormous cell ranges.
        if (cx1 - cx0).abs() > 512 || (cy1 - cy0).abs() > 512 {
            return;
        }
        for cx in cx0..=cx1 {
            for cy in cy0..=cy1 {
                self.grid.entry((page, cx, cy)).or_default().push(id);
            }
        }
    }

    fn insert(&mut self, s: Stroke) {
        let idx = self.arena.len();
        self.by_id.insert(s.id, idx);
        self.page_index.entry(s.page).or_default().push(s.id);
        self.grid_insert(&s);
        self.arena.push(s);
    }

    /// Begin a new (still live) stroke. It becomes visible to queries
    /// immediately; call [`finalize_stroke`](Self::finalize_stroke) on
    /// pen-up to simplify it and record it in the undo history, or
    /// [`cancel_stroke`](Self::cancel_stroke) to discard it.
    pub fn begin_stroke(
        &mut self,
        page: u32,
        color_argb: u32,
        base_width: f32,
        opacity: f32,
        start_time_ms: u64,
    ) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1).max(id + 1);
        let s = Stroke::new(
            id,
            page,
            color_argb,
            base_width.clamp(0.25, 72.0),
            opacity.clamp(0.0, 1.0),
            start_time_ms,
        );
        self.insert(s);
        id
    }

    /// Append coalesced touch samples to a live stroke. Non-finite samples
    /// are dropped; pressure is clamped to `0..=1`; timestamps are forced
    /// monotonic. Provisional widths are computed from pressure + velocity
    /// with a short moving average (recomputed exactly at finalize time).
    pub fn extend_stroke(
        &mut self,
        id: u64,
        xs: &[f32],
        ys: &[f32],
        pressures: &[f32],
        t_ms: &[u32],
    ) -> Option<usize> {
        let n = xs.len().min(ys.len()).min(pressures.len()).min(t_ms.len());
        let stroke = self.get_mut(id)?;
        if stroke.deleted {
            return Some(0);
        }
        let room = MAX_POINTS_PER_STROKE.saturating_sub(stroke.points.len());
        let take = n.min(room);

        // Capture last sample state before borrowing mutably for pushes.
        let mut last_x = stroke.points.x.last().copied();
        let mut last_y = stroke.points.y.last().copied();
        let mut last_t = stroke.points.t_ms.last().copied().unwrap_or(0);
        let mut last_w = stroke.points.width.last().copied().unwrap_or(stroke.base_width);
        let mut last_v = stroke.last_velocity;

        for i in 0..take {
            let (x, y) = (xs[i], ys[i]);
            if !x.is_finite() || !y.is_finite() {
                continue;
            }
            let p = if pressures[i].is_finite() {
                pressures[i].clamp(0.0, 1.0)
            } else {
                0.5
            };
            let p = if p <= 0.0 { 0.5 } else { p };
            let t = t_ms[i].max(last_t);
            let (w, next_v) = provisional_width(
                stroke.base_width,
                p,
                last_x,
                last_y,
                last_t,
                last_v,
                x,
                y,
                t,
            );
            // Light smoothing of provisional widths (final pass redoes this).
            let w = 0.6 * w + 0.4 * last_w;
            stroke.points.x.push(x);
            stroke.points.y.push(y);
            stroke.points.pressure.push(p);
            stroke.points.width.push(w);
            stroke.points.t_ms.push(t);
            stroke.expand_bounds(x, y, w * 0.5);
            if w > stroke.max_width {
                stroke.max_width = w;
            }
            last_x = Some(x);
            last_y = Some(y);
            last_t = t;
            last_w = w;
            last_v = next_v;
        }
        stroke.last_velocity = last_v;
        let total = stroke.points.len();
        self.version = self.version.wrapping_add(1);
        Some(total)
    }

    /// Update an already-committed sample of a live stroke when Apple Pencil
    /// delivers refined estimated properties (force, altitude, location).
    pub fn update_stroke_sample(
        &mut self,
        id: u64,
        index: usize,
        x: f32,
        y: f32,
        pressure: f32,
    ) -> bool {
        let Some(stroke) = self.get_mut(id) else {
            return false;
        };
        if stroke.deleted || index >= stroke.points.len() {
            return false;
        }
        if x.is_finite() && y.is_finite() {
            stroke.points.x[index] = x;
            stroke.points.y[index] = y;
        }
        if pressure.is_finite() && pressure > 0.0 {
            stroke.points.pressure[index] = pressure.clamp(0.0, 1.0);
        }
        true
    }

    /// Pen-up: corner-preserving smooth + arc-length resample, compute
    /// variable widths with arc-length tapering, width-aware RDP simplify at
    /// `epsilon` (in page points), recompute bounds, and record in undo
    /// history. Returns the final point count.
    pub fn finalize_stroke(&mut self, id: u64, epsilon: f32) -> Option<usize> {
        let eps = if epsilon.is_finite() && epsilon > 0.0 {
            epsilon.clamp(0.02, 8.0)
        } else {
            0.5
        };
        let stroke = self.get_mut(id)?;
        if stroke.deleted {
            return Some(0);
        }
        // Smooth dense handwritten strokes (>= 8 samples and >= 8 pt span)
        // with corner-preserving Gaussian blur so normal letters look silky
        // smooth without shrinking corners or loops. Tiny/sparse strokes
        // (dots, ticks, <8 samples) keep their exact points untouched.
        if stroke.points.len() >= 8 {
            let (mut minx, mut miny) = (f32::INFINITY, f32::INFINITY);
            let (mut maxx, mut maxy) = (f32::NEG_INFINITY, f32::NEG_INFINITY);
            for i in 0..stroke.points.len() {
                let (x, y) = (stroke.points.x[i], stroke.points.y[i]);
                if x < minx { minx = x; }
                if y < miny { miny = y; }
                if x > maxx { maxx = x; }
                if y > maxy { maxy = y; }
            }
            if maxx - minx >= 8.0 || maxy - miny >= 8.0 {
                smooth_points(&mut stroke.points);
            }
        }
        // Compute widths on the dense/uniformly-resampled points BEFORE RDP
        // simplification so binomial width smoothing and arc-length tapering
        // are independent of RDP point sparsity, and RDP can preserve
        // expressive pressure variations on straight strokes.
        recompute_widths(stroke);
        simplify_points(stroke, eps);
        stroke.recompute_bounds();
        let count = stroke.points.len();
        let (page, bounds) = (stroke.page, stroke.bounds);
        // Index into the spatial grid only now that bounds are final (a live
        // stroke's bounds grow with every sample).
        self.grid_insert_values(page, id, bounds);
        self.undo_stack.push(HistoryOp::Added(id));
        self.redo_stack.clear();
        self.version = self.version.wrapping_add(1);
        Some(count)
    }

    /// Discard a live stroke (touch cancelled). Not recorded in history.
    pub fn cancel_stroke(&mut self, id: u64) -> bool {
        if let Some(s) = self.get_mut(id) {
            s.deleted = true;
            self.version = self.version.wrapping_add(1);
            true
        } else {
            false
        }
    }

    /// Stroke ids on `page` that are currently visible, in drawing order.
    pub fn page_stroke_ids(&self, page: u32) -> Vec<u64> {
        match self.page_index.get(&page) {
            Some(ids) => ids
                .iter()
                .copied()
                .filter(|id| self.get(*id).map(|s| !s.deleted).unwrap_or(false))
                .collect(),
            None => Vec::new(),
        }
    }

    pub fn page_stroke_count(&self, page: u32) -> usize {
        self.page_stroke_ids(page).len()
    }

    /// Visible stroke ids in `rect` (page points). Uses the spatial grid;
    /// falls back to the page list if the rect is huge.
    pub fn visible_stroke_ids(&self, page: u32, rect: (f32, f32, f32, f32)) -> Vec<u64> {
        let (minx, miny, maxx, maxy) = rect;
        let cx0 = grid_cell(minx);
        let cx1 = grid_cell(maxx);
        let cy0 = grid_cell(miny);
        let cy1 = grid_cell(maxy);
        if (cx1 - cx0).abs() > 256 || (cy1 - cy0).abs() > 256 {
            return self
                .page_stroke_ids(page)
                .into_iter()
                .filter(|id| {
                    let s = self.get(*id).unwrap();
                    s.bounds.2 >= minx && s.bounds.0 <= maxx && s.bounds.3 >= miny && s.bounds.1 <= maxy
                })
                .collect();
        }
        let mut candidates: HashSet<u64> = HashSet::new();
        for cx in cx0..=cx1 {
            for cy in cy0..=cy1 {
                if let Some(ids) = self.grid.get(&(page, cx, cy)) {
                    candidates.extend(ids.iter().copied());
                }
            }
        }
        // Return in drawing (page) order for deterministic rendering, with
        // exact bounds check so cell neighbours outside `rect` are excluded.
        self.page_stroke_ids(page)
            .into_iter()
            .filter(|id| {
                if !candidates.contains(id) {
                    return false;
                }
                let s = self.get(*id).unwrap();
                s.bounds.2 >= minx && s.bounds.0 <= maxx && s.bounds.3 >= miny && s.bounds.1 <= maxy
            })
            .collect()
    }

    /// Erase every stroke on `page` passing within `radius` of `(x, y)`
    /// (plus half the local stroke width). Returns the removed ids.
    pub fn erase_at(&mut self, page: u32, x: f32, y: f32, radius: f32) -> Vec<u64> {
        self.erase_segment(page, x, y, x, y, radius, false)
    }

    /// Erase every stroke on `page` passing within `radius` (plus half stroke
    /// width) of the segment `(x0, y0)–(x1, y1)`. When `merge_undo` is true,
    /// newly erased strokes merge into the most recent `HistoryOp::Removed`
    /// entry so an entire eraser swipe undoes in one step.
    #[allow(clippy::too_many_arguments)]
    pub fn erase_segment(
        &mut self,
        page: u32,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        radius: f32,
        merge_undo: bool,
    ) -> Vec<u64> {
        if !x0.is_finite()
            || !y0.is_finite()
            || !x1.is_finite()
            || !y1.is_finite()
            || !radius.is_finite()
        {
            return Vec::new();
        }
        let r = radius.max(0.0);
        let min_x = x0.min(x1) - r - 8.0;
        let max_x = x0.max(x1) + r + 8.0;
        let min_y = y0.min(y1) - r - 8.0;
        let max_y = y0.max(y1) + r + 8.0;
        // Candidates from the grid cell(s) overlapped by the eraser sweep.
        let mut candidates: HashSet<u64> = HashSet::new();
        let cx0 = grid_cell(min_x);
        let cx1 = grid_cell(max_x);
        let cy0 = grid_cell(min_y);
        let cy1 = grid_cell(max_y);
        if (cx1 - cx0).abs() > 256 || (cy1 - cy0).abs() > 256 {
            candidates.extend(self.page_stroke_ids(page));
        } else {
            for cx in cx0..=cx1 {
                for cy in cy0..=cy1 {
                    if let Some(ids) = self.grid.get(&(page, cx, cy)) {
                        candidates.extend(ids.iter().copied());
                    }
                }
            }
        }
        if candidates.is_empty() {
            candidates.extend(self.page_stroke_ids(page));
        }
        let is_point = (x1 - x0).abs() < 1e-4 && (y1 - y0).abs() < 1e-4;
        let mut removed: Vec<u64> = Vec::new();
        for id in candidates {
            if let Some(s) = self.get(id) {
                if s.deleted || s.page != page {
                    continue;
                }
                let hw = s.max_width * 0.5;
                let tol = r + hw;
                // Quick bounding-box reject before segment distance test.
                if s.bounds.2 + tol < x0.min(x1)
                    || s.bounds.0 - tol > x0.max(x1)
                    || s.bounds.3 + tol < y0.min(y1)
                    || s.bounds.1 - tol > y0.max(y1)
                {
                    continue;
                }
                let d = if is_point {
                    s.points.distance_to(x0, y0)
                } else {
                    s.points.distance_to_segment(x0, y0, x1, y1)
                };
                if d <= tol {
                    removed.push(id);
                }
            }
        }
        if removed.is_empty() {
            return removed;
        }
        removed.sort_unstable();
        removed.dedup();
        for &id in &removed {
            if let Some(s) = self.get_mut(id) {
                s.deleted = true;
            }
        }
        if merge_undo {
            if let Some(HistoryOp::Removed(existing)) = self.undo_stack.last_mut() {
                existing.extend_from_slice(&removed);
            } else {
                self.undo_stack.push(HistoryOp::Removed(removed.clone()));
            }
        } else {
            self.undo_stack.push(HistoryOp::Removed(removed.clone()));
        }
        self.redo_stack.clear();
        self.version = self.version.wrapping_add(1);
        removed
    }

    /// Remove all strokes on `page`. Returns how many were removed.
    pub fn clear_page(&mut self, page: u32) -> usize {
        let ids = self.page_stroke_ids(page);
        if ids.is_empty() {
            return 0;
        }
        for &id in &ids {
            if let Some(s) = self.get_mut(id) {
                s.deleted = true;
            }
        }
        let n = ids.len();
        self.undo_stack.push(HistoryOp::Removed(ids));
        self.redo_stack.clear();
        self.version = self.version.wrapping_add(1);
        n
    }

    /// Undo the last operation. Returns an affected stroke id, if any.
    pub fn undo(&mut self) -> Option<u64> {
        let op = self.undo_stack.pop()?;
        let (affected, redo_op) = match &op {
            HistoryOp::Added(id) => {
                if let Some(s) = self.get_mut(*id) {
                    s.deleted = true;
                }
                (*id, HistoryOp::Added(*id))
            }
            HistoryOp::Removed(ids) => {
                let mut first = 0u64;
                for &id in ids {
                    if first == 0 {
                        first = id;
                    }
                    if let Some(s) = self.get_mut(id) {
                        s.deleted = false;
                    }
                }
                (first, HistoryOp::Removed(ids.clone()))
            }
        };
        self.redo_stack.push(redo_op);
        self.version = self.version.wrapping_add(1);
        Some(affected)
    }

    /// Redo the last undone operation. Returns an affected stroke id, if any.
    pub fn redo(&mut self) -> Option<u64> {
        let op = self.redo_stack.pop()?;
        let (affected, undo_op) = match &op {
            HistoryOp::Added(id) => {
                if let Some(s) = self.get_mut(*id) {
                    s.deleted = false;
                }
                (*id, HistoryOp::Added(*id))
            }
            HistoryOp::Removed(ids) => {
                let mut first = 0u64;
                for &id in ids {
                    if first == 0 {
                        first = id;
                    }
                    if let Some(s) = self.get_mut(id) {
                        s.deleted = true;
                    }
                }
                (first, HistoryOp::Removed(ids.clone()))
            }
        };
        self.undo_stack.push(undo_op);
        self.version = self.version.wrapping_add(1);
        Some(affected)
    }

    pub fn can_undo(&self) -> bool {
        !self.undo_stack.is_empty()
    }

    pub fn can_redo(&self) -> bool {
        !self.redo_stack.is_empty()
    }

    /// Insert a fully-formed stroke (used by storage loading). Keeps history
    /// empty and advances `next_id` past it.
    pub fn insert_loaded(&mut self, s: Stroke) {
        let id = s.id;
        if id >= self.next_id {
            self.next_id = id.saturating_add(1);
        }
        self.insert(s);
    }

    /// Iterate visible strokes (save path).
    pub fn visible_strokes(&self) -> impl Iterator<Item = &Stroke> {
        self.arena.iter().filter(|s| !s.deleted)
    }

    /// Drop tombstone slots and rebuild every index. Called after load so
    /// the arena holds only live strokes.
    pub fn compact(&mut self) {
        self.arena.retain(|s| !s.deleted);
        self.by_id.clear();
        self.page_index.clear();
        self.grid.clear();
        let strokes: Vec<Stroke> = std::mem::take(&mut self.arena);
        for s in strokes {
            let idx = self.arena.len();
            self.by_id.insert(s.id, idx);
            self.page_index.entry(s.page).or_default().push(s.id);
            self.grid_insert(&s);
            self.arena.push(s);
        }
        self.undo_stack.clear();
        self.redo_stack.clear();
    }
}

#[allow(clippy::too_many_arguments)]
fn provisional_width(
    base: f32,
    pressure: f32,
    last_x: Option<f32>,
    last_y: Option<f32>,
    last_t: u32,
    last_velocity: f32,
    x: f32,
    y: f32,
    t: u32,
) -> (f32, f32) {
    let velocity = match (last_x, last_y) {
        (Some(lx), Some(ly)) => {
            let dt = t.saturating_sub(last_t) as f32 / 1000.0;
            if dt > 0.0005 {
                let dx = x - lx;
                let dy = y - ly;
                let raw = (dx * dx + dy * dy).sqrt() / dt;
                // Smooth velocity so 240 Hz timing quantization doesn't jitter width.
                if last_velocity > 0.0 {
                    0.45 * raw + 0.55 * last_velocity
                } else {
                    raw
                }
            } else {
                // Carry forward previous velocity instead of dropping to 0.0
                // when two samples quantize to the same millisecond.
                last_velocity
            }
        }
        _ => 0.0,
    };
    (width_from_pressure_velocity(base, pressure, velocity), velocity)
}

fn width_from_pressure_velocity(base: f32, pressure: f32, velocity_pt_per_sec: f32) -> f32 {
    // Fast movement thins the line (brush-like), slow movement fattens it.
    let speed_factor = 0.45 + 0.55 / (1.0 + velocity_pt_per_sec / 700.0);
    // Perceptual pressure curve: Pencil force is small for light touches,
    // so boost the low end (p^0.7) and keep a higher floor — light strokes
    // stay clearly visible instead of nearly disappearing.
    let p = pressure.clamp(0.0, 1.0);
    let pressure_factor = 0.35 + 0.85 * p.powf(0.7);
    (base * pressure_factor * speed_factor).clamp(base * 0.2, base * 1.7).max(0.35)
}

/// Corner-preserving smoothing, the way production ink engines (OneNote
/// et al.) treat a finished stroke:
///
/// 1. Gaussian (binomial) blur over x/y/pressure in the sample domain —
///    zero-phase, so no lag/shrinkage of the whole shape.
/// 2. Blend back toward the original point at sharp corners, where blur
///    would visibly round intent (letter corners, box corners).
/// 3. Resample by arc length so simplification/width behaviour is
///    uniform along the stroke regardless of writing speed.
///
/// Chaikin corner-cutting was replaced: it systematically shrinks every
/// corner and loop by construction.
fn smooth_points(pts: &mut StrokePoints) {
    // Blur in the sample (time) domain first — that is where sensor
    // jitter lives, and samples arrive at a roughly uniform rate.
    // (Resampling by arc length *before* blurring aliases jitter peaks.)
    let orig = pts.clone();
    let n = orig.len();
    if n < 3 {
        pts.width.clear();
        pts.width.resize(n, 0.0);
        return;
    }
    let smooth_x = binomial_blur(&orig.x);
    let smooth_y = binomial_blur(&orig.y);
    let smooth_p = binomial_blur(&orig.pressure);
    let mut smoothed = orig.clone();
    for i in 0..n {
        // Turn angle at point i (0 = straight, π = reversal), measured on
        // the *blurred* path: on raw points, jitter spikes look exactly
        // like corners and would be preserved by mistake.
        let corner = if i == 0 || i + 1 == n {
            0.0
        } else {
            let ax = smooth_x[i] - smooth_x[i - 1];
            let ay = smooth_y[i] - smooth_y[i - 1];
            let bx = smooth_x[i + 1] - smooth_x[i];
            let by = smooth_y[i + 1] - smooth_y[i];
            let la = (ax * ax + ay * ay).sqrt();
            let lb = (bx * bx + by * by).sqrt();
            if la < 1e-6 || lb < 1e-6 {
                0.0
            } else {
                let cos = ((ax * bx + ay * by) / (la * lb)).clamp(-1.0, 1.0);
                let angle = cos.acos(); // 0 straight → π hairpin
                ((angle - 0.6) / (1.57 - 0.6)).clamp(0.0, 1.0)
            }
        };
        // Keep up to 75% of the original at a sharp corner.
        let keep = corner * 0.75;
        smoothed.x[i] = orig.x[i] * keep + smooth_x[i] * (1.0 - keep);
        smoothed.y[i] = orig.y[i] * keep + smooth_y[i] * (1.0 - keep);
        smoothed.pressure[i] = orig.pressure[i] * keep + smooth_p[i] * (1.0 - keep);
    }
    // Endpoints are intent: restore exactly.
    smoothed.x[0] = orig.x[0];
    smoothed.y[0] = orig.y[0];
    smoothed.x[n - 1] = orig.x[n - 1];
    smoothed.y[n - 1] = orig.y[n - 1];
    // Finally resample by arc length for uniform spacing downstream
    // (simplification and width computation behave speed-independently).
    *pts = resample_points(&smoothed);
}

/// Resample a stroke at uniform arc-length spacing (interpolating every
/// channel). Spacing is clamped to 0.8–4 pt and the output is capped at
/// ~2× the input count so very fast strokes don't explode in size.
fn resample_points(pts: &StrokePoints) -> StrokePoints {
    let n = pts.len();
    if n < 2 {
        return pts.clone();
    }
    let mut cum = vec![0.0f32; n];
    for i in 1..n {
        let dx = pts.x[i] - pts.x[i - 1];
        let dy = pts.y[i] - pts.y[i - 1];
        cum[i] = cum[i - 1] + (dx * dx + dy * dy).sqrt();
    }
    let total = cum[n - 1];
    if total <= 1e-6 {
        return pts.clone();
    }
    let avg = total / (n - 1) as f32;
    let mut ds = avg.clamp(0.6, 3.0);
    let max_count = (2 * n).max(16) as f32;
    if total / ds > max_count {
        ds = total / max_count;
    }
    let mut positions: Vec<f32> = Vec::new();
    let mut d = 0.0f32;
    while d < total {
        positions.push(d);
        d += ds;
    }
    positions.push(total);

    let mut out = StrokePoints::new();
    out.x.reserve(positions.len());
    out.y.reserve(positions.len());
    out.pressure.reserve(positions.len());
    out.t_ms.reserve(positions.len());
    let mut seg = 0usize;
    for pos in positions {
        while seg + 1 < n && cum[seg + 1] < pos {
            seg += 1;
        }
        if seg + 1 >= n {
            out.x.push(pts.x[n - 1]);
            out.y.push(pts.y[n - 1]);
            out.pressure.push(pts.pressure[n - 1]);
            out.t_ms.push(pts.t_ms[n - 1]);
            continue;
        }
        let seg_len = cum[seg + 1] - cum[seg];
        let t = if seg_len > 1e-9 { (pos - cum[seg]) / seg_len } else { 0.0 };
        let lerp = |a: f32, b: f32| a + (b - a) * t;
        out.x.push(lerp(pts.x[seg], pts.x[seg + 1]));
        out.y.push(lerp(pts.y[seg], pts.y[seg + 1]));
        out.pressure.push(lerp(pts.pressure[seg], pts.pressure[seg + 1]));
        let t_ms = lerp(pts.t_ms[seg] as f32, pts.t_ms[seg + 1] as f32);
        out.t_ms.push(t_ms.max(0.0) as u32);
    }
    out.width.resize(out.len(), 0.0);
    out
}

/// One binomial-kernel blur pass ([1,4,6,4,1]/16, edge-clamped).
fn binomial_blur(values: &[f32]) -> Vec<f32> {
    let n = values.len();
    if n < 3 {
        return values.to_vec();
    }
    const K: [f32; 5] = [1.0, 4.0, 6.0, 4.0, 1.0];
    let mut out = vec![0.0f32; n];
    for (i, out_i) in out.iter_mut().enumerate() {
        let mut acc = 0.0f32;
        for (j, w) in K.iter().enumerate() {
            let idx = (i as i32 + j as i32 - 2).clamp(0, n as i32 - 1) as usize;
            acc += values[idx] * w;
        }
        *out_i = acc / 16.0;
    }
    out
}

fn simplify_points(stroke: &mut Stroke, epsilon: f32) {
    let pts = &stroke.points;
    let n = pts.len();
    if n <= 3 {
        return;
    }
    let width_eps = (stroke.base_width * 0.12).max(0.25);
    let keep = geometry::simplify_rdp_with_width(&pts.x, &pts.y, &pts.width, epsilon, width_eps);
    if keep.len() >= n {
        return;
    }
    let take = |v: &[f32]| -> Vec<f32> { keep.iter().map(|&i| v[i]).collect() };
    let old_t = &pts.t_ms;
    let new_t: Vec<u32> = keep.iter().map(|&i| old_t[i]).collect();
    let mut np = StrokePoints::new();
    np.x = take(&pts.x);
    np.y = take(&pts.y);
    np.pressure = take(&pts.pressure);
    np.width = keep.iter().map(|&i| pts.width.get(i).copied().unwrap_or(0.0)).collect();
    np.t_ms = new_t;
    stroke.points = np;
}

fn recompute_widths(stroke: &mut Stroke) {
    let n = stroke.points.len();
    if n == 0 {
        return;
    }
    let base = stroke.base_width;
    // Cumulative arc length (used both for velocity and arc-length tapering).
    let mut cum = vec![0.0f32; n];
    for i in 1..n {
        let dx = stroke.points.x[i] - stroke.points.x[i - 1];
        let dy = stroke.points.y[i] - stroke.points.y[i - 1];
        cum[i] = cum[i - 1] + (dx * dx + dy * dy).sqrt();
    }
    let total_len = cum[n - 1];

    // Compute local velocities, carrying forward previous velocity whenever
    // adjacent samples truncate to the same millisecond so fast strokes never
    // bulge periodically at 240 Hz.
    let mut velocities = vec![0.0f32; n];
    let mut last_v = 0.0f32;
    for i in 1..n {
        let dt = stroke.points.t_ms[i].saturating_sub(stroke.points.t_ms[i - 1]) as f32 / 1000.0;
        let v = if dt > 0.0005 {
            let ds = cum[i] - cum[i - 1];
            ds / dt
        } else {
            last_v
        };
        velocities[i] = v;
        last_v = v;
    }
    if n > 1 {
        velocities[0] = velocities[1];
    }
    if n >= 3 {
        let src = velocities.clone();
        for i in 0..n {
            let lo = i.saturating_sub(1);
            let hi = (i + 1).min(n - 1);
            velocities[i] = (src[lo] + 2.0 * src[i] + src[hi]) / 4.0;
        }
    }

    let mut widths: Vec<f32> = Vec::with_capacity(n);
    for (p, v) in stroke.points.pressure.iter().zip(velocities.iter()) {
        widths.push(width_from_pressure_velocity(base, *p, *v));
    }
    // Two binomial [1,2,1] passes for a smooth width profile (pressure
    // samples are noisy at 240 Hz; box averaging leaves visible steps).
    if n >= 3 {
        for _ in 0..2 {
            let src = widths.clone();
            for i in 0..n {
                let lo = i.saturating_sub(1);
                let hi = (i + 1).min(n - 1);
                widths[i] = (src[lo] + 2.0 * src[i] + src[hi]) / 4.0;
            }
        }
    }
    // Tapered ends by ARC LENGTH (pen-down / pen-up brush feel), independent
    // of sample density or downstream simplification.
    if n > 4 && total_len > base * 2.0 {
        let taper_len = (total_len * 0.12).clamp(2.0, (base * 2.5).max(6.0));
        for (i, w) in widths.iter_mut().enumerate() {
            let edge_dist = cum[i].min(total_len - cum[i]);
            let u = (edge_dist / taper_len).clamp(0.0, 1.0);
            // Smoothstep ramp from 0.50 at tip to 1.00 inside stroke.
            let smooth_u = u * u * (3.0 - 2.0 * u);
            let ramp = 0.50 + 0.50 * smooth_u;
            *w *= ramp;
        }
    }
    stroke.points.width = widths;
}

/// Stateless smoothing + simplification for *predicted* samples: lets the UI
/// preview the final-quality stroke shape for the predicted tail without
/// committing anything to the document.
pub fn smooth_preview(xs: &[f32], ys: &[f32], epsilon: f32) -> (Vec<f32>, Vec<f32>) {
    let n = xs.len().min(ys.len());
    if n < 3 {
        return (xs[..n].to_vec(), ys[..n].to_vec());
    }
    let mut sx = geometry::chaikin_values(&xs[..n]);
    let mut sy = geometry::chaikin_values(&ys[..n]);
    let keep = geometry::simplify_rdp(&sx, &sy, epsilon.max(0.02));
    if keep.len() < sx.len() {
        sx = keep.iter().map(|&i| sx[i]).collect();
        sy = keep.iter().map(|&i| sy[i]).collect();
    }
    (sx, sy)
}
