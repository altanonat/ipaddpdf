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

/// Ramer–Douglas–Peucker simplification that also preserves points where
/// stroke width deviates significantly from linear interpolation along the
/// simplified segment (so straight pressure-modulated strokes keep their
/// thickness profile).
pub fn simplify_rdp_with_width(
    xs: &[f32],
    ys: &[f32],
    widths: &[f32],
    epsilon: f32,
    width_epsilon: f32,
) -> Vec<usize> {
    let n = xs.len().min(ys.len()).min(widths.len());
    if n <= 2 || epsilon <= 0.0 {
        return (0..n).collect();
    }
    let w_eps = width_epsilon.max(0.05);
    let mut keep = vec![false; n];
    keep[0] = true;
    keep[n - 1] = true;

    let mut stack: Vec<(usize, usize)> = vec![(0, n - 1)];
    while let Some((first, last)) = stack.pop() {
        if last <= first + 1 {
            continue;
        }
        let (x1, y1, w1) = (xs[first], ys[first], widths[first]);
        let (x2, y2, w2) = (xs[last], ys[last], widths[last]);
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len_sq = dx * dx + dy * dy;
        let len = len_sq.sqrt();
        let span = (last - first) as f32;

        let mut max_ratio = -1.0f32;
        let mut max_idx = first;
        for i in (first + 1)..last {
            let geom_d = if len_sq > 0.0 {
                ((ys[i] - y1) * dx - (xs[i] - x1) * dy).abs() / len
            } else {
                let px = xs[i] - x1;
                let py = ys[i] - y1;
                (px * px + py * py).sqrt()
            };
            let t = if len_sq > 0.0 {
                (((xs[i] - x1) * dx + (ys[i] - y1) * dy) / len_sq).clamp(0.0, 1.0)
            } else {
                (i - first) as f32 / span
            };
            let expected_w = w1 + (w2 - w1) * t;
            let width_d = (widths[i] - expected_w).abs();
            let ratio = (geom_d / epsilon).max(width_d / w_eps);
            if ratio > max_ratio {
                max_ratio = ratio;
                max_idx = i;
            }
        }
        if max_ratio > 1.0 {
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

/// Minimum distance between two closed line segments `a–b` and `c–d`.
#[allow(clippy::too_many_arguments)]
pub fn segment_segment_distance(
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
    cx: f32,
    cy: f32,
    dx: f32,
    dy: f32,
) -> f32 {
    // Check for proper or endpoint intersection first.
    let cross = |ox: f32, oy: f32, px: f32, py: f32, qx: f32, qy: f32| -> f32 {
        (px - ox) * (qy - oy) - (py - oy) * (qx - ox)
    };
    let d1 = cross(ax, ay, bx, by, cx, cy);
    let d2 = cross(ax, ay, bx, by, dx, dy);
    let d3 = cross(cx, cy, dx, dy, ax, ay);
    let d4 = cross(cx, cy, dx, dy, bx, by);
    if ((d1 > 0.0 && d2 < 0.0) || (d1 < 0.0 && d2 > 0.0))
        && ((d3 > 0.0 && d4 < 0.0) || (d3 < 0.0 && d4 > 0.0))
    {
        return 0.0;
    }
    let a_cd = point_segment_distance(ax, ay, cx, cy, dx, dy);
    let b_cd = point_segment_distance(bx, by, cx, cy, dx, dy);
    let c_ab = point_segment_distance(cx, cy, ax, ay, bx, by);
    let d_ab = point_segment_distance(dx, dy, ax, ay, bx, by);
    a_cd.min(b_cd).min(c_ab).min(d_ab)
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
