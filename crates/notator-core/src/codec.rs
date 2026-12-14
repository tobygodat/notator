use std::f32::consts::{FRAC_PI_2, PI, TAU};
use std::sync::Arc;

use crate::types::{NotatorToolKind, StrokePoint, StrokeStyle};

const MAGIC: [u8; 4] = *b"NTR3";
/// Fixed-point position scale: 20 units per pt => 0.05 pt precision.
const POS_SCALE: f32 = 20.0;

/// Serializable stroke record persisted inside a page's compressed stroke blob.
#[derive(Debug, Clone)]
pub struct StoredStroke {
    pub id: u64,
    pub style: StrokeStyle,
    pub points: Vec<StrokePoint>,
}

/// Cheaply cloneable, immutable stroke snapshot handed to the background encoder/writer.
#[derive(Debug, Clone)]
pub struct SnapshotStroke {
    pub id: u64,
    pub style: StrokeStyle,
    pub points: Arc<Vec<StrokePoint>>,
}

trait StrokeEncodeView {
    fn id(&self) -> u64;
    fn style(&self) -> StrokeStyle;
    fn points(&self) -> &[StrokePoint];
}

impl StrokeEncodeView for StoredStroke {
    fn id(&self) -> u64 {
        self.id
    }

    fn style(&self) -> StrokeStyle {
        self.style
    }

    fn points(&self) -> &[StrokePoint] {
        &self.points
    }
}

impl StrokeEncodeView for SnapshotStroke {
    fn id(&self) -> u64 {
        self.id
    }

    fn style(&self) -> StrokeStyle {
        self.style
    }

    fn points(&self) -> &[StrokePoint] {
        &self.points
    }
}

fn quantize_force(f: f32) -> u8 {
    ((f.clamp(0.0, 2.0) / 2.0) * 255.0).round() as u8
}

fn dequantize_force(q: u8) -> f32 {
    (q as f32 / 255.0) * 2.0
}

fn quantize_altitude(a: f32) -> u8 {
    ((a.clamp(0.0, FRAC_PI_2) / FRAC_PI_2) * 255.0).round() as u8
}

fn dequantize_altitude(q: u8) -> f32 {
    (q as f32 / 255.0) * FRAC_PI_2
}

fn quantize_angle(rad: f32) -> u8 {
    let wrapped = rad.rem_euclid(TAU);
    ((wrapped / TAU) * 255.0).round() as u8
}

fn dequantize_angle(q: u8) -> f32 {
    (q as f32 / 255.0) * TAU
}

fn quantize_u8_unit(v: f32) -> u8 {
    (v.clamp(0.0, 1.0) * 255.0).round() as u8
}

fn dequantize_u8_unit(q: u8) -> f32 {
    q as f32 / 255.0
}

fn write_uvarint(out: &mut Vec<u8>, mut v: u32) {
    while v >= 0x80 {
        out.push((v as u8 & 0x7F) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn read_uvarint(cur: &mut Cursor<'_>) -> Result<u32, String> {
    let mut shift = 0u32;
    let mut val = 0u32;
    for _ in 0..5 {
        let b = cur.read_u8()?;
        val |= ((b & 0x7F) as u32) << shift;
        if (b & 0x80) == 0 {
            return Ok(val);
        }
        shift += 7;
    }
    Err("malformed uvarint".into())
}

fn write_zigzag_i16(out: &mut Vec<u8>, v: i16) {
    let zz = ((v << 1) ^ (v >> 15)) as u16;
    write_uvarint(out, zz as u32);
}

fn read_zigzag_i16(cur: &mut Cursor<'_>) -> Result<i16, String> {
    let zz = read_uvarint(cur)? as u16;
    Ok(((zz >> 1) as i16) ^ -((zz & 1) as i16))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct QuantizedStyle {
    tool: u8,
    width_q: u16,
    color: [u8; 4],
    p_sens: u8,
    t_sens: u8,
}

impl QuantizedStyle {
    fn from_style(s: StrokeStyle) -> Self {
        Self {
            tool: s.tool as u8,
            width_q: (s.width_pt.clamp(0.0, 255.0) * 16.0).round() as u16,
            color: [
                quantize_u8_unit(s.color[0]),
                quantize_u8_unit(s.color[1]),
                quantize_u8_unit(s.color[2]),
                quantize_u8_unit(s.color[3]),
            ],
            p_sens: quantize_u8_unit(s.pressure_sensitivity),
            t_sens: quantize_u8_unit(s.tilt_sensitivity),
        }
    }

    fn to_style(self) -> StrokeStyle {
        StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::from_u32(self.tool as u32)
                .unwrap_or(NotatorToolKind::FountainPen),
            width_pt: self.width_q as f32 / 16.0,
            color: [
                dequantize_u8_unit(self.color[0]),
                dequantize_u8_unit(self.color[1]),
                dequantize_u8_unit(self.color[2]),
                dequantize_u8_unit(self.color[3]),
            ],
            pressure_sensitivity: dequantize_u8_unit(self.p_sens),
            tilt_sensitivity: dequantize_u8_unit(self.t_sens),
        }
    }
}

/// Encodes all strokes on a page into a compact style-deduplicated, 2nd-order delta quantized LZ4 block.
///
/// Format (`NTR3`):
/// - Deduplicates brush styles into a page-local palette table.
/// - Quantizes `(x, y)` to `0.05 pt` fixed-point `i16` deltas, then encodes 2nd-order acceleration
///   deltas (`ddx`, `ddy`) as zig-zag varints (1 byte per smooth handwriting sample).
/// - Stores `force`, `altitude`, `azimuth`, `roll_angle` as `u8` wrapping deltas across planar
///   streams with per-stroke constant-attribute flags so stationary pen angles cost 0 bytes/point.
pub fn encode_page_strokes(strokes: &[StoredStroke]) -> Vec<u8> {
    encode_strokes_impl(strokes)
}

/// Encodes an immutable background-save stroke snapshot without cloning point buffers.
pub fn encode_page_snapshot(strokes: &[SnapshotStroke]) -> Vec<u8> {
    encode_strokes_impl(strokes)
}

fn encode_strokes_impl<S: StrokeEncodeView>(strokes: &[S]) -> Vec<u8> {
    if strokes.is_empty() {
        return Vec::new();
    }

    // Build compact deduplicated style table.
    let mut style_table: Vec<QuantizedStyle> = Vec::new();
    let mut stroke_style_indices: Vec<u16> = Vec::with_capacity(strokes.len());
    for s in strokes {
        let qs = QuantizedStyle::from_style(s.style());
        let idx = if let Some(pos) = style_table.iter().position(|&x| x == qs) {
            pos
        } else {
            style_table.push(qs);
            style_table.len() - 1
        };
        stroke_style_indices.push(idx as u16);
    }

    let mut raw = Vec::with_capacity(strokes.len() * 48);
    write_uvarint(&mut raw, style_table.len() as u32);
    for qs in &style_table {
        raw.push(qs.tool);
        raw.extend_from_slice(&qs.width_q.to_le_bytes());
        raw.extend_from_slice(&qs.color);
        raw.push(qs.p_sens);
        raw.push(qs.t_sens);
    }

    write_uvarint(&mut raw, strokes.len() as u32);

    let mut ddx_stream: Vec<u8> = Vec::new();
    let mut ddy_stream: Vec<u8> = Vec::new();
    let mut dt_ms_stream: Vec<u8> = Vec::new();
    let mut force_stream: Vec<u8> = Vec::new();
    let mut alt_stream: Vec<u8> = Vec::new();
    let mut azim_stream: Vec<u8> = Vec::new();
    let mut roll_stream: Vec<u8> = Vec::new();

    for (stroke, &style_idx) in strokes.iter().zip(stroke_style_indices.iter()) {
        let points = stroke.points();
        raw.extend_from_slice(&stroke.id().to_le_bytes());
        write_uvarint(&mut raw, style_idx as u32);
        let pt_count = points.len().min(u32::MAX as usize) as u32;
        write_uvarint(&mut raw, pt_count);

        if let Some(first) = points.first() {
            let mut prev_x = (first.x * POS_SCALE).round() as i32;
            let mut prev_y = (first.y * POS_SCALE).round() as i32;
            let mut prev_dx: i16 = 0;
            let mut prev_dy: i16 = 0;
            let mut prev_t = first.timestamp;

            raw.extend_from_slice(&prev_x.to_le_bytes());
            raw.extend_from_slice(&prev_y.to_le_bytes());

            let f0 = quantize_force(first.force);
            let a0 = quantize_altitude(first.altitude);
            let az0 = quantize_angle(first.azimuth_angle() + PI);
            let r0 = quantize_angle(first.roll_angle);

            // Detect per-stroke constant telemetry so uniform altitude/azimuth/roll takes 0 extra bytes.
            // Legacy NTR3 readers mask bits 0..2. Keep zoom per stroke, outside the
            // shared style palette, without changing record length.
            let mut flags = stroke.style().density.min(31) << 3;
            let alt_varies = points[1..]
                .iter()
                .any(|p| quantize_altitude(p.altitude) != a0);
            let az_varies = points[1..]
                .iter()
                .any(|p| quantize_angle(p.azimuth_angle() + PI) != az0);
            let roll_varies = points[1..]
                .iter()
                .any(|p| quantize_angle(p.roll_angle) != r0);
            if alt_varies {
                flags |= 0x01;
            }
            if az_varies {
                flags |= 0x02;
            }
            if roll_varies {
                flags |= 0x04;
            }
            raw.push(flags);
            raw.push(f0);
            raw.push(a0);
            raw.push(az0);
            raw.push(r0);

            let mut prev_force = f0;
            let mut prev_alt = a0;
            let mut prev_az = az0;
            let mut prev_roll = r0;

            for pt in &points[1..] {
                let qx = (pt.x * POS_SCALE).round() as i32;
                let qy = (pt.y * POS_SCALE).round() as i32;
                let dx = (qx - prev_x).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                let dy = (qy - prev_y).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                prev_x += dx as i32;
                prev_y += dy as i32;

                let ddx = dx.wrapping_sub(prev_dx);
                let ddy = dy.wrapping_sub(prev_dy);
                prev_dx = dx;
                prev_dy = dy;

                write_zigzag_i16(&mut ddx_stream, ddx);
                write_zigzag_i16(&mut ddy_stream, ddy);

                let dt_ms = ((pt.timestamp - prev_t) * 1000.0).round().clamp(0.0, 255.0) as u8;
                prev_t = pt.timestamp;
                dt_ms_stream.push(dt_ms);

                let fq = quantize_force(pt.force);
                force_stream.push(fq.wrapping_sub(prev_force));
                prev_force = fq;

                if alt_varies {
                    let aq = quantize_altitude(pt.altitude);
                    alt_stream.push(aq.wrapping_sub(prev_alt));
                    prev_alt = aq;
                }
                if az_varies {
                    let azq = quantize_angle(pt.azimuth_angle() + PI);
                    azim_stream.push(azq.wrapping_sub(prev_az));
                    prev_az = azq;
                }
                if roll_varies {
                    let rq = quantize_angle(pt.roll_angle);
                    roll_stream.push(rq.wrapping_sub(prev_roll));
                    prev_roll = rq;
                }
            }
        }
    }

    write_uvarint(&mut raw, ddx_stream.len() as u32);
    write_uvarint(&mut raw, ddy_stream.len() as u32);
    write_uvarint(&mut raw, alt_stream.len() as u32);
    write_uvarint(&mut raw, azim_stream.len() as u32);
    write_uvarint(&mut raw, roll_stream.len() as u32);

    raw.extend_from_slice(&ddx_stream);
    raw.extend_from_slice(&ddy_stream);
    raw.extend_from_slice(&dt_ms_stream);
    raw.extend_from_slice(&force_stream);
    raw.extend_from_slice(&alt_stream);
    raw.extend_from_slice(&azim_stream);
    raw.extend_from_slice(&roll_stream);

    // Older NTR3 readers stop after the seven streams. An optional bit per
    // stroke keeps old and new ink distinct even when they share a palette entry.
    if strokes.iter().any(|stroke| stroke.style().pen_v2) {
        raw.extend_from_slice(b"PEN2");
        for chunk in strokes.chunks(8) {
            let mut bits = 0u8;
            for (i, stroke) in chunk.iter().enumerate() {
                bits |= u8::from(stroke.style().pen_v2) << i;
            }
            raw.push(bits);
        }
    }

    let compressed = lz4_flex::compress_prepend_size(&raw);
    let mut out = Vec::with_capacity(MAGIC.len() + compressed.len());
    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&compressed);
    out
}

struct Cursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn read_u8(&mut self) -> Result<u8, String> {
        if self.pos >= self.bytes.len() {
            return Err("unexpected EOF reading u8".into());
        }
        let v = self.bytes[self.pos];
        self.pos += 1;
        Ok(v)
    }

    fn read_u16(&mut self) -> Result<u16, String> {
        let b = self.read_exact(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn read_i32(&mut self) -> Result<i32, String> {
        let b = self.read_exact(4)?;
        Ok(i32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn read_u64(&mut self) -> Result<u64, String> {
        let b = self.read_exact(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    fn read_exact(&mut self, len: usize) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| "cursor overflow".to_string())?;
        if end > self.bytes.len() {
            return Err("unexpected EOF in stroke blob".into());
        }
        let slice = &self.bytes[self.pos..end];
        self.pos = end;
        Ok(slice)
    }
}

/// Decodes a page stroke blob back into `Vec<StoredStroke>`.
pub fn decode_page_strokes(blob: &[u8]) -> Result<Vec<StoredStroke>, String> {
    if blob.is_empty() {
        return Ok(Vec::new());
    }
    if blob.len() < MAGIC.len() || blob[..MAGIC.len()] != MAGIC {
        return Err("invalid stroke blob magic header".into());
    }
    let raw = lz4_flex::decompress_size_prepended(&blob[MAGIC.len()..])
        .map_err(|e| format!("lz4 decompress failed: {e}"))?;

    let mut cur = Cursor::new(&raw);
    let style_count = read_uvarint(&mut cur)? as usize;
    let mut style_table = Vec::with_capacity(style_count);
    for _ in 0..style_count {
        let tool = cur.read_u8()?;
        let width_q = cur.read_u16()?;
        let c = cur.read_exact(4)?;
        let p_sens = cur.read_u8()?;
        let t_sens = cur.read_u8()?;
        style_table.push(
            QuantizedStyle {
                tool,
                width_q,
                color: [c[0], c[1], c[2], c[3]],
                p_sens,
                t_sens,
            }
            .to_style(),
        );
    }

    let stroke_count = read_uvarint(&mut cur)? as usize;

    struct StrokeHeader {
        id: u64,
        style: StrokeStyle,
        pt_count: usize,
        start_x: i32,
        start_y: i32,
        flags: u8,
        f0: u8,
        a0: u8,
        az0: u8,
        r0: u8,
    }

    let mut headers = Vec::with_capacity(stroke_count);
    let mut total_deltas = 0usize;

    for _ in 0..stroke_count {
        let id = cur.read_u64()?;
        let style_idx = read_uvarint(&mut cur)? as usize;
        let mut style = *style_table
            .get(style_idx)
            .ok_or_else(|| "invalid style index in stroke blob".to_string())?;
        let pt_count = read_uvarint(&mut cur)? as usize;

        if pt_count > 0 {
            total_deltas += pt_count.saturating_sub(1);
            let start_x = cur.read_i32()?;
            let start_y = cur.read_i32()?;
            let flags = cur.read_u8()?;
            style.density = flags >> 3;
            let f0 = cur.read_u8()?;
            let a0 = cur.read_u8()?;
            let az0 = cur.read_u8()?;
            let r0 = cur.read_u8()?;
            headers.push(StrokeHeader {
                id,
                style,
                pt_count,
                start_x,
                start_y,
                flags,
                f0,
                a0,
                az0,
                r0,
            });
        } else {
            headers.push(StrokeHeader {
                id,
                style,
                pt_count: 0,
                start_x: 0,
                start_y: 0,
                flags: 0,
                f0: 0,
                a0: 0,
                az0: 0,
                r0: 0,
            });
        }
    }

    let ddx_len = read_uvarint(&mut cur)? as usize;
    let ddy_len = read_uvarint(&mut cur)? as usize;
    let alt_len = read_uvarint(&mut cur)? as usize;
    let azim_len = read_uvarint(&mut cur)? as usize;
    let roll_len = read_uvarint(&mut cur)? as usize;

    let mut ddx_cur = Cursor::new(cur.read_exact(ddx_len)?);
    let mut ddy_cur = Cursor::new(cur.read_exact(ddy_len)?);
    let dt_slice = cur.read_exact(total_deltas)?;
    let force_slice = cur.read_exact(total_deltas)?;
    let alt_slice = cur.read_exact(alt_len)?;
    let azim_slice = cur.read_exact(azim_len)?;
    let roll_slice = cur.read_exact(roll_len)?;
    if raw[cur.pos..].starts_with(b"PEN2") {
        cur.read_exact(4)?;
        let flags = cur.read_exact(stroke_count.div_ceil(8))?;
        for (i, header) in headers.iter_mut().enumerate() {
            header.style.pen_v2 = flags[i / 8] & (1 << (i % 8)) != 0;
        }
    }

    let mut delta_idx = 0usize;
    let mut alt_idx = 0usize;
    let mut azim_idx = 0usize;
    let mut roll_idx = 0usize;
    let mut strokes = Vec::with_capacity(stroke_count);

    for h in headers {
        let mut points = Vec::with_capacity(h.pt_count);
        if h.pt_count > 0 {
            let mut qx = h.start_x;
            let mut qy = h.start_y;
            let mut dx: i16 = 0;
            let mut dy: i16 = 0;
            let mut t = 0.0f64;
            let mut fq = h.f0;
            let mut aq = h.a0;
            let mut azq = h.az0;
            let mut rq = h.r0;

            for i in 0..h.pt_count {
                if i > 0 {
                    dx = dx.wrapping_add(read_zigzag_i16(&mut ddx_cur)?);
                    dy = dy.wrapping_add(read_zigzag_i16(&mut ddy_cur)?);
                    qx += dx as i32;
                    qy += dy as i32;
                    t += dt_slice[delta_idx] as f64 / 1000.0;
                    fq = fq.wrapping_add(force_slice[delta_idx]);
                    delta_idx += 1;

                    if (h.flags & 0x01) != 0 {
                        aq = aq.wrapping_add(alt_slice[alt_idx]);
                        alt_idx += 1;
                    }
                    if (h.flags & 0x02) != 0 {
                        azq = azq.wrapping_add(azim_slice[azim_idx]);
                        azim_idx += 1;
                    }
                    if (h.flags & 0x04) != 0 {
                        rq = rq.wrapping_add(roll_slice[roll_idx]);
                        roll_idx += 1;
                    }
                }
                let az = dequantize_angle(azq) - PI;
                points.push(StrokePoint {
                    x: qx as f32 / POS_SCALE,
                    y: qy as f32 / POS_SCALE,
                    timestamp: t,
                    force: dequantize_force(fq),
                    altitude: dequantize_altitude(aq),
                    azimuth_x: az.cos(),
                    azimuth_y: az.sin(),
                    roll_angle: dequantize_angle(rq),
                    estimation_id: 0,
                });
            }
        }
        strokes.push(StoredStroke {
            id: h.id,
            style: h.style,
            points,
        });
    }

    Ok(strokes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

    #[test]
    fn binary_codec_roundtrip_preserves_precision_and_stays_under_15kb_on_dense_page() {
        // Simulate a dense, non-repetitive handwritten page: 160 varied strokes, 25 points each (4,000 points).
        let mut rng: u64 = 0x5EED_CAFE_BABE_1234;
        let mut next_unit = || -> f32 {
            rng = rng
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            ((rng >> 40) as f32) / ((1u32 << 24) as f32)
        };

        let mut strokes = Vec::new();
        for s in 0..160u64 {
            let row = (s / 10) as f32;
            let col = (s % 10) as f32;
            let mut x = 36.0 + col * 54.0 + next_unit() * 6.0;
            let mut y = 52.0 + row * 42.0 + next_unit() * 6.0;
            let mut pts = Vec::with_capacity(25);
            let mut force = 0.4 + next_unit() * 0.3;
            let mut vx = 1.6 + (next_unit() - 0.5) * 0.8;
            let mut vy = 0.0f32;
            for i in 0..25 {
                let t = i as f32 / 24.0;
                vx = (vx + (next_unit() - 0.5) * 0.35).clamp(0.4, 3.0);
                vy = (vy * 0.7 + (t * 8.0 + s as f32 * 0.7).cos() * 0.9 + (next_unit() - 0.5) * 0.25)
                    .clamp(-3.0, 3.0);
                x += vx;
                y += vy;
                force = (force + (next_unit() - 0.5) * 0.06).clamp(0.15, 0.95);
                pts.push(StrokePoint::from_input(NotatorInputSample {
                    x,
                    y,
                    timestamp: i as f64 * 0.008,
                    force,
                    altitude: 0.92,
                    azimuth_x: 0.707,
                    azimuth_y: 0.707,
                    roll_angle: 0.25,
                    ..Default::default()
                }));
            }
            strokes.push(StoredStroke {
                id: s + 1,
                style: StrokeStyle {
                    density: (s % 32) as u8,
                    pen_v2: s % 3 == 1,
                    tool: NotatorToolKind::FountainPen,
                    width_pt: 2.2,
                    color: [0.102, 0.098, 0.094, 1.0],
                    pressure_sensitivity: 0.75,
                    tilt_sensitivity: 0.65,
                },
                points: pts,
            });
        }

        let legacy = encode_page_strokes(&strokes[..1]);
        assert!(!decode_page_strokes(&legacy).unwrap()[0].style.pen_v2);

        let encoded = encode_page_strokes(&strokes);
        println!(
            "dense_page_benchmark: strokes={} points={} encoded_bytes={}",
            strokes.len(),
            strokes.len() * 25,
            encoded.len()
        );
        assert!(
            encoded.len() < 15_000,
            "dense handwritten page exceeded 15 KB budget: {} bytes",
            encoded.len()
        );

        let decoded = decode_page_strokes(&encoded).expect("decode must succeed");
        assert_eq!(decoded.len(), strokes.len());
        for (orig, dec) in strokes.iter().zip(decoded.iter()) {
            assert_eq!(orig.id, dec.id);
            assert_eq!(orig.style.tool, dec.style.tool);
            assert_eq!(orig.style.density, dec.style.density);
            assert_eq!(orig.style.pen_v2, dec.style.pen_v2);
            assert_eq!(orig.points.len(), dec.points.len());
            for (op, dp) in orig.points.iter().zip(dec.points.iter()) {
                assert!((op.x - dp.x).abs() <= 0.06, "x drift: {} vs {}", op.x, dp.x);
                assert!((op.y - dp.y).abs() <= 0.06, "y drift: {} vs {}", op.y, dp.y);
                assert!((op.force - dp.force).abs() <= 0.02);
            }
        }
    }
}
