use crate::types::StrokePoint;

/// Default arc-length resampling interval in canvas points (~0.75 pt).
pub const DEFAULT_RESAMPLE_STEP_PT: f32 = 0.75;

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

/// Evaluates centripetal Catmull-Rom (`alpha = 0.5`) at parameter `u in [0, 1]` between `p1` and `p2`.
fn catmull_rom_centripetal(
    p0: (f32, f32),
    p1: (f32, f32),
    p2: (f32, f32),
    p3: (f32, f32),
    u: f32,
) -> (f32, f32) {
    // Centripetal knot spacing: dt_i = |P_{i+1} - P_i|^0.5 (prevents cusps & self-intersections).
    let eps = 1e-4f32;
    let t0 = 0.0f32;
    let t1 = t0 + dist(p0.0, p0.1, p1.0, p1.1).sqrt().max(eps);
    let t2 = t1 + dist(p1.0, p1.1, p2.0, p2.1).sqrt().max(eps);
    let t3 = t2 + dist(p2.0, p2.1, p3.0, p3.1).sqrt().max(eps);

    let t = lerp(t1, t2, u.clamp(0.0, 1.0));

    let lerp2 = |a: (f32, f32), b: (f32, f32), ta: f32, tb: f32| -> (f32, f32) {
        let denom = (tb - ta).max(eps);
        let w = (t - ta) / denom;
        (a.0 + (b.0 - a.0) * w, a.1 + (b.1 - a.1) * w)
    };

    let a1 = lerp2(p0, p1, t0, t1);
    let a2 = lerp2(p1, p2, t1, t2);
    let a3 = lerp2(p2, p3, t2, t3);

    let b1 = lerp2(a1, a2, t0, t2);
    let b2 = lerp2(a2, a3, t1, t3);

    lerp2(b1, b2, t1, t2)
}

/// Resamples a sequence of filtered `StrokePoint`s via centripetal Catmull-Rom (`alpha = 0.5`)
/// at approximately `step_pt` arc-length spacing.
pub fn resample_catmull_rom(points: &[StrokePoint], step_pt: f32) -> Vec<SplineSample> {
    if points.is_empty() {
        return Vec::new();
    }
    let step_pt = step_pt.clamp(0.2, 8.0);

    if points.len() == 1 {
        let p = points[0];
        return vec![SplineSample {
            x: p.x,
            y: p.y,
            tangent_x: p.azimuth_x,
            tangent_y: p.azimuth_y,
            arc_len: 0.0,
            force: p.force,
            altitude: p.altitude,
            azimuth_x: p.azimuth_x,
            azimuth_y: p.azimuth_y,
            roll_angle: p.roll_angle,
            speed_pt_per_sec: 0.0,
        }];
    }

    // Deduplicate near-identical consecutive points while preserving the last point.
    let mut clean: Vec<StrokePoint> = Vec::with_capacity(points.len());
    clean.push(points[0]);
    for &p in &points[1..points.len() - 1] {
        let prev = *clean.last().unwrap();
        if dist(prev.x, prev.y, p.x, p.y) >= 0.05 {
            clean.push(p);
        }
    }
    let last = *points.last().unwrap();
    if dist(clean.last().unwrap().x, clean.last().unwrap().y, last.x, last.y) >= 0.01
        || clean.len() == 1
    {
        clean.push(last);
    }

    let n = clean.len();
    let mut out = Vec::with_capacity(n * 4);
    let mut cumulative_len = 0.0f32;

    // Emit initial point
    let first = clean[0];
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

    out.push(SplineSample {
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
    });

    for i in 0..n - 1 {
        let p1 = clean[i];
        let p2 = clean[i + 1];

        // Reflected virtual phantom endpoints prevent endpoint distortion.
        let p0_xy = if i == 0 {
            (2.0 * p1.x - p2.x, 2.0 * p1.y - p2.y)
        } else {
            (clean[i - 1].x, clean[i - 1].y)
        };
        let p3_xy = if i + 2 >= n {
            (2.0 * p2.x - p1.x, 2.0 * p2.y - p1.y)
        } else {
            (clean[i + 2].x, clean[i + 2].y)
        };

        let chord = dist(p1.x, p1.y, p2.x, p2.y);
        if chord < 1e-4 {
            continue;
        }
        let dt = (p2.timestamp - p1.timestamp).max(1.0 / 240.0) as f32;
        let seg_speed = chord / dt;

        // Oversample lightly and emit samples at exact arc-length intervals.
        let subdivisions = ((chord / step_pt).ceil() as usize).clamp(1, 128);
        let mut prev_x = out.last().unwrap().x;
        let mut prev_y = out.last().unwrap().y;

        for s in 1..=subdivisions {
            let u = s as f32 / subdivisions as f32;
            let (cx, cy) = catmull_rom_centripetal(p0_xy, (p1.x, p1.y), (p2.x, p2.y), p3_xy, u);
            let step_d = dist(prev_x, prev_y, cx, cy);
            if step_d < 1e-4 && s < subdivisions {
                continue;
            }
            cumulative_len += step_d;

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
                    init_tx
                },
                tangent_y: if step_d > 1e-4 {
                    (cy - prev_y) / step_d
                } else {
                    init_ty
                },
                arc_len: cumulative_len,
                force: lerp(p1.force, p2.force, u),
                altitude: lerp(p1.altitude, p2.altitude, u),
                azimuth_x: ax,
                azimuth_y: ay,
                roll_angle: lerp_angle(p1.roll_angle, p2.roll_angle, u),
                speed_pt_per_sec: seg_speed,
            });
            prev_x = cx;
            prev_y = cy;
        }
    }

    // Smooth tangents using central differences so joins are visually seamless.
    if out.len() >= 2 {
        let len = out.len();
        for i in 0..len {
            let prev = out[i.saturating_sub(1)];
            let next = out[(i + 1).min(len - 1)];
            let dx = next.x - prev.x;
            let dy = next.y - prev.y;
            let d = (dx * dx + dy * dy).sqrt();
            if d > 1e-4 {
                out[i].tangent_x = dx / d;
                out[i].tangent_y = dy / d;
            }
        }
    }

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
}
