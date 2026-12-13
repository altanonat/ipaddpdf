use prink_core::ffi::*;
use prink_core::geometry;
use prink_core::ink::InkDocument;
use std::ffi::CString;
use std::path::PathBuf;

fn temp_path(name: &str) -> PathBuf {
    let mut p = std::env::temp_dir();
    p.push(format!("prink-test-{}-{name}.ink", std::process::id()));
    p
}

#[test]
fn chaikin_preserves_endpoints_and_grows() {
    let v = vec![0.0f32, 10.0, 10.0, 20.0];
    let out = geometry::chaikin_values(&v);
    assert_eq!(out.first(), Some(&0.0));
    assert_eq!(out.last(), Some(&20.0));
    assert_eq!(out.len(), 2 * v.len());
}

#[test]
fn simplify_collinear_collapses() {
    let xs: Vec<f32> = (0..100).map(|i| i as f32).collect();
    let ys: Vec<f32> = (0..100).map(|i| i as f32 * 2.0).collect();
    let keep = geometry::simplify_rdp(&xs, &ys, 0.5);
    assert!(keep.len() <= 2, "collinear kept {}", keep.len());
    // A spike much larger than epsilon must survive.
    let mut ys2 = ys.clone();
    ys2[50] += 10.0;
    let keep2 = geometry::simplify_rdp(&xs, &ys2, 0.5);
    assert!(keep2.contains(&50));
    assert!(keep2.len() < 100);
}

#[test]
fn stroke_lifecycle_simplify_and_widths() {
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF112233, 3.0, 1.0, 0);
    // 200 near-collinear samples, 5 ms apart.
    let xs: Vec<f32> = (0..200).map(|i| i as f32 * 2.0).collect();
    let ys: Vec<f32> = (0..200).map(|i| (i as f32 * 0.1).sin()).collect();
    let ps: Vec<f32> = vec![0.8; 200];
    let ts: Vec<u32> = (0..200).map(|i| i as u32 * 5).collect();
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    let n = doc.finalize_stroke(id, 0.5).unwrap();
    assert!(n < 200, "expected simplification, got {n}");
    let s = doc.get(id).unwrap();
    assert_eq!(s.points.width.len(), s.points.len());
    assert!(s.points.width.iter().all(|w| *w > 0.0 && w.is_finite()));
    assert!(s.bounds.0 <= s.bounds.2 && s.bounds.1 <= s.bounds.3);
    assert_eq!(doc.page_stroke_count(0), 1);
}

#[test]
fn undo_redo_add_and_erase() {
    let mut doc = InkDocument::new();
    for k in 0..3 {
        let id = doc.begin_stroke(1, 0xFF000000, 2.0, 1.0, 0);
        let xs = vec![10.0 + k as f32 * 100.0, 60.0 + k as f32 * 100.0];
        let ys = vec![10.0, 10.0];
        let ps = vec![0.5, 0.5];
        let ts = vec![0u32, 10];
        doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
        doc.finalize_stroke(id, 0.5).unwrap();
    }
    assert_eq!(doc.page_stroke_count(1), 3);
    // Erase the middle stroke by its midpoint.
    let removed = doc.erase_at(1, 110.0, 10.0, 4.0);
    assert_eq!(removed.len(), 1);
    assert_eq!(doc.page_stroke_count(1), 2);
    // Undo erase -> back to 3. Undo add -> 2. Redo add -> 3.
    doc.undo().unwrap();
    assert_eq!(doc.page_stroke_count(1), 3);
    doc.undo().unwrap();
    assert_eq!(doc.page_stroke_count(1), 2);
    doc.redo().unwrap();
    assert_eq!(doc.page_stroke_count(1), 3);
    // Clear page + undo.
    assert_eq!(doc.clear_page(1), 3);
    assert_eq!(doc.page_stroke_count(1), 0);
    doc.undo().unwrap();
    assert_eq!(doc.page_stroke_count(1), 3);
}

#[test]
fn visible_query_uses_spatial_bounds() {
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 2.0, 1.0, 0);
    doc.extend_stroke(id, &[10.0, 20.0], &[10.0, 20.0], &[0.5, 0.5], &[0, 10])
        .unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    let hit = doc.visible_stroke_ids(0, (0.0, 0.0, 50.0, 50.0));
    assert_eq!(hit, vec![id]);
    let miss = doc.visible_stroke_ids(0, (500.0, 500.0, 600.0, 600.0));
    assert!(miss.is_empty());
}

#[test]
fn storage_roundtrip_and_corruption() {
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(2, 0x80112233, 4.5, 0.75, 1234);
    let xs = vec![1.0, 5.0, 9.0];
    let ys = vec![2.0, 3.0, 4.0];
    let ps = vec![0.25, 0.5, 0.75];
    let ts = vec![0u32, 16, 32];
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    doc.finalize_stroke(id, 0.1).unwrap();

    let bytes = doc.to_bytes();
    let loaded = InkDocument::from_bytes(&bytes).expect("roundtrip");
    let s = loaded.get(id).expect("stroke survives");
    assert_eq!(s.page, 2);
    assert_eq!(s.color_argb, 0x80112233);
    assert!((s.opacity - 0.75).abs() < 0.01);
    assert_eq!(s.points.x, doc.get(id).unwrap().points.x);

    // Truncated + garbage inputs must error, not panic.
    assert!(InkDocument::from_bytes(&bytes[..bytes.len() - 3]).is_err());
    assert!(InkDocument::from_bytes(b"NOPE....garbage").is_err());
    assert!(InkDocument::from_bytes(&[]).is_err());

    // File roundtrip via atomic save.
    let path = temp_path("roundtrip");
    doc.save_to_path(&path).expect("save");
    let loaded2 = InkDocument::load_from_path(&path).expect("load");
    assert_eq!(loaded2.stroke_count(), 1);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn display_to_pdf_all_rotations() {
    // Native page 200x300. Display coords for rot 90 are 300 wide x 200 tall.
    let conv = |x: f32, y: f32, rot: i32| {
        let mut xs = vec![x];
        let mut ys = vec![y];
        geometry::display_to_pdf_points(&mut xs, &mut ys, 200.0, 300.0, rot);
        (xs[0], ys[0])
    };
    assert_eq!(conv(10.0, 20.0, 0), (10.0, 280.0));
    assert_eq!(conv(0.0, 0.0, 0), (0.0, 300.0));
    assert_eq!(conv(10.0, 20.0, 180), (190.0, 280.0));
    assert_eq!(conv(10.0, 20.0, 90), (180.0, 10.0));
    assert_eq!(conv(10.0, 20.0, 270), (20.0, 290.0));
    // Negative / wrapped rotations normalise.
    assert_eq!(conv(10.0, 20.0, -90), conv(10.0, 20.0, 270));
    assert_eq!(conv(10.0, 20.0, 450), conv(10.0, 20.0, 90));
}

#[test]
fn ffi_smoke_and_null_safety() {
    // Null-safety: every documented sentinel.
    assert_eq!(prink_stroke_count(std::ptr::null_mut()), u32::MAX);
    assert_eq!(prink_begin_stroke(std::ptr::null_mut(), 0, 0, 1.0, 1.0, 0), 0);
    prink_free(std::ptr::null_mut()); // must not crash

    let doc = prink_new();
    assert!(!doc.is_null());
    let id = prink_begin_stroke(doc, 0, 0xFF000000, 3.0, 1.0, 0);
    assert!(id > 0);
    let xs = [0.0f32, 10.0, 20.0];
    let ys = [0.0f32, 5.0, 0.0];
    let ps = [0.5f32; 3];
    let ts = [0u32, 10, 20];
    assert!(prink_extend_stroke(doc, id, xs.as_ptr(), ys.as_ptr(), ps.as_ptr(), ts.as_ptr(), 3) >= 0);
    assert!(prink_finalize_stroke(doc, id, 0.5) >= 0);
    assert_eq!(prink_stroke_count(doc), 1);

    // Copy-out protocol: too-small buffer returns required count.
    let need = prink_stroke_points(doc, id, std::ptr::null_mut(), std::ptr::null_mut(),
                                    std::ptr::null_mut(), std::ptr::null_mut(), 0);
    assert!(need > 0 && need < 100);
    let mut bx = vec![0f32; need as usize];
    let mut by = vec![0f32; need as usize];
    let mut bp = vec![0f32; need as usize];
    let mut bw = vec![0f32; need as usize];
    let wrote = prink_stroke_points(doc, id, bx.as_mut_ptr(), by.as_mut_ptr(),
                                    bp.as_mut_ptr(), bw.as_mut_ptr(), need);
    assert_eq!(wrote, need);

    // Display->PDF FFI mutates in place.
    let mut ex = [10.0f32];
    let mut ey = [20.0f32];
    assert_eq!(prink_display_to_pdf(ex.as_mut_ptr(), ey.as_mut_ptr(), 1, 200.0, 300.0, 0), 0);
    assert_eq!((ex[0], ey[0]), (10.0, 280.0));

    // Save/load through the C ABI.
    let path = temp_path("ffi");
    let cpath = CString::new(path.to_str().unwrap()).unwrap();
    assert_eq!(prink_save(doc, cpath.as_ptr()), 0);
    let loaded = prink_load(cpath.as_ptr());
    assert!(!loaded.is_null());
    assert_eq!(prink_stroke_count(loaded), 1);
    prink_free(loaded);
    prink_free(doc);
    let _ = std::fs::remove_file(&path);

    // Loading a missing file returns null (no panic).
    let missing = CString::new(temp_path("missing").to_str().unwrap()).unwrap();
    assert!(prink_load(missing.as_ptr()).is_null());
}

#[test]
fn small_stroke_shape_preserved_by_finalize() {
    // A tiny zigzag (smaller than the smoothing gate): finalize must not
    // Chaikin it (which would grow 5 points to 9 and shrink the corners).
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 3.0, 1.0, 0);
    let xs = vec![0.0, 12.0, 0.0, 12.0, 0.0];
    let ys = vec![0.0, 10.0, 20.0, 30.0, 40.0];
    let ps = vec![0.6; 5];
    let ts = vec![0u32, 10, 20, 30, 40];
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    let n = doc.finalize_stroke(id, 0.01).unwrap();
    assert_eq!(n, 5);
    let s = doc.get(id).unwrap();
    assert_eq!(s.points.x, xs);
}

#[test]
fn light_pressure_stays_visible() {
    // Very light pressure must still produce a clearly visible width.
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 4.0, 1.0, 0);
    let xs: Vec<f32> = (0..50).map(|i| i as f32 * 3.0).collect();
    // Gentle curve so RDP keeps interior points (a straight line collapses
    // to its two tapered endpoints).
    let ys: Vec<f32> = (0..50).map(|i| 20.0 + (i as f32 * 0.15).sin() * 4.0).collect();
    let ps: Vec<f32> = vec![0.05; 50];
    let ts: Vec<u32> = (0..50).map(|i| i as u32 * 8).collect();
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    let s = doc.get(id).unwrap();
    assert!(!s.points.width.is_empty());
    // Middle samples (ends are intentionally tapered on pen-down/up).
    let len = s.points.width.len();
    let mid = if len > 6 {
        &s.points.width[2..len - 2]
    } else if len > 2 {
        &s.points.width[1..len - 1]
    } else {
        &s.points.width[..]
    };
    assert!(
        mid.iter().all(|w| *w >= 4.0 * 0.18),
        "light-pressure widths too thin: {:?}",
        &mid[..mid.len().min(5)]
    );
}

#[test]
fn sharp_corner_survives_smoothing() {
    // Right-angle corner at (100, 0): smoothing must not cut it away the
    // way Chaikin corner-cutting would.
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 3.0, 1.0, 0);
    let mut xs = Vec::new();
    let mut ys = Vec::new();
    let mut ts = Vec::new();
    for i in 0..40 {
        xs.push(i as f32 * 3.0);
        ys.push(0.0);
        ts.push(i as u32 * 8);
    }
    for i in 1..40 {
        xs.push(117.0);
        ys.push(i as f32 * 3.0);
        ts.push((39 + i) as u32 * 8);
    }
    let ps = vec![0.6; xs.len()];
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    let s = doc.get(id).unwrap();
    let corner_dist = s
        .points
        .x
        .iter()
        .zip(&s.points.y)
        .map(|(x, y)| ((x - 117.0).powi(2) + y.powi(2)).sqrt())
        .fold(f32::INFINITY, f32::min);
    assert!(
        corner_dist < 4.0,
        "corner was smoothed away (closest point {corner_dist} pt from corner), points: {:?}",
        &s.points.x[..s.points.x.len().min(8)]
    );
}

#[test]
fn jitter_on_straight_line_is_reduced() {
    // Straight horizontal stroke with ±2 pt alternating jitter: after
    // finalize the deviation from y=20 must be well under the raw 2 pt.
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 3.0, 1.0, 0);
    let n = 120;
    let xs: Vec<f32> = (0..n).map(|i| i as f32 * 2.0).collect();
    let ys: Vec<f32> = (0..n).map(|i| 20.0 + if i % 2 == 0 { 2.0 } else { -2.0 }).collect();
    let ps: Vec<f32> = vec![0.6; n];
    let ts: Vec<u32> = (0..n).map(|i| i as u32 * 6).collect();
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    let s = doc.get(id).unwrap();
    // Interior only: endpoints are preserved exactly by design.
    let interior = if s.points.y.len() > 2 { &s.points.y[1..s.points.y.len() - 1] } else { &s.points.y[..] };
    let max_dev = interior
        .iter()
        .map(|y| (y - 20.0).abs())
        .fold(0.0f32, f32::max);
    assert!(max_dev < 1.0, "jitter not reduced: max deviation {max_dev}");
}

#[test]
fn erase_segment_catches_fast_swipe_and_merges_undo() {
    let mut doc = InkDocument::new();
    // Three vertical lines at x = 50, 100, 150.
    for x in [50.0f32, 100.0, 150.0] {
        let id = doc.begin_stroke(0, 0xFF000000, 2.0, 1.0, 0);
        doc.extend_stroke(id, &[x, x], &[0.0, 100.0], &[0.5, 0.5], &[0, 10])
            .unwrap();
        doc.finalize_stroke(id, 0.5).unwrap();
    }
    assert_eq!(doc.page_stroke_count(0), 3);
    // Swipe horizontally from x=10 to x=120 (crosses x=50 and x=100, never landing on them).
    let r1 = doc.erase_segment(0, 10.0, 50.0, 120.0, 50.0, 2.0, false);
    assert_eq!(r1.len(), 2);
    // Continue the same eraser gesture across x=150 with merge_undo = true.
    let r2 = doc.erase_segment(0, 120.0, 50.0, 180.0, 50.0, 2.0, true);
    assert_eq!(r2.len(), 1);
    assert_eq!(doc.page_stroke_count(0), 0);
    // One single undo restores all 3 strokes from that gesture.
    doc.undo().unwrap();
    assert_eq!(doc.page_stroke_count(0), 3);
}

#[test]
fn update_stroke_sample_refines_estimated_pressure() {
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 4.0, 1.0, 0);
    // Initial estimated pressure was low; later refined to high.
    doc.extend_stroke(id, &[0.0, 5.0, 10.0], &[0.0, 0.0, 0.0], &[0.1, 0.1, 0.1], &[0, 4, 8])
        .unwrap();
    assert!(doc.update_stroke_sample(id, 0, 0.5, 0.2, 0.95));
    assert!(doc.update_stroke_sample(id, 1, 5.0, 0.0, 0.95));
    assert!(doc.update_stroke_sample(id, 2, 10.0, 0.0, 0.95));
    assert!(!doc.update_stroke_sample(id, 99, 0.0, 0.0, 0.5));
    doc.finalize_stroke(id, 0.5).unwrap();
    let s = doc.get(id).unwrap();
    assert!((s.points.x[0] - 0.5).abs() < 1e-4);
    assert!(s.points.pressure.iter().all(|p| *p > 0.9));
}

#[test]
fn zero_dt_samples_do_not_spike_width() {
    // Fast stroke where several samples share the same integer millisecond.
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 4.0, 1.0, 0);
    let n = 60;
    let xs: Vec<f32> = (0..n).map(|i| i as f32 * 5.0).collect();
    let ys: Vec<f32> = (0..n).map(|i| 10.0 + (i as f32 * 0.2).sin() * 6.0).collect();
    let ps = vec![0.6; n];
    // Repeating timestamp pairs (dt == 0 on odd indices).
    let ts: Vec<u32> = (0..n).map(|i| (i / 2) as u32 * 6).collect();
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    let s = doc.get(id).unwrap();
    // Interior widths should be smooth with no sudden >20% spikes between neighbors.
    let len = s.points.width.len();
    for i in 2..len.saturating_sub(2) {
        let a = s.points.width[i - 1];
        let b = s.points.width[i];
        let ratio = (b - a).abs() / a.max(0.01);
        assert!(ratio < 0.25, "width spike at {i}: {a} -> {b}");
    }
}

#[test]
fn pressure_variation_preserved_on_straight_stroke() {
    let mut doc = InkDocument::new();
    let id = doc.begin_stroke(0, 0xFF000000, 6.0, 1.0, 0);
    let n = 60;
    let xs: Vec<f32> = (0..n).map(|i| i as f32 * 3.0).collect();
    let ys: Vec<f32> = vec![50.0; n];
    // Light -> heavy in middle -> light
    let ps: Vec<f32> = (0..n)
        .map(|i| {
            let t = i as f32 / (n - 1) as f32;
            0.1 + 0.9 * (t * std::f32::consts::PI).sin()
        })
        .collect();
    let ts: Vec<u32> = (0..n).map(|i| i as u32 * 5).collect();
    doc.extend_stroke(id, &xs, &ys, &ps, &ts).unwrap();
    let kept = doc.finalize_stroke(id, 0.5).unwrap();
    assert!(kept >= 3, "straight stroke with pressure wave lost interior widths (kept {kept})");
    let s = doc.get(id).unwrap();
    let max_w = s.points.width.iter().copied().fold(0.0f32, f32::max);
    let end_w = s.points.width[0].max(*s.points.width.last().unwrap());
    assert!(max_w > end_w * 1.4, "middle peak width {max_w} not preserved vs ends {end_w}");
}

#[test]
fn visible_query_filters_exact_bounds_in_same_cell() {
    let mut doc = InkDocument::new();
    // Stroke at (10, 10)-(20, 20), query at (80, 80)-(100, 100): same 128pt cell, no overlap.
    let id = doc.begin_stroke(0, 0xFF000000, 2.0, 1.0, 0);
    doc.extend_stroke(id, &[10.0, 20.0], &[10.0, 20.0], &[0.5, 0.5], &[0, 10])
        .unwrap();
    doc.finalize_stroke(id, 0.5).unwrap();
    assert!(doc.visible_stroke_ids(0, (80.0, 80.0, 100.0, 100.0)).is_empty());
}
