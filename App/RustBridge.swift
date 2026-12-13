import Foundation
import UIKit

/// Immutable snapshot of one stroke, copied out of the Rust core.
struct RustStrokeData {
    let id: UInt64
    let page: UInt32
    let colorARGB: UInt32
    let baseWidth: Float
    let opacity: Float
    let xs: [Float]
    let ys: [Float]
    let pressures: [Float]
    let widths: [Float]

    var color: UIColor {
        let a = CGFloat((colorARGB >> 24) & 0xFF) / 255.0
        let r = CGFloat((colorARGB >> 16) & 0xFF) / 255.0
        let g = CGFloat((colorARGB >> 8) & 0xFF) / 255.0
        let b = CGFloat(colorARGB & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: a)
    }
}

/// Thin, safe wrapper over the `prink_*` C ABI. The Rust document is behind
/// a mutex, so calls from any queue are safe (and simply serialise).
final class RustInkDocument: @unchecked Sendable {
    private let ptr: OpaquePointer

    init() {
        ptr = prink_new()!
    }

    /// Loads a sidecar file written by `save(to:)`. Returns nil if the file
    /// is missing or corrupt.
    init?(path: String) {
        guard let loaded = prink_load(path) else { return nil }
        ptr = loaded
    }

    deinit {
        prink_free(ptr)
    }

    var version: UInt64 { prink_version(ptr) }
    var strokeCount: UInt32 { prink_stroke_count(ptr) }
    var canUndo: Bool { prink_can_undo(ptr) == 1 }
    var canRedo: Bool { prink_can_redo(ptr) == 1 }

    @discardableResult
    func beginStroke(page: UInt32, colorARGB: UInt32, baseWidth: Float, opacity: Float, startTimeMs: UInt64) -> UInt64 {
        prink_begin_stroke(ptr, page, colorARGB, baseWidth, opacity, startTimeMs)
    }

    @discardableResult
    func extendStroke(id: UInt64, xs: [Float], ys: [Float], pressures: [Float], tMs: [UInt32]) -> Int {
        let n = UInt32(min(xs.count, min(ys.count, min(pressures.count, tMs.count))))
        if n == 0 { return 0 }
        var result: Int32 = -1
        xs.withUnsafeBufferPointer { xb in
            ys.withUnsafeBufferPointer { yb in
                pressures.withUnsafeBufferPointer { pb in
                    tMs.withUnsafeBufferPointer { tb in
                        result = prink_extend_stroke(ptr, id, xb.baseAddress, yb.baseAddress, pb.baseAddress, tb.baseAddress, n)
                    }
                }
            }
        }
        return Int(result)
    }

    @discardableResult
    func updateStrokeSample(id: UInt64, sampleIndex: UInt32, x: Float, y: Float, pressure: Float) -> Bool {
        prink_update_stroke_sample(ptr, id, sampleIndex, x, y, pressure) == 0
    }

    @discardableResult
    func finalizeStroke(id: UInt64, epsilon: Float) -> Int {
        Int(prink_finalize_stroke(ptr, id, epsilon))
    }

    @discardableResult
    func cancelStroke(id: UInt64) -> Bool {
        prink_cancel_stroke(ptr, id) == 0
    }

    func strokePage(id: UInt64) -> UInt32? {
        let p = prink_stroke_page(ptr, id)
        return p == UInt32.max ? nil : p
    }

    func pageStrokeIDs(page: UInt32) -> [UInt64] {
        let need = prink_page_stroke_ids(ptr, page, nil, 0)
        if need == 0 || need == UInt32.max { return [] }
        var ids = [UInt64](repeating: 0, count: Int(need))
        let wrote = ids.withUnsafeMutableBufferPointer { prink_page_stroke_ids(ptr, page, $0.baseAddress, UInt32(need)) }
        let m = max(0, min(Int(wrote), ids.count))
        return Array(ids.prefix(m))
    }

    func strokeData(id: UInt64) -> RustStrokeData? {
        let page = prink_stroke_page(ptr, id)
        let color = prink_stroke_color(ptr, id)
        let baseWidth = prink_stroke_base_width(ptr, id)
        let opacity = prink_stroke_opacity(ptr, id)
        // Note: do NOT reject `color == UInt32.max` — 0xFFFFFFFF is valid opaque white!
        // `page != UInt32.max` and finite `baseWidth`/`opacity` already verify stroke existence.
        guard page != UInt32.max, baseWidth.isFinite, opacity.isFinite else { return nil }

        let need = prink_stroke_point_count(ptr, id)
        if need == 0 || need == UInt32.max { return nil }
        let n = Int(need)
        var xs = [Float](repeating: 0, count: n)
        var ys = [Float](repeating: 0, count: n)
        var ps = [Float](repeating: 0, count: n)
        var ws = [Float](repeating: 0, count: n)
        let wrote: UInt32 = xs.withUnsafeMutableBufferPointer { xb in
            ys.withUnsafeMutableBufferPointer { yb in
                ps.withUnsafeMutableBufferPointer { pb in
                    ws.withUnsafeMutableBufferPointer { wb in
                        prink_stroke_points(ptr, id, xb.baseAddress, yb.baseAddress, pb.baseAddress, wb.baseAddress, UInt32(n))
                    }
                }
            }
        }
        if wrote == UInt32.max { return nil }
        let m = min(Int(wrote), n)
        return RustStrokeData(id: id, page: page, colorARGB: color, baseWidth: baseWidth, opacity: opacity,
                              xs: Array(xs.prefix(m)), ys: Array(ys.prefix(m)),
                              pressures: Array(ps.prefix(m)), widths: Array(ws.prefix(m)))
    }

    @discardableResult
    func eraseAt(page: UInt32, x: Float, y: Float, radius: Float) -> UInt32 {
        prink_erase_at(ptr, page, x, y, radius)
    }

    @discardableResult
    func eraseSegment(page: UInt32, x0: Float, y0: Float, x1: Float, y1: Float, radius: Float, mergeUndo: Bool) -> UInt32 {
        prink_erase_segment(ptr, page, x0, y0, x1, y1, radius, mergeUndo ? 1 : 0)
    }

    @discardableResult
    func clearPage(_ page: UInt32) -> UInt32 { prink_clear_page(ptr, page) }
    @discardableResult func undo() -> UInt64 { prink_undo(ptr) }
    @discardableResult func redo() -> UInt64 { prink_redo(ptr) }

    @discardableResult
    func save(to path: String) -> Bool {
        if prink_save(ptr, path) == 0 { return true }
        return false
    }

    func lastError() -> String {
        var buf = [CChar](repeating: 0, count: 512)
        let len = prink_last_error(&buf, UInt32(buf.count))
        if len == 0 { return "unknown Rust error" }
        return String(cString: buf)
    }

    // MARK: - Stateless helpers

    static func smoothPreview(xs: [Float], ys: [Float], epsilon: Float) -> (xs: [Float], ys: [Float]) {
        let n = UInt32(min(xs.count, ys.count))
        if n < 3 { return (xs, ys) }
        var ox = [Float](repeating: 0, count: xs.count)
        var oy = [Float](repeating: 0, count: ys.count)
        var wrote: UInt32 = 0
        xs.withUnsafeBufferPointer { xb in
            ys.withUnsafeBufferPointer { yb in
                ox.withUnsafeMutableBufferPointer { obx in
                    oy.withUnsafeMutableBufferPointer { oby in
                        wrote = prink_smooth_preview(xb.baseAddress, yb.baseAddress, n, epsilon, obx.baseAddress, oby.baseAddress, UInt32(xs.count))
                    }
                }
            }
        }
        if wrote == UInt32.max { return (xs, ys) }
        let m = min(Int(wrote), xs.count)
        return (Array(ox.prefix(m)), Array(oy.prefix(m)))
    }

    /// Converts display coordinates to native PDF coordinates in place.
    static func displayToPDF(xs: inout [Float], ys: inout [Float], pageWidth: Float, pageHeight: Float, rotationDegrees: Int32) {
        let n = UInt32(min(xs.count, ys.count))
        if n == 0 { return }
        xs.withUnsafeMutableBufferPointer { xb in
            ys.withUnsafeMutableBufferPointer { yb in
                _ = prink_display_to_pdf(xb.baseAddress, yb.baseAddress, n, pageWidth, pageHeight, rotationDegrees)
            }
        }
    }
}

extension UIColor {
    /// Packed 0xAARRGGBB, matching the Rust core's `color_argb`.
    var argbValue: UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return (byte(a) << 24) | (byte(r) << 16) | (byte(g) << 8) | byte(b)
    }
}
