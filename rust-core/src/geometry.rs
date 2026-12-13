//! Geometry helpers for the ink hot path: de-duplication, corner-cutting
//! smoothing and Ramer–Douglas–Peucker simplification.
//!
//! Everything here is allocation-light, iterative (no recursion on long
//! strokes) and operates on flat `f32` slices so it stays cache friendly.

/// Keep only points that are at least `min_dist` away from the last kept
/// point. Returns the kept indices. The first and last points are always kept
/// (unless the input is empty).
pub fn dedupe_indices(xs: &[f32], ys: &[f32], min_dist: f32) -> Vec<usize> {
    let n = xs.len().min(ys.len());
    if n == 0 {
        return Vec::new();
    }
    if n <= 2 || min_dist <= 0.0 {
        return (0..n).collect();
    }
    let min_sq = min_dist * min_dist;
    let mut out: Vec<usize> = Vec::with_capacity(n);
    out.push(0);
    let mut last = 0usize;
    for i in 1..n {
        let dx = xs[i] - xs[last];
        let dy = ys[i] - ys[last];
        if dx * dx + dy * dy >= min_sq {
            out.push(i);
            last = i;
        }
    }
    if *out.last().unwrap() != n - 1 {
        out.push(n - 1);
    }
    out
}

/// One Chaikin corner-cutting pass over a 1-D channel. Endpoints are preserved
/// exactly, which keeps letterforms and stroke terminals stable while still
/// removing high-frequency jitter.
pub fn chaikin_values(values: &[f32]) -> Vec<f32> {
    let n = values.len();
    if n < 3 {
        return values.to_vec();
    }
    let mut out: Vec<f32> = Vec::with_capacity(2 * n);
    out.push(values[0]);
    for w in values.windows(2) {
        let (a, b) = (w[0], w[1]);
        out.push(0.75 * a + 0.25 * b);
        out.push(0.25 * a + 0.75 * b);
    }
    out.push(values[n - 1]);
    out
}

/// Ramer–Douglas–Peucker simplification. Returns the kept indices in order.
///
/// Iterative (explicit stack) so arbitrarily long strokes cannot overflow the
/// call stack. Runs in O(n log n) average time.
pub fn simplify_rdp(xs: &[f32], ys: &[f32], epsilon: f32) -> Vec<usize> {
    let n = xs.len().min(ys.len());
    if n <= 2 || epsilon <= 0.0 {
        return (0..n).collect();
    }
    let mut keep = vec![false; n];
    keep[0] = true;
    keep[n - 1] = true;

    let mut stack: Vec<(usize, usize)> = vec![(0, n - 1)];
    while let Some((first, last)) = stack.pop() {
        if last <= first + 1 {
            continue;
        }
        let (x1, y1) = (xs[first], ys[first]);
        let (x2, y2) = (xs[last], ys[last]);
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len_sq = dx * dx + dy * dy;

        let mut max_dist = -1.0f32;
        let mut max_idx = first;
        for i in (first + 1)..last {
            let d = if len_sq > 0.0 {
                // Perpendicular distance to the segment line.
                ((ys[i] - y1) * dx - (xs[i] - x1) * dy).abs() / len_sq.sqrt()
            } else {
                let px = xs[i] - x1;
                let py = ys[i] - y1;
                (px * px + py * py).sqrt()
            };
            if d > max_dist {
                max_dist = d;
                max_idx = i;
            }
        }
        if max_dist > epsilon {
            keep[max_idx] = true;
            stack.push((first, max_idx));
            stack.push((max_idx, last));
        }
    }
    (0..n).filter(|&i| keep[i]).collect()
}

/// Perpendicular distance from point `p` to segment `a–b`.
pub fn point_segment_distance(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let dx = bx - ax;
    let dy = by - ay;
    let len_sq = dx * dx + dy * dy;
    if len_sq <= 0.0 {
        let ex = px - ax;
        let ey = py - ay;
        return (ex * ex + ey * ey).sqrt();
    }
    let t = (((px - ax) * dx + (py - ay) * dy) / len_sq).clamp(0.0, 1.0);
    let cx = ax + t * dx;
    let cy = ay + t * dy;
    let ex = px - cx;
    let ey = py - cy;
    (ex * ex + ey * ey).sqrt()
}

/// Convert strokes drawn in *display* coordinates (origin at the top-left of
/// the displayed page, y pointing down, after the page's display rotation has
/// been applied) into native PDF user-space coordinates (origin at the
/// bottom-left of the un-rotated MediaBox) so they can be painted into a
/// `CGContext` with an identity transform during export.
///
/// `page_w`/`page_h` are the **native** (un-rotated) box dimensions;
/// `rotation_deg` is the clockwise display rotation (0/90/180/270).
pub fn display_to_pdf_points(xs: &mut [f32], ys: &mut [f32], page_w: f32, page_h: f32, rotation_deg: i32) {
    let n = xs.len().min(ys.len());
    let rot = rotation_deg.rem_euclid(360);
    for i in 0..n {
        let (x, y) = (xs[i], ys[i]);
        let (nx, ny) = match rot {
            90 => (page_w - y, x),
            180 => (page_w - x, page_h - y),
            270 => (y, page_h - x),
            _ => (x, page_h - y),
        };
        xs[i] = nx;
        ys[i] = ny;
    }
}
