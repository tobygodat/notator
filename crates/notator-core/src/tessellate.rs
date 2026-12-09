use std::f32::consts::{FRAC_PI_2, PI};

use crate::spline::{DEFAULT_RESAMPLE_STEP_PT, SplineSample, resample_catmull_rom};
use crate::types::{NotatorInkVertex, NotatorRect, NotatorToolKind, StrokePoint, StrokeStyle};

/// Extra analytic anti-aliasing feather width in canvas points beyond the nominal ink edge.
const AA_FEATHER_PT: f32 = 0.75;

/// Output of stroke tessellation: flat triangle list + tight bounding box.
#[derive(Debug, Clone, Default)]
pub struct TessellatedStroke {
    pub vertices: Vec<NotatorInkVertex>,
    pub bounds: NotatorRect,
}

#[derive(Debug, Clone, Copy)]
struct RibProfile {
    /// Half-width along the stroke normal in points (core ink radius).
    half_width: f32,
    /// Alpha multiplier [0..1].
    alpha: f32,
    /// Pencil paper-tooth grain intensity [0..1].
    grain: f32,
    /// Unit ribbon cross-axis direction (normal for round brushes, nib axis for chisel/calligraphy).
    axis_x: f32,
    axis_y: f32,
}

fn evaluate_rib(
    sample: SplineSample,
    style: StrokeStyle,
    progress_from_end_pt: f32,
    is_finished: bool,
) -> RibProfile {
    let base_r = (style.width_pt * 0.5).max(0.2);
    let nx = -sample.tangent_y;
    let ny = sample.tangent_x;
    let p_sens = style.pressure_sensitivity.clamp(0.0, 1.0);
    let t_sens = style.tilt_sensitivity.clamp(0.0, 1.0);

    // Normalized pressure around 0.5 nominal midpoint.
    let f = sample.force.clamp(0.05, 1.5);
    // Tilt factor: 0 when vertical (pi/2), 1 when flat (0 rad).
    let tilt = (1.0 - (sample.altitude / FRAC_PI_2).clamp(0.0, 1.0)) * t_sens;
    let speed_norm = (sample.speed_pt_per_sec / 1200.0).clamp(0.0, 1.0);

    match style.tool {
        NotatorToolKind::FountainPen => {
            // Strong pressure-to-width variance + calligraphic nib aspect rotated by azimuth + barrel roll.
            let pressure_scale = (1.0 - p_sens) + p_sens * (0.32 + 1.35 * f.powf(0.85));
            let nib_angle = sample.azimuth_y.atan2(sample.azimuth_x)
                + sample.roll_angle
                + std::f32::consts::FRAC_PI_4;
            let nib_x = nib_angle.cos();
            let nib_y = nib_angle.sin();
            // Projection of nib broad edge onto stroke normal gives calligraphy thick/thin modulation.
            let cross_align = (nib_x * nx + nib_y * ny).abs();
            let aspect_scale = 0.50 + 0.65 * cross_align;

            // Subtle velocity lift taper near the end of finished strokes.
            let mut taper = 1.0f32;
            if is_finished && progress_from_end_pt < 10.0 && sample.speed_pt_per_sec > 180.0 {
                let tail_t = (progress_from_end_pt / 10.0).clamp(0.0, 1.0);
                let vel_k = ((sample.speed_pt_per_sec - 180.0) / 900.0).clamp(0.0, 0.75);
                taper = 1.0 - vel_k * (1.0 - tail_t);
            }

            let half_width = (base_r * pressure_scale * aspect_scale * taper).max(0.2);
            RibProfile {
                half_width,
                alpha: style.color[3],
                grain: 0.0,
                axis_x: nx,
                axis_y: ny,
            }
        }
        NotatorToolKind::Ballpoint => {
            // Subtle pressure response, crisp dense line, slight velocity thinning.
            let pressure_scale = (1.0 - p_sens) + p_sens * (0.82 + 0.34 * f);
            let vel_thin = 1.0 - 0.14 * speed_norm;
            let half_width = (base_r * pressure_scale * vel_thin).max(0.2);
            let alpha_mod = (0.88 + 0.12 * f.min(1.0)) * style.color[3];
            RibProfile {
                half_width,
                alpha: alpha_mod.clamp(0.0, 1.0),
                grain: 0.0,
                axis_x: nx,
                axis_y: ny,
            }
        }
        NotatorToolKind::Monoline => RibProfile {
            half_width: base_r,
            alpha: style.color[3],
            grain: 0.0,
            axis_x: nx,
            axis_y: ny,
        },
        NotatorToolKind::Pencil => {
            // Tilting widens tip into graphite shading swath and increases paper-tooth grain.
            let pressure_scale = (1.0 - p_sens) + p_sens * (0.65 + 0.65 * f);
            let shading_widen = 1.0 + tilt * 2.4;
            let half_width = (base_r * pressure_scale * shading_widen).max(0.25);
            let grain = (0.45 + 0.45 * tilt + 0.15 * (1.0 - f.min(1.0))).clamp(0.25, 1.0);
            let alpha = (style.color[3] * (0.42 + 0.48 * f.min(1.0)) * (1.0 - 0.25 * tilt))
                .clamp(0.12, 1.0);
            RibProfile {
                half_width,
                alpha,
                grain,
                axis_x: nx,
                axis_y: ny,
            }
        }
        NotatorToolKind::Highlighter => {
            // Flat chisel tip oriented by azimuth + Pencil Pro barrel roll (or ~70 deg default).
            let chisel_angle =
                sample.azimuth_y.atan2(sample.azimuth_x) + sample.roll_angle + FRAC_PI_2 * 0.78;
            let cx = chisel_angle.cos();
            let cy = chisel_angle.sin();
            // Ensure consistent handedness with stroke normal so quads never twist/bowtie.
            let dot = cx * nx + cy * ny;
            let (ax, ay) = if dot.abs() < 0.25 {
                (nx, ny)
            } else if dot < 0.0 {
                (-cx, -cy)
            } else {
                (cx, cy)
            };
            RibProfile {
                half_width: base_r.max(2.0),
                alpha: style.color[3],
                grain: 0.0,
                axis_x: ax,
                axis_y: ay,
            }
        }
        NotatorToolKind::EraserStroke
        | NotatorToolKind::EraserPrecision
        | NotatorToolKind::Lasso => RibProfile {
            half_width: base_r,
            alpha: style.color[3],
            grain: 0.0,
            axis_x: nx,
            axis_y: ny,
        },
    }
}

fn push_tri(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    a: NotatorInkVertex,
    b: NotatorInkVertex,
    c: NotatorInkVertex,
) {
    bounds.include_point(a.x, a.y);
    bounds.include_point(b.x, b.y);
    bounds.include_point(c.x, c.y);
    out.push(a);
    out.push(b);
    out.push(c);
}

fn make_vertex(
    pos: (f32, f32),
    uv: (f32, f32),
    color: [f32; 4],
    alpha: f32,
    edge_dist: f32,
    grain: f32,
) -> NotatorInkVertex {
    NotatorInkVertex {
        x: pos.0,
        y: pos.1,
        u: uv.0,
        v: uv.1,
        r: color[0],
        g: color[1],
        b: color[2],
        a: alpha,
        edge_dist,
        grain,
    }
}

fn emit_disc(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    sample: SplineSample,
    rib: RibProfile,
    color: [f32; 4],
    segments: usize,
) {
    let outer_r = rib.half_width + AA_FEATHER_PT;
    let center = make_vertex(
        (sample.x, sample.y),
        (sample.arc_len, 0.0),
        color,
        rib.alpha,
        rib.half_width,
        rib.grain,
    );
    let mut prev = None;
    for i in 0..=segments {
        let theta = (i as f32 / segments as f32) * 2.0 * PI;
        let cos_t = theta.cos();
        let sin_t = theta.sin();
        let v = make_vertex(
            (sample.x + cos_t * outer_r, sample.y + sin_t * outer_r),
            (sample.arc_len, 1.0),
            color,
            rib.alpha,
            -AA_FEATHER_PT,
            rib.grain,
        );
        if let Some(p) = prev {
            push_tri(out, bounds, center, p, v);
        }
        prev = Some(v);
    }
}

fn emit_semicircle_cap(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    sample: SplineSample,
    rib: RibProfile,
    color: [f32; 4],
    dir: (f32, f32),
    segments: usize,
) {
    let outer_r = rib.half_width + AA_FEATHER_PT;
    let base_angle = rib.axis_y.atan2(rib.axis_x);
    let center = make_vertex(
        (sample.x, sample.y),
        (sample.arc_len, 0.0),
        color,
        rib.alpha,
        rib.half_width,
        rib.grain,
    );
    // Choose sign so semicircle points along `dir`.
    let mid_test = base_angle + FRAC_PI_2;
    let sign = if mid_test.cos() * dir.0 + mid_test.sin() * dir.1 >= 0.0 {
        1.0
    } else {
        -1.0
    };
    let mut prev = None;
    for i in 0..=segments {
        let theta = base_angle + sign * (i as f32 / segments as f32) * PI;
        let v = make_vertex(
            (sample.x + theta.cos() * outer_r, sample.y + theta.sin() * outer_r),
            (sample.arc_len, 1.0),
            color,
            rib.alpha,
            -AA_FEATHER_PT,
            rib.grain,
        );
        if let Some(p) = prev {
            push_tri(out, bounds, center, p, v);
        }
        prev = Some(v);
    }
}

/// Tessellates a full stroke (`points` + `style`) into flat GPU triangle-list `NotatorInkVertex`s.
pub fn tessellate_stroke(
    points: &[StrokePoint],
    style: StrokeStyle,
    is_finished: bool,
) -> TessellatedStroke {
    let samples = resample_catmull_rom(points, DEFAULT_RESAMPLE_STEP_PT);
    tessellate_samples(&samples, style, is_finished)
}

/// Tessellates pre-resampled spline points into a flat triangle list.
pub fn tessellate_samples(
    samples: &[SplineSample],
    style: StrokeStyle,
    is_finished: bool,
) -> TessellatedStroke {
    if samples.is_empty() {
        return TessellatedStroke {
            vertices: Vec::new(),
            bounds: NotatorRect::EMPTY,
        };
    }

    let total_len = samples.last().map_or(0.0, |s| s.arc_len);
    let mut vertices = Vec::with_capacity(samples.len() * 12 + 48);
    let mut bounds = NotatorRect::EMPTY;

    if samples.len() == 1 {
        let rib = evaluate_rib(samples[0], style, 0.0, is_finished);
        emit_disc(&mut vertices, &mut bounds, samples[0], rib, style.color, 12);
        return TessellatedStroke { vertices, bounds };
    }

    let ribs: Vec<RibProfile> = samples
        .iter()
        .map(|&s| evaluate_rib(s, style, (total_len - s.arc_len).max(0.0), is_finished))
        .collect();

    // Start cap (round for pen/monoline/pencil; flat chisel for highlighter)
    if style.tool != NotatorToolKind::Highlighter {
        emit_semicircle_cap(
            &mut vertices,
            &mut bounds,
            samples[0],
            ribs[0],
            style.color,
            (-samples[0].tangent_x, -samples[0].tangent_y),
            8,
        );
    }

    // Build ribbon with centerline vertex + left/right outer AA vertices (4 triangles per segment).
    // Centerline vertex carries `edge_dist = +half_width` and outer edges carry `edge_dist = -AA_FEATHER_PT`,
    // giving exact linear signed distance interpolation across the entire stroke cross-section!
    for i in 0..samples.len() - 1 {
        let s0 = samples[i];
        let s1 = samples[i + 1];
        let r0 = ribs[i];
        let r1 = ribs[i + 1];

        let outer0 = r0.half_width + AA_FEATHER_PT;
        let outer1 = r1.half_width + AA_FEATHER_PT;

        let c0 = make_vertex(
            (s0.x, s0.y),
            (s0.arc_len, 0.0),
            style.color,
            r0.alpha,
            r0.half_width,
            r0.grain,
        );
        let l0 = make_vertex(
            (s0.x + r0.axis_x * outer0, s0.y + r0.axis_y * outer0),
            (s0.arc_len, 1.0),
            style.color,
            r0.alpha,
            -AA_FEATHER_PT,
            r0.grain,
        );
        let ri0 = make_vertex(
            (s0.x - r0.axis_x * outer0, s0.y - r0.axis_y * outer0),
            (s0.arc_len, -1.0),
            style.color,
            r0.alpha,
            -AA_FEATHER_PT,
            r0.grain,
        );

        let c1 = make_vertex(
            (s1.x, s1.y),
            (s1.arc_len, 0.0),
            style.color,
            r1.alpha,
            r1.half_width,
            r1.grain,
        );
        let l1 = make_vertex(
            (s1.x + r1.axis_x * outer1, s1.y + r1.axis_y * outer1),
            (s1.arc_len, 1.0),
            style.color,
            r1.alpha,
            -AA_FEATHER_PT,
            r1.grain,
        );
        let ri1 = make_vertex(
            (s1.x - r1.axis_x * outer1, s1.y - r1.axis_y * outer1),
            (s1.arc_len, -1.0),
            style.color,
            r1.alpha,
            -AA_FEATHER_PT,
            r1.grain,
        );

        // Left half quad
        push_tri(&mut vertices, &mut bounds, c0, l0, l1);
        push_tri(&mut vertices, &mut bounds, c0, l1, c1);
        // Right half quad
        push_tri(&mut vertices, &mut bounds, c0, c1, ri1);
        push_tri(&mut vertices, &mut bounds, c0, ri1, ri0);
    }

    // End cap
    if style.tool != NotatorToolKind::Highlighter {
        let last_idx = samples.len() - 1;
        emit_semicircle_cap(
            &mut vertices,
            &mut bounds,
            samples[last_idx],
            ribs[last_idx],
            style.color,
            (samples[last_idx].tangent_x, samples[last_idx].tangent_y),
            8,
        );
    }

    TessellatedStroke { vertices, bounds }
}

/// Tessellates ephemeral predicted samples anchored seamlessly onto the last 2 committed active points.
pub fn tessellate_predicted_tail(
    anchor_tail: &[StrokePoint],
    predicted: &[StrokePoint],
    style: StrokeStyle,
) -> TessellatedStroke {
    if predicted.is_empty() || anchor_tail.is_empty() {
        return TessellatedStroke {
            vertices: Vec::new(),
            bounds: NotatorRect::EMPTY,
        };
    }
    let anchor_start = anchor_tail.len().saturating_sub(2);
    let mut combined = Vec::with_capacity(2 + predicted.len());
    combined.extend_from_slice(&anchor_tail[anchor_start..]);
    combined.extend_from_slice(predicted);
    tessellate_stroke(&combined, style, false)
}

/// Computes the exact rendered width at each stroke point (used for vector PDF export).
pub fn compute_pdf_point_widths(points: &[StrokePoint], style: StrokeStyle) -> Vec<(f32, f32, f32)> {
    let samples = resample_catmull_rom(points, 1.5);
    let total_len = samples.last().map_or(0.0, |s| s.arc_len);
    samples
        .into_iter()
        .map(|s| {
            let rib = evaluate_rib(s, style, (total_len - s.arc_len).max(0.0), true);
            (s.x, s.y, rib.half_width * 2.0)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

    fn sample_line(force: f32, altitude: f32, roll: f32) -> Vec<StrokePoint> {
        (0..15)
            .map(|i| {
                StrokePoint::from_input(NotatorInputSample {
                    x: 10.0 + i as f32 * 4.0,
                    y: 20.0,
                    timestamp: i as f64 / 240.0,
                    force,
                    altitude,
                    azimuth_x: 1.0,
                    azimuth_y: 0.0,
                    roll_angle: roll,
                    ..Default::default()
                })
            })
            .collect()
    }

    #[test]
    fn all_five_brushes_produce_valid_triangle_lists_and_expected_physics() {
        let tools = [
            NotatorToolKind::FountainPen,
            NotatorToolKind::Ballpoint,
            NotatorToolKind::Monoline,
            NotatorToolKind::Pencil,
            NotatorToolKind::Highlighter,
        ];
        for tool in tools {
            let style = StrokeStyle {
                tool,
                width_pt: if tool == NotatorToolKind::Highlighter {
                    16.0
                } else {
                    3.0
                },
                color: [0.1, 0.1, 0.1, if tool == NotatorToolKind::Highlighter { 0.32 } else { 1.0 }],
                pressure_sensitivity: 0.85,
                tilt_sensitivity: 0.8,
            };
            let tess = tessellate_stroke(&sample_line(0.8, 0.7, 0.3), style, true);
            assert!(!tess.vertices.is_empty(), "empty vertices for {tool:?}");
            assert_eq!(tess.vertices.len() % 3, 0, "must be triangle list for {tool:?}");
            assert!(!tess.bounds.is_empty());
            for v in &tess.vertices {
                assert!(v.x.is_finite() && v.y.is_finite() && v.edge_dist.is_finite());
            }
            if tool == NotatorToolKind::Pencil {
                assert!(tess.vertices.iter().any(|v| v.grain > 0.3));
            } else {
                assert!(tess.vertices.iter().all(|v| v.grain == 0.0));
            }
        }

        // Fountain pen pressure variance: heavy pressure wider than light pressure.
        let fp_style = StrokeStyle {
            tool: NotatorToolKind::FountainPen,
            width_pt: 3.0,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 1.0,
            tilt_sensitivity: 0.5,
        };
        let light = tessellate_stroke(&sample_line(0.15, FRAC_PI_2, 0.0), fp_style, true);
        let heavy = tessellate_stroke(&sample_line(1.0, FRAC_PI_2, 0.0), fp_style, true);
        assert!(heavy.bounds.height() > light.bounds.height() * 1.4);

        // Pencil tilt widens shading swath.
        let pencil_style = StrokeStyle {
            tool: NotatorToolKind::Pencil,
            width_pt: 2.5,
            color: [0.2, 0.2, 0.2, 1.0],
            pressure_sensitivity: 0.5,
            tilt_sensitivity: 1.0,
        };
        let upright = tessellate_stroke(&sample_line(0.6, FRAC_PI_2, 0.0), pencil_style, true);
        let tilted = tessellate_stroke(&sample_line(0.6, 0.25, 0.0), pencil_style, true);
        assert!(tilted.bounds.height() > upright.bounds.height() * 1.6);
    }
}
