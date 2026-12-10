use crate::types::StrokePoint;

/// Default fixed arc-length resampling interval in canvas points (~0.75 pt).
pub const DEFAULT_RESAMPLE_STEP_PT: f32 = 0.75;
/// Tightest curvature-adaptive step on sharp bends / small cursive loops / rapid pressure changes.
pub const ADAPTIVE_MIN_STEP_PT: f32 = 0.45;
/// Widest curvature-adaptive step on straight / gentle curve segments.
pub const ADAPTIVE_MAX_STEP_PT: f32 = 1.50;
/// Minimum Euclidean distance between consecutive deduplicated control points.
/// Suppresses sub-pixel 240Hz micro-jitter and rest-decay points that would otherwise
/// receive equal angular weight in centripetal Catmull-Rom tangents.
pub const CLEAN_MIN_DIST_PT: f32 = 0.45;

/// A resampled point along a centripetal Catmull-Rom curve ready for brush tessellation.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SplineSample {
    pub x: f32,
    pub y: f32,
    pub tangent_x: f32,
    pub tangent_y: f32,
    pub arc_len: f32,
    pub force: f32,
    pub altitude: f32,
    pub azimuth_x: f32,
    pub azimuth_y: f32,
    pub roll_angle: f32,
    pub speed_pt_per_sec: f32,
}

fn dist(ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let dx = bx - ax;
    let dy = by - ay;
    (dx * dx + dy * dy).sqrt()
}

fn lerp(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t
}

fn lerp_angle(a: f32, b: f32, t: f32) -> f32 {
    let mut diff = (b - a) % std::f32::consts::TAU;
    if diff > std::f32::consts::PI {
        diff -= std::f32::consts::TAU;
    } else if diff < -std::f32::consts::PI {
        diff += std::f32::consts::TAU;
    }
    a + diff * t
}

/// Precomputed centripetal Catmull-Rom (`alpha = 0.5`) knot parameterization for one segment.
/// Avoids recomputing `sqrt(sqrt(...))` knots on every subdivision inside the inner loop.
struct CatmullRomSegment {
    p0: (f32, f32),
    p1: (f32, f32),
    p2: (f32, f32),
    p3: (f32, f32),
    t1: f32,
    t2: f32,
    inv_t1_t0: f32,
    inv_t3_t2: f32,
    inv_t2_t0: f32,
    inv_t3_t1: f32,
}

impl CatmullRomSegment {
    #[inline]
    fn new(p0: (f32, f32), p1: (f32, f32), p2: (f32, f32), p3: (f32, f32)) -> Self {
        let eps = 1e-4f32;
        let dt01 = dist(p0.0, p0.1, p1.0, p1.1).sqrt().max(eps);
        let dt12 = dist(p1.0, p1.1, p2.0, p2.1).sqrt().max(eps);
        let dt23 = dist(p2.0, p2.1, p3.0, p3.1).sqrt().max(eps);
        let t1 = dt01;
        let t2 = t1 + dt12;
        let t3 = t2 + dt23;
        Self {
            p0,
            p1,
            p2,
            p3,
            t1,
            t2,
            inv_t1_t0: 1.0 / dt01,
            inv_t3_t2: 1.0 / dt23,
            inv_t2_t0: 1.0 / t2.max(eps),
            inv_t3_t1: 1.0 / (t3 - t1).max(eps),
        }
    }

    #[inline]
    fn eval(&self, u: f32) -> (f32, f32) {
        let u = u.clamp(0.0, 1.0);
        let t = lerp(self.t1, self.t2, u);

        let w01 = t * self.inv_t1_t0;
        let a1 = (
            self.p0.0 + (self.p1.0 - self.p0.0) * w01,
            self.p0.1 + (self.p1.1 - self.p0.1) * w01,
        );
        // (t - t1) / (t2 - t1) == u identically
        let a2 = (
            self.p1.0 + (self.p2.0 - self.p1.0) * u,
            self.p1.1 + (self.p2.1 - self.p1.1) * u,
        );
        let w23 = (t - self.t2) * self.inv_t3_t2;
        let a3 = (
            self.p2.0 + (self.p3.0 - self.p2.0) * w23,
            self.p2.1 + (self.p3.1 - self.p2.1) * w23,
        );

        let wb1 = t * self.inv_t2_t0;
        let b1 = (a1.0 + (a2.0 - a1.0) * wb1, a1.1 + (a2.1 - a1.1) * wb1);
        let wb2 = (t - self.t1) * self.inv_t3_t1;
        let b2 = (a2.0 + (a3.0 - a2.0) * wb2, a2.1 + (a3.1 - a2.1) * wb2);

        (b1.0 + (b2.0 - b1.0) * u, b1.1 + (b2.1 - b1.1) * u)
    }
}

/// Folds a stationary sample (within `CLEAN_MIN_DIST_PT` of the initial touchdown anchor) into
/// `anchor` by preserving peak force and deepest tilt (minimum altitude) while keeping `(x, y)`
/// anchored at the touchdown point. Returns `true` if any attribute changed.
#[inline]
pub(crate) fn fold_stationary_point(anchor: &mut StrokePoint, sample: StrokePoint) -> bool {
    let mut changed = false;
    if sample.force > anchor.force {
        anchor.force = sample.force;
        anchor.azimuth_x = sample.azimuth_x;
        anchor.azimuth_y = sample.azimuth_y;
        anchor.roll_angle = sample.roll_angle;
        changed = true;
    }
    if sample.altitude < anchor.altitude {
        anchor.altitude = sample.altitude;
        changed = true;
    }
    changed
}

/// Forward-only control point deduplication: appends any points in `raw_points[start_raw_idx..]`
/// that are at least `CLEAN_MIN_DIST_PT` away from `clean.last()`.
/// While the stroke is still a stationary dot (`clean.len() == 1`), folds peak pressure/tilt
/// dynamics into `clean[0]` so stationary dots respond consistently in both incremental and
/// committed rendering.
/// Because this never looks ahead, incremental and full deduplication are bit-for-bit identical.
pub fn dedup_control_points_incremental(
    raw_points: &[StrokePoint],
    start_raw_idx: usize,
    clean: &mut Vec<StrokePoint>,
    clean_raw_indices: &mut Vec<usize>,
) -> usize {
    if raw_points.is_empty() || start_raw_idx >= raw_points.len() {
        return 0;
    }
    let min_d2 = CLEAN_MIN_DIST_PT * CLEAN_MIN_DIST_PT;
    let mut added = 0usize;
    let mut idx = start_raw_idx;
    if clean.is_empty() {
        clean.push(raw_points[0]);
        clean_raw_indices.push(0);
        added += 1;
        idx = idx.max(1);
    }
    while idx < raw_points.len() {
        let p = raw_points[idx];
        let prev = *clean.last().unwrap();
        let dx = p.x - prev.x;
        let dy = p.y - prev.y;
        if dx * dx + dy * dy >= min_d2 {
            clean.push(p);
            clean_raw_indices.push(idx);
            added += 1;
        } else if clean.len() == 1 {
            fold_stationary_point(&mut clean[0], p);
        }
        idx += 1;
    }
    added
}

/// Builds the initial `SplineSample` at `clean[0]`.
pub fn make_initial_sample(clean: &[StrokePoint]) -> SplineSample {
    let first = clean[0];
    if clean.len() == 1 {
        return SplineSample {
            x: first.x,
            y: first.y,
            tangent_x: first.azimuth_x,
            tangent_y: first.azimuth_y,
            arc_len: 0.0,
            force: first.force,
            altitude: first.altitude,
            azimuth_x: first.azimuth_x,
            azimuth_y: first.azimuth_y,
            roll_angle: first.roll_angle,
            speed_pt_per_sec: 0.0,
        };
    }
    let second = clean[1];
    let init_dx = second.x - first.x;
    let init_dy = second.y - first.y;
    let init_d = (init_dx * init_dx + init_dy * init_dy).sqrt();
    let (init_tx, init_ty) = if init_d > 1e-4 {
        (init_dx / init_d, init_dy / init_d)
    } else {
        (1.0, 0.0)
    };
    let init_dt = (second.timestamp - first.timestamp).max(1.0 / 240.0) as f32;
    let init_speed = init_d / init_dt;
    SplineSample {
        x: first.x,
        y: first.y,
        tangent_x: init_tx,
        tangent_y: init_ty,
        arc_len: 0.0,
        force: first.force,
        altitude: first.altitude,
        azimuth_x: first.azimuth_x,
        azimuth_y: first.azimuth_y,
        roll_angle: first.roll_angle,
        speed_pt_per_sec: init_speed,
    }
}

/// Computes curvature- and attribute-adaptive resampling step in `[0.75, 2.4]` pt.
#[inline]
fn adaptive_step_for_segment(
    p0: (f32, f32),
    p1: StrokePoint,
    p2: StrokePoint,
    p3: (f32, f32),
    chord: f32,
) -> f32 {
    let d12 = ((p2.x - p1.x) / chord, (p2.y - p1.y) / chord);

    let dx01 = p1.x - p0.0;
    let dy01 = p1.y - p0.1;
    let l01 = (dx01 * dx01 + dy01 * dy01).sqrt();
    let d01 = if l01 > 1e-4 {
        (dx01 / l01, dy01 / l01)
    } else {
        d12
    };

    let dx23 = p3.0 - p2.x;
    let dy23 = p3.1 - p2.y;
    let l23 = (dx23 * dx23 + dy23 * dy23).sqrt();
    let d23 = if l23 > 1e-4 {
        (dx23 / l23, dy23 / l23)
    } else {
        d12
    };

    let turn_in = (1.0 - (d01.0 * d12.0 + d01.1 * d12.1)).max(0.0);
    let turn_out = (1.0 - (d12.0 * d23.0 + d12.1 * d23.1)).max(0.0);
    let turn = turn_in.max(turn_out);

    let attr_delta = (p2.force - p1.force).abs() * 2.5
        + (p2.altitude - p1.altitude).abs()
        + (p2.roll_angle - p1.roll_angle).abs() * 0.5;

    let curvature_t = ((turn / 0.18).sqrt() + attr_delta * 0.5).clamp(0.0, 1.0);
    ADAPTIVE_MAX_STEP_PT - (ADAPTIVE_MAX_STEP_PT - ADAPTIVE_MIN_STEP_PT) * curvature_t
}

/// Resamples a single control-point segment `seg_idx` (`clean[seg_idx] -> clean[seg_idx + 1]`)
/// into `out`, using either a fixed `step_override` or curvature-adaptive step sizing.
pub fn resample_segment_into(
    clean: &[StrokePoint],
    seg_idx: usize,
    step_override: Option<f32>,
    out: &mut Vec<SplineSample>,
    cumulative_len: &mut f32,
) {
    let n = clean.len();
    let p1 = clean[seg_idx];
    let p2 = clean[seg_idx + 1];

    // Reflected virtual phantom endpoints prevent endpoint distortion AND sharp-corner S-bulges.
    // On smooth curves (`dot >= 0.65`), `p0_xy`/`p3_xy` stay unmodified centripetal Catmull-Rom;
    // on sharp letter corners (`w`, `v`, `z`, `L`, `M`, `dot < 0.65`), smoothly reflecting the
    // across-corner phantom keeps straight legs dead-straight right into the vertex with zero
    // outward S-curve bumps while using the exact same 4-point stencil (bit-for-bit incremental parity).
    let chord = dist(p1.x, p1.y, p2.x, p2.y);
    if chord < 1e-4 {
        return;
    }
    let d12 = ((p2.x - p1.x) / chord, (p2.y - p1.y) / chord);
    let refl_p0 = (2.0 * p1.x - p2.x, 2.0 * p1.y - p2.y);
    let p0_xy = if seg_idx == 0 {
        refl_p0
    } else {
        let raw_p0 = (clean[seg_idx - 1].x, clean[seg_idx - 1].y);
        let dx01 = p1.x - raw_p0.0;
        let dy01 = p1.y - raw_p0.1;
        let l01 = (dx01 * dx01 + dy01 * dy01).sqrt();
        if l01 > 1e-4 {
            let dot_in = ((dx01 / l01) * d12.0 + (dy01 / l01) * d12.1).clamp(-1.0, 1.0);
            if dot_in < 0.65 {
                let u = ((0.65 - dot_in) / 0.45).clamp(0.0, 1.0);
                let blend = u * u * (3.0 - 2.0 * u);
                (
                    lerp(raw_p0.0, refl_p0.0, blend),
                    lerp(raw_p0.1, refl_p0.1, blend),
                )
            } else {
                raw_p0
            }
        } else {
            refl_p0
        }
    };
    let refl_p3 = (2.0 * p2.x - p1.x, 2.0 * p2.y - p1.y);
    let p3_xy = if seg_idx + 2 >= n {
        refl_p3
    } else {
        let raw_p3 = (clean[seg_idx + 2].x, clean[seg_idx + 2].y);
        let dx23 = raw_p3.0 - p2.x;
        let dy23 = raw_p3.1 - p2.y;
        let l23 = (dx23 * dx23 + dy23 * dy23).sqrt();
        if l23 > 1e-4 {
            let dot_out = (d12.0 * (dx23 / l23) + d12.1 * (dy23 / l23)).clamp(-1.0, 1.0);
            if dot_out < 0.65 {
                let u = ((0.65 - dot_out) / 0.45).clamp(0.0, 1.0);
                let blend = u * u * (3.0 - 2.0 * u);
                (
                    lerp(raw_p3.0, refl_p3.0, blend),
                    lerp(raw_p3.1, refl_p3.1, blend),
                )
            } else {
                raw_p3
            }
        } else {
            refl_p3
        }
    };
    let dt = (p2.timestamp - p1.timestamp).max(1.0 / 240.0) as f32;
    let seg_speed = chord / dt;

    // Continuous C0 velocity across segment boundaries using the exact same 4-point stencil
    // `clean[seg_idx-1..=seg_idx+2]` as Catmull-Rom so incremental & full tessellation match
    // bit-for-bit without step-function velocity jumps at control points.
    let prev_speed = if seg_idx > 0 {
        let p_prev = clean[seg_idx - 1];
        let d_prev = dist(p_prev.x, p_prev.y, p1.x, p1.y);
        let dt_prev = (p1.timestamp - p_prev.timestamp).max(1.0 / 240.0) as f32;
        d_prev / dt_prev
    } else {
        seg_speed
    };
    let next_speed = if seg_idx + 2 < n {
        let p_next = clean[seg_idx + 2];
        let d_next = dist(p2.x, p2.y, p_next.x, p_next.y);
        let dt_next = (p_next.timestamp - p2.timestamp).max(1.0 / 240.0) as f32;
        d_next / dt_next
    } else {
        seg_speed
    };
    let speed_start = 0.5 * (prev_speed + seg_speed);
    let speed_end = 0.5 * (seg_speed + next_speed);

    let local_step = step_override.unwrap_or_else(|| {
        adaptive_step_for_segment(p0_xy, p1, p2, p3_xy, chord)
    });
    let subdivisions = ((chord / local_step).ceil() as usize).clamp(1, 128);
    let seg = CatmullRomSegment::new(p0_xy, (p1.x, p1.y), (p2.x, p2.y), p3_xy);

    let last_existing = *out.last().unwrap();
    let mut prev_x = last_existing.x;
    let mut prev_y = last_existing.y;
    let fallback_tx = last_existing.tangent_x;
    let fallback_ty = last_existing.tangent_y;

    for s in 1..=subdivisions {
        let u = s as f32 / subdivisions as f32;
        let (cx, cy) = seg.eval(u);
        let step_d = dist(prev_x, prev_y, cx, cy);
        if step_d < 1e-4 && s < subdivisions {
            continue;
        }
        *cumulative_len += step_d;

        let mut ax = lerp(p1.azimuth_x, p2.azimuth_x, u);
        let mut ay = lerp(p1.azimuth_y, p2.azimuth_y, u);
        let alen = (ax * ax + ay * ay).sqrt();
        if alen > 1e-4 {
            ax /= alen;
            ay /= alen;
        } else {
            ax = 1.0;
            ay = 0.0;
        }

        out.push(SplineSample {
            x: cx,
            y: cy,
            tangent_x: if step_d > 1e-4 {
                (cx - prev_x) / step_d
            } else {
                fallback_tx
            },
            tangent_y: if step_d > 1e-4 {
                (cy - prev_y) / step_d
            } else {
                fallback_ty
            },
            arc_len: *cumulative_len,
            force: lerp(p1.force, p2.force, u),
            altitude: lerp(p1.altitude, p2.altitude, u),
            azimuth_x: ax,
            azimuth_y: ay,
            roll_angle: lerp_angle(p1.roll_angle, p2.roll_angle, u),
            speed_pt_per_sec: lerp(speed_start, speed_end, u),
        });
        prev_x = cx;
        prev_y = cy;
    }
}

/// Smooths tangents via central differences for `samples[start_idx..]` in-place.
pub fn recompute_tangents_range(samples: &mut [SplineSample], start_idx: usize) {
    let len = samples.len();
    if len < 2 || start_idx >= len {
        return;
    }
    for i in start_idx..len {
        let prev = samples[i.saturating_sub(1)];
        let next = samples[(i + 1).min(len - 1)];
        let dx = next.x - prev.x;
        let dy = next.y - prev.y;
        let d = (dx * dx + dy * dy).sqrt();
        if d > 1e-4 {
            samples[i].tangent_x = dx / d;
            samples[i].tangent_y = dy / d;
        }
    }
}

/// Resamples a sequence of filtered `StrokePoint`s via centripetal Catmull-Rom (`alpha = 0.5`)
/// using curvature-adaptive arc-length spacing (`0.75 pt` on sharp bends, `2.4 pt` on straight runs).
pub fn resample_catmull_rom_adaptive(points: &[StrokePoint]) -> Vec<SplineSample> {
    if points.is_empty() {
        return Vec::new();
    }
    let mut clean = Vec::with_capacity(points.len());
    let mut clean_raw = Vec::with_capacity(points.len());
    dedup_control_points_incremental(points, 0, &mut clean, &mut clean_raw);

    let mut out = Vec::with_capacity(clean.len() * 2 + 2);
    out.push(make_initial_sample(&clean));
    if clean.len() == 1 {
        return out;
    }

    let mut cumulative_len = 0.0f32;
    for seg_idx in 0..clean.len() - 1 {
        resample_segment_into(&clean, seg_idx, None, &mut out, &mut cumulative_len);
    }
    recompute_tangents_range(&mut out, 0);
    out
}

/// Resamples a sequence of filtered `StrokePoint`s via centripetal Catmull-Rom (`alpha = 0.5`)
/// at approximately `step_pt` fixed arc-length spacing.
pub fn resample_catmull_rom(points: &[StrokePoint], step_pt: f32) -> Vec<SplineSample> {
    if points.is_empty() {
        return Vec::new();
    }
    let step_pt = step_pt.clamp(0.2, 8.0);
    let mut clean = Vec::with_capacity(points.len());
    let mut clean_raw = Vec::with_capacity(points.len());
    dedup_control_points_incremental(points, 0, &mut clean, &mut clean_raw);

    let mut out = Vec::with_capacity(clean.len() * 4);
    out.push(make_initial_sample(&clean));
    if clean.len() == 1 {
        return out;
    }

    let mut cumulative_len = 0.0f32;
    for seg_idx in 0..clean.len() - 1 {
        resample_segment_into(&clean, seg_idx, Some(step_pt), &mut out, &mut cumulative_len);
    }
    recompute_tangents_range(&mut out, 0);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

    #[test]
    fn centripetal_catmull_rom_resamples_smoothly_without_cusps() {
        // Sharp corner / non-uniform spacing that breaks uniform Catmull-Rom with loops.
        let pts = vec![
            StrokePoint::from_input(NotatorInputSample {
                x: 0.0,
                y: 0.0,
                timestamp: 0.0,
                ..Default::default()
            }),
            StrokePoint::from_input(NotatorInputSample {
                x: 20.0,
                y: 0.0,
                timestamp: 0.01,
                ..Default::default()
            }),
            StrokePoint::from_input(NotatorInputSample {
                x: 20.5,
                y: 0.5,
                timestamp: 0.02,
                ..Default::default()
            }),
            StrokePoint::from_input(NotatorInputSample {
                x: 20.5,
                y: 25.0,
                timestamp: 0.03,
                ..Default::default()
            }),
        ];
        let resampled = resample_catmull_rom(&pts, DEFAULT_RESAMPLE_STEP_PT);
        assert!(resampled.len() > 40);
        // No overshoot cusp past x = 23pt or negative y < -2pt
        for s in &resampled {
            assert!(s.x.is_finite() && s.y.is_finite());
            assert!(s.x >= -1.0 && s.x <= 23.0, "unexpected x overshoot: {}", s.x);
            assert!(s.y >= -2.0 && s.y <= 26.0, "unexpected y overshoot: {}", s.y);
        }
        // Check spacing is bounded near DEFAULT_RESAMPLE_STEP_PT
        for w in resampled.windows(2) {
            let d = dist(w[0].x, w[0].y, w[1].x, w[1].y);
            assert!(d <= 1.25, "segment spacing too large: {d}");
        }
    }

    #[test]
    fn corner_aware_catmull_rom_keeps_w_legs_straight_without_s_bulges() {
        let verts = [
            (100.0f32, 100.0),
            (105.5, 114.0),
            (111.0, 103.5),
            (116.5, 114.0),
            (122.0, 100.0),
        ];
        let mut pts = Vec::new();
        let mut idx = 0usize;
        for leg in 0..4 {
            let a = verts[leg];
            let b = verts[leg + 1];
            for s in 0..12 {
                if leg > 0 && s == 0 {
                    continue;
                }
                let u = s as f32 / 11.0;
                pts.push(StrokePoint::from_input(NotatorInputSample {
                    x: a.0 + (b.0 - a.0) * u,
                    y: a.1 + (b.1 - a.1) * u,
                    timestamp: idx as f64 / 240.0,
                    force: 0.45,
                    ..Default::default()
                }));
                idx += 1;
            }
        }
        let resampled = resample_catmull_rom_adaptive(&pts);
        let mut max_err = 0.0f32;
        for sp in &resampled {
            let mut best = f32::MAX;
            for leg in 0..4 {
                let a = verts[leg];
                let b = verts[leg + 1];
                let dx = b.0 - a.0;
                let dy = b.1 - a.1;
                let t = (((sp.x - a.0) * dx + (sp.y - a.1) * dy) / (dx * dx + dy * dy))
                    .clamp(0.0, 1.0);
                let d = dist(sp.x, sp.y, a.0 + dx * t, a.1 + dy * t);
                best = best.min(d);
            }
            max_err = max_err.max(best);
        }
        assert!(
            max_err < 0.08,
            "Catmull-Rom produced corner S-bulge on straight 'w': max_err={max_err}"
        );
    }
}
