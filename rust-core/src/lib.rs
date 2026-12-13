//! `prink-core` — the Rust ink engine for the iPad PDF reader.
//!
//! The Swift shell owns everything Apple-specific (PDFKit rendering,
//! PencilKit-era touch delivery, UIKit gestures, file pickers, signing).
//! This crate owns everything performance-critical about *ink*:
//!
//! * stroke storage in a cache-friendly structure-of-arrays layout,
//! * live width computation from pressure + velocity,
//! * Chaikin smoothing and Ramer–Douglas–Peucker simplification,
//! * a spatial hash grid for visible-stroke and eraser queries,
//! * tombstone-based undo/redo (no point-array cloning),
//! * an atomic, bulk-copy binary sidecar format, and
//! * export coordinate conversion (display ↔ native PDF space).
//!
//! Presentation (page rendering) is deliberately left to PDFKit: Apple's
//! renderer is GPU-tiled and faster than any PDFium rasteriser we could
//! ship, and it handles the full PDF feature set (text, transparency,
//! clipping, colour management) exactly.

// The `extern "C"` surface in `ffi` necessarily dereferences raw pointers;
// each one is null/length-validated there first (see module docs).
#![allow(clippy::not_unsafe_ptr_arg_deref)]

pub mod ffi;
pub mod geometry;
pub mod ink;
pub mod storage;

pub use ink::{InkDocument, Stroke, StrokePoints};
