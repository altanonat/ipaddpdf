//! Binary persistence for the ink document.
//!
//! Format v1 (all integers little-endian):
//!
//! ```text
//! magic        8 bytes  "PRINK001"
//! next_id      u64
//! stroke_count u32
//! per stroke:
//!   id u64 | page u32 | color_argb u32 | base_width f32 | opacity u8 | pad 3
//!   start_time_ms u64 | point_count u32 | bounds 4×f32
//!   x[n] f32 | y[n] f32 | pressure[n] f32 | width[n] f32 | t_ms[n] u32
//! ```
//!
//! Arrays are stored channel-by-channel so loading is a handful of bulk
//! copies with no per-point decoding. Saving is atomic: bytes go to a
//! sibling temp file, are fsynced, then renamed over the destination.

use std::fs::File;
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::ink::{InkDocument, Stroke, StrokePoints, MAX_POINTS_PER_STROKE};

const MAGIC: &[u8; 8] = b"PRINK001";
const MAX_STROKES: usize = 1_000_000;
static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Debug)]
pub enum StorageError {
    Io(io::Error),
    BadMagic,
    Truncated,
    InvalidData(&'static str),
}

impl std::fmt::Display for StorageError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            StorageError::Io(e) => write!(f, "io error: {e}"),
            StorageError::BadMagic => write!(f, "not a PRINK001 file"),
            StorageError::Truncated => write!(f, "file truncated"),
            StorageError::InvalidData(m) => write!(f, "invalid data: {m}"),
        }
    }
}

impl std::error::Error for StorageError {}

impl From<io::Error> for StorageError {
    fn from(e: io::Error) -> Self {
        StorageError::Io(e)
    }
}

fn put_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}
fn put_u64(out: &mut Vec<u8>, v: u64) {
    out.extend_from_slice(&v.to_le_bytes());
}
fn put_f32(out: &mut Vec<u8>, v: f32) {
    out.extend_from_slice(&v.to_le_bytes());
}
fn put_f32s(out: &mut Vec<u8>, values: &[f32]) {
    // Bulk path: reinterpret on little-endian targets (every Apple CPU),
    // with a byte-wise fallback for correctness anywhere else.
    #[cfg(target_endian = "little")]
    unsafe {
        let bytes = std::slice::from_raw_parts(values.as_ptr() as *const u8, values.len() * 4);
        out.extend_from_slice(bytes);
    }
    #[cfg(not(target_endian = "little"))]
    for &v in values {
        put_f32(out, v);
    }
}
fn put_u32s(out: &mut Vec<u8>, values: &[u32]) {
    #[cfg(target_endian = "little")]
    unsafe {
        let bytes = std::slice::from_raw_parts(values.as_ptr() as *const u8, values.len() * 4);
        out.extend_from_slice(bytes);
    }
    #[cfg(not(target_endian = "little"))]
    for &v in values {
        put_u32(out, v);
    }
}

impl InkDocument {
    /// Serialize the visible strokes to the v1 binary format.
    pub fn to_bytes(&self) -> Vec<u8> {
        let visible: Vec<&Stroke> = self.visible_strokes().collect();
        let mut total_points: usize = 0;
        for s in &visible {
            total_points = total_points.saturating_add(s.points.len());
        }
        // 8 magic + 8 next_id + 4 count + per-stroke header (52) + 20/point.
        let mut out: Vec<u8> = Vec::with_capacity(20 + visible.len() * 52 + total_points * 20);
        out.extend_from_slice(MAGIC);
        put_u64(&mut out, self.next_id());
        put_u32(&mut out, visible.len() as u32);
        for s in visible {
            put_u64(&mut out, s.id);
            put_u32(&mut out, s.page);
            put_u32(&mut out, s.color_argb);
            put_f32(&mut out, s.base_width);
            out.push((s.opacity.clamp(0.0, 1.0) * 255.0).round() as u8);
            out.extend_from_slice(&[0, 0, 0]);
            put_u64(&mut out, s.start_time_ms);
            put_u32(&mut out, s.points.len() as u32);
            put_f32(&mut out, s.bounds.0);
            put_f32(&mut out, s.bounds.1);
            put_f32(&mut out, s.bounds.2);
            put_f32(&mut out, s.bounds.3);
            put_f32s(&mut out, &s.points.x);
            put_f32s(&mut out, &s.points.y);
            put_f32s(&mut out, &s.points.pressure);
            put_f32s(&mut out, &s.points.width);
            put_u32s(&mut out, &s.points.t_ms);
        }
        out
    }

    /// Parse a document from v1 bytes. Strict length checks keep corrupt or
    /// hostile files from causing huge allocations.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, StorageError> {
        let mut r = Reader { buf: bytes, pos: 0 };
        if r.take(8)? != MAGIC {
            return Err(StorageError::BadMagic);
        }
        let next_id = r.u64()?;
        let count = r.u32()? as usize;
        if count > MAX_STROKES {
            return Err(StorageError::InvalidData("stroke count too large"));
        }
        let mut doc = InkDocument::new();
        // Seed next_id from the header so an all-deleted file still cannot
        // reuse ids.
        let mut max_id = 0u64;
        for _ in 0..count {
            let id = r.u64()?;
            let page = r.u32()?;
            let color_argb = r.u32()?;
            let base_width = r.f32()?;
            let opacity = r.u8()? as f32 / 255.0;
            let _pad = r.take(3)?;
            let start_time_ms = r.u64()?;
            let n = r.u32()? as usize;
            if n > MAX_POINTS_PER_STROKE {
                return Err(StorageError::InvalidData("point count too large"));
            }
            let bounds = (r.f32()?, r.f32()?, r.f32()?, r.f32()?);
            let x = r.f32s(n)?;
            let y = r.f32s(n)?;
            let pressure = r.f32s(n)?;
            let width = r.f32s(n)?;
            let t_ms = r.u32s(n)?;
            if !base_width.is_finite() || base_width <= 0.0 {
                return Err(StorageError::InvalidData("bad base width"));
            }
            if x.iter().any(|v| !v.is_finite())
                || y.iter().any(|v| !v.is_finite())
                || pressure.iter().any(|v| !v.is_finite())
                || width.iter().any(|v| !v.is_finite() || *v < 0.0)
            {
                return Err(StorageError::InvalidData("non-finite point"));
            }
            let bounds = if bounds.0.is_finite()
                && bounds.1.is_finite()
                && bounds.2.is_finite()
                && bounds.3.is_finite()
            {
                bounds
            } else {
                let mut minx = f32::INFINITY;
                let mut miny = f32::INFINITY;
                let mut maxx = f32::NEG_INFINITY;
                let mut maxy = f32::NEG_INFINITY;
                for i in 0..n {
                    let hw = width[i] * 0.5;
                    minx = minx.min(x[i] - hw);
                    miny = miny.min(y[i] - hw);
                    maxx = maxx.max(x[i] + hw);
                    maxy = maxy.max(y[i] + hw);
                }
                (minx, miny, maxx, maxy)
            };
            max_id = max_id.max(id);
            let max_width = width.iter().copied().fold(0.0f32, f32::max);
            doc.insert_loaded(Stroke {
                id,
                page,
                color_argb,
                base_width,
                opacity,
                start_time_ms,
                points: StrokePoints {
                    x,
                    y,
                    pressure,
                    width,
                    t_ms,
                },
                bounds,
                max_width,
                last_velocity: 0.0,
                deleted: false,
            });
        }
        doc.bump_next_id(next_id);
        doc.compact();
        Ok(doc)
    }

    /// Atomically write the document to `path` (temp file + fsync + rename).
    pub fn save_to_path(&self, path: &Path) -> Result<(), StorageError> {
        write_atomic(path, &self.to_bytes())
    }

    pub fn load_from_path(path: &Path) -> Result<Self, StorageError> {
        let bytes = std::fs::read(path)?;
        Self::from_bytes(&bytes)
    }
}

pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), StorageError> {
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(
        "{}.tmp{}.{}",
        path.file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| "prink".to_string()),
        std::process::id(),
        seq
    );
    let mut tmp_path = path.to_path_buf();
    tmp_path.set_file_name(tmp_name);
    {
        let mut f = File::create(&tmp_path)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp_path, path)?;
    // Best-effort fsync of the containing directory so the rename itself is
    // durable (POSIX systems; ignored where unsupported).
    if let Some(parent) = path.parent() {
        if let Ok(dir) = File::open(parent) {
            let _ = dir.sync_all();
        }
    }
    Ok(())
}

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], StorageError> {
        let end = self.pos.checked_add(n).ok_or(StorageError::Truncated)?;
        if end > self.buf.len() {
            return Err(StorageError::Truncated);
        }
        let s = &self.buf[self.pos..end];
        self.pos = end;
        Ok(s)
    }
    fn u32(&mut self) -> Result<u32, StorageError> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn u64(&mut self) -> Result<u64, StorageError> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }
    fn u8(&mut self) -> Result<u8, StorageError> {
        Ok(self.take(1)?[0])
    }
    fn f32(&mut self) -> Result<f32, StorageError> {
        Ok(f32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn f32s(&mut self, n: usize) -> Result<Vec<f32>, StorageError> {
        let byte_len = n.checked_mul(4).ok_or(StorageError::Truncated)?;
        let bytes = self.take(byte_len)?;
        #[cfg(target_endian = "little")]
        {
            let mut v = vec![0f32; n];
            if n > 0 {
                unsafe {
                    std::ptr::copy_nonoverlapping(
                        bytes.as_ptr(),
                        v.as_mut_ptr() as *mut u8,
                        byte_len,
                    );
                }
            }
            Ok(v)
        }
        #[cfg(not(target_endian = "little"))]
        {
            let mut v = Vec::with_capacity(n);
            for i in 0..n {
                v.push(f32::from_le_bytes(
                    bytes[i * 4..i * 4 + 4].try_into().unwrap(),
                ));
            }
            Ok(v)
        }
    }
    fn u32s(&mut self, n: usize) -> Result<Vec<u32>, StorageError> {
        let byte_len = n.checked_mul(4).ok_or(StorageError::Truncated)?;
        let bytes = self.take(byte_len)?;
        #[cfg(target_endian = "little")]
        {
            let mut v = vec![0u32; n];
            if n > 0 {
                unsafe {
                    std::ptr::copy_nonoverlapping(
                        bytes.as_ptr(),
                        v.as_mut_ptr() as *mut u8,
                        byte_len,
                    );
                }
            }
            Ok(v)
        }
        #[cfg(not(target_endian = "little"))]
        {
            let mut v = Vec::with_capacity(n);
            for i in 0..n {
                v.push(u32::from_le_bytes(
                    bytes[i * 4..i * 4 + 4].try_into().unwrap(),
                ));
            }
            Ok(v)
        }
    }
}
