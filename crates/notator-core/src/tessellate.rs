use std::f32::consts::PI;
#[cfg(test)]
use std::f32::consts::FRAC_PI_2;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::spline::{
    CLEAN_MIN_DIST_PT, SplineSample, dedup_at_scale,
    make_initial_sample, recompute_tangents_range, resample_at_scale, resample_segment_into,
};
use crate::types::{NotatorInkVertex, NotatorRect, NotatorToolKind, StrokePoint, StrokeStyle};

/// Extra analytic anti-aliasing feather width in canvas points beyond the nominal ink edge.
/// Matched identically by `InkShaders.swift`: `sd = edge_dist - length(uv) * (edge_dist + 0.75)`.
pub const AA_FEATHER_PT: f32 = 0.75;

/// Output of stroke tessellation: flat triangle list + tight bounding box.
#[derive(Debug, Clone, Default)]
pub struct TessellatedStroke {
    pub vertices: Vec<NotatorInkVertex>,
    pub bounds: NotatorRect,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct RibProfile {
    /// Core radius after taper, before the optional nib transform.
    half_width: f32,
    /// Spatially smoothed pre-taper half-width carried forward for O(tail) incremental parity.
    base_half_width: f32,
    /// Alpha multiplier [0..1].
    alpha: f32,
    /// Pencil paper-tooth grain intensity [0..1].
    grain: f32,
    /// Unit ribbon cross-axis perpendicular to travel.
    axis_x: f32,
    axis_y: f32,
    nib: Option<FountainNib>,
}

/// Columns of the nib transform are perpendicular. Store Q = A Aᵀ so a
/// normal n maps to its point of tangency Qn / sqrt(n·Qn) on the ellipse.
#[derive(Debug, Clone, Copy)]
struct FountainNib {
    xx: f32,
    xy: f32,
    yy: f32,
    area_scale: f32,
}

impl FountainNib {
    fn new(major: f32, minor: f32, sin: f32, cos: f32) -> Self {
        let delta = major * major - minor * minor;
        Self {
            xx: minor * minor + delta * cos * cos,
            xy: delta * sin * cos,
            yy: minor * minor + delta * sin * sin,
            area_scale: major * minor,
        }
    }

    fn support(self, nx: f32, ny: f32) -> (f32, f32, f32) {
        let x = self.xx * nx + self.xy * ny;
        let y = self.xy * nx + self.yy * ny;
        let radius = (nx * x + ny * y).max(1e-8).sqrt();
        (x / radius, y / radius, radius)
    }
}

impl RibProfile {
    fn cross_axis(self) -> (f32, f32, f32) {
        if let Some(nib) = self.nib {
            nib.support(self.axis_x, self.axis_y)
        } else {
            (self.axis_x, self.axis_y, 1.0)
        }
    }
}

/// Snapshot of the last real contact for starting the predicted continuation.
#[derive(Debug, Clone, Copy)]
pub(crate) struct PredictedTailAnchor {
    pub prev_clean: Option<StrokePoint>,
    pub last_clean: StrokePoint,
    pub last_sample: SplineSample,
    pub last_rib: RibProfile,
    pub single_point_active: bool,
}

#[inline]
fn cap_segments_for_radius(half_width: f32) -> usize {
    if half_width <= 3.0 {
        8
    } else if half_width <= 8.0 {
        10
    } else {
        14
    }
}

/// Pen nib pressure response. Graphite has its own transfer curve.
#[inline]
fn perceptual_pressure(force: f32) -> f32 {
    let f = force.clamp(0.01, 1.5);
    let f_pow = f.powf(0.82);
    let k_pow = 0.30_f32.powf(0.82);
    ((f_pow / (f_pow + k_pow)) * (1.0 + k_pow)).clamp(0.0, 1.12)
}

#[inline]
fn evaluate_exit_taper(
    sample: SplineSample,
    style: StrokeStyle,
    progress_from_end_pt: f32,
    is_finished: bool,
) -> f32 {
    if !is_finished {
        return 1.0;
    }
    let sharpness = style.tilt_sensitivity.clamp(0.0, 1.0);
    match style.tool {
        NotatorToolKind::FountainPen
            if progress_from_end_pt < 10.0 && sample.speed_pt_per_sec > 120.0 =>
        {
            let tail_t = (progress_from_end_pt / 10.0).clamp(0.0, 1.0);
            let u = 1.0 - tail_t;
            let max_taper = 0.34 + 0.50 * sharpness;
            let vel_k = ((sample.speed_pt_per_sec - 120.0) / 820.0).clamp(0.0, max_taper);
            1.0 - vel_k * u * u
        }
        NotatorToolKind::BrushPen
            if progress_from_end_pt < 13.0 && sample.speed_pt_per_sec > 90.0 =>
        {
            let tail_t = (progress_from_end_pt / 13.0).clamp(0.0, 1.0);
            let u = 1.0 - tail_t;
            let max_taper = 0.44 + 0.44 * sharpness;
            let vel_k = ((sample.speed_pt_per_sec - 90.0) / 760.0).clamp(0.0, max_taper);
            1.0 - vel_k * u * u
        }
        NotatorToolKind::Ballpoint
            if progress_from_end_pt < 6.0 && sample.speed_pt_per_sec > 120.0 =>
        {
            let tail_t = (progress_from_end_pt / 6.0).clamp(0.0, 1.0);
            let u = 1.0 - tail_t;
            let max_taper = 0.20 + 0.34 * sharpness;
            let vel_k = ((sample.speed_pt_per_sec - 120.0) / 760.0).clamp(0.0, max_taper);
            1.0 - vel_k * u * u
        }
        _ => 1.0,
    }
}

#[inline]
fn width_smooth_length_pt(tool: NotatorToolKind) -> f32 {
    match tool {
        NotatorToolKind::FountainPen => 2.2,
        NotatorToolKind::BrushPen => 2.6,
        NotatorToolKind::Ballpoint => 2.0,
        NotatorToolKind::Pencil => 2.4,
        _ => 0.0,
    }
}

fn fountain_axes(sharpness: f32) -> (f32, f32) {
    (1.10 + 0.15 * sharpness, 0.80 - 0.34 * sharpness)
}

fn dynamics_scale(style: StrokeStyle) -> f32 {
    if style.pen_v2 { style.capture_scale() } else { 1.0 }
}

fn evaluate_rib(
    sample: SplineSample,
    style: StrokeStyle,
    progress_from_end_pt: f32,
    is_finished: bool,
    prev_base_half_width: Option<f32>,
    step_arc_len: f32,
) -> RibProfile {
    let base_r = (style.width_pt * 0.5).max(0.2);
    let nx = -sample.tangent_y;
    let ny = sample.tangent_x;
    let p_sens = style.pressure_sensitivity.clamp(0.0, 1.0);
    let t_sens = style.tilt_sensitivity.clamp(0.0, 1.0);

    let scale = dynamics_scale(style);
    let sample = SplineSample {
        speed_pt_per_sec: sample.speed_pt_per_sec * scale,
        arc_len: sample.arc_len * scale,
        ..sample
    };
    let mut nib = None;
    let speed_norm = (sample.speed_pt_per_sec / 1200.0).clamp(0.0, 1.0);

    let (raw_base_hw, alpha, grain, axis_x, axis_y) = match style.tool {
        NotatorToolKind::FountainPen => {
            let (sin, cos) = (0.733 + sample.roll_angle).sin_cos();
            let pressure_scale = if style.pen_v2 {
                // Project the ellipse onto the path normal *after* smoothing load.
                // The nib turns with the hand, without dragging old widths around a loop.
                let (major, minor) = fountain_axes(t_sens);
                nib = Some(FountainNib::new(major, minor, sin, cos));
                let f = sample.force.clamp(0.0, 2.0);
                1.0 + p_sens * 1.70 * (f / (f + 0.50) - 0.5)
            } else {
                let cross_align = (cos * nx + sin * ny).abs();
                let contrast = 0.24 + 0.34 * t_sens;
                let aspect = (1.0 - 0.62 * contrast) + contrast * cross_align;
                let load = (1.0 - p_sens) + p_sens * (0.28 + 1.32 * perceptual_pressure(sample.force));
                load * aspect
            };

            // Subtle velocity crispness on brisk strokes + graceful fast entry lead-in.
            let vel_crisp = 1.0 - 0.10 * speed_norm;
            let entry_taper = if sample.arc_len < 3.5 && sample.speed_pt_per_sec > 160.0 {
                let u = (sample.arc_len / 3.5).clamp(0.0, 1.0);
                let max_in = 0.14 + 0.20 * t_sens;
                let vel_k = ((sample.speed_pt_per_sec - 160.0) / 680.0).clamp(0.0, max_in);
                1.0 - vel_k * (1.0 - u) * (1.0 - u)
            } else {
                1.0
            };

            let hw = (base_r * pressure_scale * vel_crisp * entry_taper).max(0.2);
            (hw, style.color[3], 0.0, nx, ny)
        }
        NotatorToolKind::BrushPen => {
            // Lush, velvety GoodNotes/Noteful-grade brush pen: wide expressive pressure swell,
            // crisp pointed entry/exit tapers controlled by Tip Sharpness, 100% solid opaque ink.
            let pressure_scale = (1.0 - p_sens) + p_sens * (0.20 + 1.65 * perceptual_pressure(sample.force));
            let vel_thin = 1.0 - 0.14 * speed_norm;
            let entry_len = 3.0 + 3.0 * t_sens;
            let entry_taper = if sample.arc_len < entry_len && sample.speed_pt_per_sec > 110.0 {
                let u = (sample.arc_len / entry_len).clamp(0.0, 1.0);
                let max_in = 0.22 + 0.28 * t_sens;
                let vel_k = ((sample.speed_pt_per_sec - 110.0) / 650.0).clamp(0.0, max_in);
                1.0 - vel_k * (1.0 - u) * (1.0 - u)
            } else {
                1.0
            };
            let hw = (base_r * pressure_scale * vel_thin * entry_taper).max(0.2);
            (hw, style.color[3], 0.0, nx, ny)
        }
        NotatorToolKind::Ballpoint => {
            // Tidy, confident gel/ballpoint feel: restrained pressure nuance, slight velocity
            // crispness, and 100% solid dense ink so overlapping letter loops never form dark knots.
            let pressure_scale = (1.0 - p_sens) + p_sens * (0.82 + 0.30 * perceptual_pressure(sample.force));
            let vel_thin = 1.0 - 0.10 * speed_norm;
            let entry_taper = if sample.arc_len < 2.0 && sample.speed_pt_per_sec > 200.0 {
                let u = (sample.arc_len / 2.0).clamp(0.0, 1.0);
                let vel_k = ((sample.speed_pt_per_sec - 200.0) / 800.0).clamp(0.0, 0.16);
                1.0 - vel_k * (1.0 - u) * (1.0 - u)
            } else {
                1.0
            };
            let hw = (base_r * pressure_scale * vel_thin * entry_taper).max(0.2);
            (hw, style.color[3], 0.0, nx, ny)
        }
        NotatorToolKind::Monoline => (base_r, style.color[3], 0.0, nx, ny),
        NotatorToolKind::Pencil => {
            // UIKit sends 0.5 for normal writing. Pressure deposits more lead before
            // it changes the footprint. Pencil uses the response slot for lead softness.
            let force = sample.force.clamp(0.0, 2.0);
            let load = force / (force + 0.48);
            let softness = p_sens;
            let shade = graphite_shade(sample.altitude, t_sens);
            let hw = base_r * (0.76 + 0.38 * load + 0.10 * softness);
            let alpha = (0.10 + 0.93 * load + 0.20 * softness).min(0.96)
                * (1.0 - 0.42 * shade) * style.color[3];
            let grain = 0.4 + 0.35 * softness + 0.25 * shade;
            (hw.max(0.25), alpha, grain, nx, ny)
        }
        // A chisel tied to azimuth can flip sides when the path turns parallel to it.
        // Keep a constant swath perpendicular to travel, with flat cuts only at the ends.
        NotatorToolKind::Highlighter => (base_r.max(2.0), style.color[3], 0.0, nx, ny),
        NotatorToolKind::EraserStroke
        | NotatorToolKind::EraserPrecision
        | NotatorToolKind::EraserLayer
        | NotatorToolKind::Lasso => (base_r, style.color[3], 0.0, nx, ny),
    };

    // Gradient-adaptive spatial exponential width smoothing eliminates quantization/estimation
    // beading on steady plateaus while collapsing lag on intentional pressure ramps.
    // Purely depends on `(prev_base_half_width, raw_base_hw, step_arc_len)` so incremental and
    // full tessellation stay bit-for-bit identical.
    let base_tau = width_smooth_length_pt(style.tool);
    let base_half_width = if base_tau > 0.0
        && let Some(prev_hw) = prev_base_half_width
    {
        let ds = step_arc_len.max(0.0) * scale;
        let rel_grad = (raw_base_hw - prev_hw).abs() / base_r.max(0.2);
        let ramp = ((rel_grad - 0.03) / 0.14).clamp(0.0, 1.0);
        let tau = base_tau * (1.0 - 0.90 * ramp * ramp);
        let alpha_w = 1.0 - (-ds / tau.max(0.08)).exp();
        (prev_hw + alpha_w * (raw_base_hw - prev_hw)).max(0.2)
    } else {
        raw_base_hw
    };

    let exit_taper = evaluate_exit_taper(sample, style, progress_from_end_pt * scale, is_finished);
    let half_width = (base_half_width * exit_taper).max(0.18);

    RibProfile {
        nib,
        half_width,
        base_half_width,
        alpha,
        grain,
        axis_x,
        axis_y,
    }
}

#[inline]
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

#[inline]
fn make_vertex(
    pos: (f32, f32),
    uv: (f32, f32),
    color: [f32; 4],
    alpha: f32,
    half_width: f32,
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
        edge_dist: half_width,
        grain,
    }
}

/// Emits one 2-triangle (6-vertex) ribbon quad between consecutive ribs `(s0, r0)` and `(s1, r1)`.
/// `uv = (0, ±1)` so `length(uv) == abs(v)` matches caps/discs/joins seamlessly in the SDF shader:
/// `sd = edge_dist - length(uv) * (edge_dist + AA_FEATHER_PT)`.
#[inline]
fn emit_ribbon_quad(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    s0: SplineSample,
    r0: RibProfile,
    s1: SplineSample,
    r1: RibProfile,
    color: [f32; 4],
) {
    let outer0 = r0.half_width + AA_FEATHER_PT;
    let outer1 = r1.half_width + AA_FEATHER_PT;

    let (x0, y0, _) = r0.cross_axis();
    let (x1, y1, _) = r1.cross_axis();
    let l0 = make_vertex(
        (s0.x + x0 * outer0, s0.y + y0 * outer0),
        (0.0, 1.0),
        color,
        r0.alpha,
        r0.half_width,
        r0.grain,
    );
    let ri0 = make_vertex(
        (s0.x - x0 * outer0, s0.y - y0 * outer0),
        (0.0, -1.0),
        color,
        r0.alpha,
        r0.half_width,
        r0.grain,
    );
    let l1 = make_vertex(
        (s1.x + x1 * outer1, s1.y + y1 * outer1),
        (0.0, 1.0),
        color,
        r1.alpha,
        r1.half_width,
        r1.grain,
    );
    let ri1 = make_vertex(
        (s1.x - x1 * outer1, s1.y - y1 * outer1),
        (0.0, -1.0),
        color,
        r1.alpha,
        r1.half_width,
        r1.grain,
    );

    bounds.include_point(l0.x, l0.y);
    bounds.include_point(ri0.x, ri0.y);
    bounds.include_point(l1.x, l1.y);
    bounds.include_point(ri1.x, ri1.y);

    out.push(l0);
    out.push(ri0);
    out.push(ri1);
    out.push(l0);
    out.push(ri1);
    out.push(l1);
}

// Ordinary writing angles keep the point of the lead on the paper. Lowering
// the barrel from 52 to 17 degrees gradually brings its side into contact.
fn graphite_shade(altitude: f32, sensitivity: f32) -> f32 {
    let t = ((0.91 - altitude) / 0.61).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t) * sensitivity
}

fn graphite_axes(shade: f32) -> (f32, f32) {
    (1.0 + 2.2 * shade, 1.0 + 0.30 * shade)
}

/// Sweep an elliptical contact patch along one spline segment. In nib space
/// the ellipse is a unit disc and the segment lies on the u axis. Metal
/// integrates its footprint over the segment, including both partial ends.
/// Adjacent segments add optical depth without a shared miter or cap.
fn emit_graphite(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    samples: [SplineSample; 2],
    ribs: [RibProfile; 2],
    style: StrokeStyle,
) {
    let [a, b] = samples;
    let [ra, rb] = ribs;
    let shade = graphite_shade((a.altitude + b.altitude) * 0.5, style.tilt_sensitivity);
    // The soft perimeter extends past the selected writing width.
    let radius = (ra.half_width + rb.half_width) * 0.5 * 1.28;
    let (major_scale, minor_scale) = graphite_axes(shade);
    let major = radius * major_scale;
    let minor = radius * minor_scale;
    let ax = a.azimuth_x + b.azimuth_x;
    let ay = a.azimuth_y + b.azimuth_y;
    let norm = (ax * ax + ay * ay).sqrt();
    let (cx, cy) = if norm > 1e-4 { (ax / norm, ay / norm) } else { (1.0, 0.0) };
    let dx = b.x - a.x;
    let dy = b.y - a.y;
    let along = (dx * cx + dy * cy) / major;
    let across = (dy * cx - dx * cy) / minor;
    let len = (along * along + across * across).sqrt();
    let (tx, ty) = if len > 1e-5 { (along / len, across / len) } else { (1.0, 0.0) };
    let extent = 1.0 + 0.5 * len;
    let corner = |u: f32, v: f32| {
        let x = (u * tx - v * ty) * major;
        let y = (u * ty + v * tx) * minor;
        make_vertex(
            ((a.x + b.x) * 0.5 + cx * x - cy * y, (a.y + b.y) * 0.5 + cy * x + cx * y),
            (u, v), style.color, (ra.alpha + rb.alpha) * 0.5, extent, (ra.grain + rb.grain) * 0.5,
        )
    };
    // Include the neighboring subpixel samples used for fine strokes at fit width.
    let pad = 0.5 / minor;
    let u = extent + pad;
    let v = 1.0 + pad;
    let quad = [corner(-u, v), corner(-u, -v), corner(u, -v), corner(u, v)];
    for v in quad {
        bounds.include_point(v.x, v.y);
    }
    out.extend_from_slice(&[quad[0], quad[1], quad[2], quad[0], quad[2], quad[3]]);
}

fn emit_disc(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    sample: SplineSample,
    rib: RibProfile,
    style: StrokeStyle,
) {
    if style.tool == NotatorToolKind::Pencil {
        return emit_graphite(out, bounds, [sample; 2], [rib; 2], style);
    }
    let color = style.color;
    // A stationary tap has no travel direction. Stamp the rolled nib directly.
    let (radius, major, minor, sin, cos) = if style.pen_v2 && style.tool == NotatorToolKind::FountainPen {
        let (major, minor) = fountain_axes(style.tilt_sensitivity);
        let (sin, cos) = (0.733 + sample.roll_angle).sin_cos();
        (rib.base_half_width, major, minor, sin, cos)
    } else {
        (rib.half_width, 1.0, 1.0, 0.0, 1.0)
    };
    let segments = cap_segments_for_radius(radius * major) * 2;
    let outer_r = radius + AA_FEATHER_PT;
    let center = make_vertex(
        (sample.x, sample.y),
        (0.0, 0.0),
        color,
        rib.alpha,
        radius,
        rib.grain,
    );
    let mut prev = None;
    for i in 0..=segments {
        let theta = (i as f32 / segments as f32) * 2.0 * PI;
        let (sin_t, cos_t) = theta.sin_cos();
        let dx = cos_t * outer_r * major;
        let dy = sin_t * outer_r * minor;
        let v = make_vertex(
            (sample.x + cos * dx - sin * dy, sample.y + sin * dx + cos * dy),
            (cos_t, sin_t),
            color,
            rib.alpha,
            radius,
            rib.grain,
        );
        if let Some(p) = prev {
            push_tri(out, bounds, center, p, v);
        }
        prev = Some(v);
    }
}

fn needs_round_caps(tool: NotatorToolKind) -> bool {
    !matches!(tool, NotatorToolKind::Highlighter | NotatorToolKind::Pencil)
}

fn emit_semicircle_cap(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    sample: SplineSample,
    rib: RibProfile,
    color: [f32; 4],
    dir: (f32, f32),
) -> usize {
    let segments = cap_segments_for_radius(rib.half_width);
    let outer_r = rib.half_width + AA_FEATHER_PT;
    let (ax, ay, radius) = rib.cross_axis();
    // The conjugate radius lies along travel and preserves the ellipse area.
    let cap_depth = rib.nib.map_or(1.0, |nib| nib.area_scale / radius);
    let start_len = out.len();
    // A fan from the rim keeps one unbroken edge against the ribbon. A
    // center vertex on this seam can leave a single uncovered pixel after
    // the GPU snaps the three vertices to its subpixel grid.
    let rim = |i: usize| {
        let (u, v) = if i == segments {
            (0.0, -1.0)
        } else {
            (i as f32 / segments as f32 * PI).sin_cos()
        };
        let depth = u * cap_depth;
        make_vertex(
            (
                sample.x + (ax * v + dir.0 * depth) * outer_r,
                sample.y + (ay * v + dir.1 * depth) * outer_r,
            ),
            (u, v), color, rib.alpha, rib.half_width, rib.grain,
        )
    };
    let first = rim(0);
    let mut prev = rim(1);
    for i in 2..=segments {
        let next = rim(i);
        push_tri(out, bounds, first, prev, next);
        prev = next;
    }
    out.len() - start_len
}

#[derive(Debug, Clone, Copy)]
enum JointMode {
    Smooth(f32, f32),
    Split {
        d_in: (f32, f32),
        d_out: (f32, f32),
    },
}

#[inline]
fn segment_dir_len(s0: SplineSample, s1: SplineSample) -> ((f32, f32), f32) {
    let dx = s1.x - s0.x;
    let dy = s1.y - s0.y;
    let d = (dx * dx + dy * dy).sqrt();
    if d > 1e-4 {
        ((dx / d, dy / d), d)
    } else {
        ((s0.tangent_x, s0.tangent_y), 0.0)
    }
}

/// Classifies joint `idx` along a round-nib stroke as either `Smooth` (shared mitered normal)
/// or `Split` (segment-aligned ribs + outer round join fan) to prevent inner-edge quad folding,
/// bowties, and sharp spikes at letter corners and retraced stems.
#[inline]
fn classify_round_joint(samples: &[SplineSample], ribs: &[RibProfile], idx: usize) -> JointMode {
    let n = samples.len();
    if idx == 0 {
        let (d_out, _) = segment_dir_len(samples[0], samples[1]);
        return JointMode::Smooth(-d_out.1, d_out.0);
    }
    if idx + 1 >= n {
        let (d_in, _) = segment_dir_len(samples[n - 2], samples[n - 1]);
        return JointMode::Smooth(-d_in.1, d_in.0);
    }
    let (d_in, len_in) = segment_dir_len(samples[idx - 1], samples[idx]);
    let (d_out, len_out) = segment_dir_len(samples[idx], samples[idx + 1]);
    let dot = (d_in.0 * d_out.0 + d_in.1 * d_out.1).clamp(-1.0, 1.0);
    let outer = (ribs[idx].half_width + AA_FEATHER_PT) * if ribs[idx].nib.is_some() { 1.25 } else { 1.0 };
    let min_len = len_in.min(len_out);

    let must_split = if dot < 0.92 {
        true
    } else {
        let tan_half = ((1.0 - dot) / (1.0 + dot).max(1e-4)).max(0.0).sqrt();
        outer * tan_half > min_len * 0.72
    };
    if must_split {
        return JointMode::Split { d_in, d_out };
    }

    let tx = d_in.0 + d_out.0;
    let ty = d_in.1 + d_out.1;
    let td = (tx * tx + ty * ty).sqrt();
    if td > 1e-4 {
        JointMode::Smooth(-ty / td, tx / td)
    } else {
        JointMode::Split { d_in, d_out }
    }
}

/// Emits a zero-overlap outer round-join triangle fan spanning the exterior corner angle
/// between incoming direction `d_in` and outgoing direction `d_out`.
fn emit_round_join(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    sample: SplineSample,
    rib: RibProfile,
    color: [f32; 4],
    d_in: (f32, f32),
    d_out: (f32, f32),
) {
    let dot = (d_in.0 * d_out.0 + d_in.1 * d_out.1).clamp(-1.0, 1.0);
    let theta = dot.acos();
    if theta < 1e-3 {
        return;
    }
    let cross = d_in.0 * d_out.1 - d_in.1 * d_out.0;
    let n_in = (-d_in.1, d_in.0);
    if cross.abs() < 1e-4 && dot < 0.0 {
        let cap_rib = RibProfile {
            axis_x: n_in.0,
            axis_y: n_in.1,
            ..rib
        };
        emit_semicircle_cap(out, bounds, sample, cap_rib, color, d_in);
        return;
    }

    let (start_angle, sweep) = if cross > 0.0 {
        ((-n_in.1).atan2(-n_in.0), theta)
    } else {
        (n_in.1.atan2(n_in.0), -theta)
    };
    let segments = ((theta / (PI / 8.0)).ceil() as usize).clamp(2, 10);
    let outer_r = rib.half_width + AA_FEATHER_PT;
    let center = make_vertex(
        (sample.x, sample.y),
        (0.0, 0.0),
        color,
        rib.alpha,
        rib.half_width,
        rib.grain,
    );
    let mut prev = None;
    for s in 0..=segments {
        let frac = s as f32 / segments as f32;
        let local_ang = frac * theta;
        let ang = start_angle + sweep * frac;
        let (ny, nx) = ang.sin_cos();
        let (x, y, _) = rib.nib.map_or((nx, ny, 1.0), |nib| nib.support(nx, ny));
        let v = make_vertex(
            (sample.x + x * outer_r, sample.y + y * outer_r),
            (local_ang.sin(), local_ang.cos()),
            color,
            rib.alpha,
            rib.half_width,
            rib.grain,
        );
        if let Some(p) = prev {
            push_tri(out, bounds, center, p, v);
        }
        prev = Some(v);
    }
}

/// Emits segment `i` (`samples[i] -> samples[i+1]`) plus any round corner join at `samples[i+1]`.
#[inline]
fn emit_stroke_segment(
    out: &mut Vec<NotatorInkVertex>,
    bounds: &mut NotatorRect,
    samples: &[SplineSample],
    ribs: &[RibProfile],
    i: usize,
    style: StrokeStyle,
) {
    if style.tool == NotatorToolKind::Pencil {
        // Keep a short contact legible as the initial dot turns into a line.
        // The moving footprint supplies the other half of the starting dose.
        if i == 0 && samples[0].arc_len == 0.0 {
            let mut contact = ribs[0];
            contact.alpha = 1.0 - (1.0 - contact.alpha).sqrt();
            emit_disc(out, bounds, samples[0], contact, style);
        }
        return emit_graphite(
            out, bounds, [samples[i], samples[i + 1]], [ribs[i], ribs[i + 1]], style,
        );
    }
    let (d_seg, _) = segment_dir_len(samples[i], samples[i + 1]);
    let n_seg = (-d_seg.1, d_seg.0);

    let j0 = classify_round_joint(samples, ribs, i);
    let j1 = classify_round_joint(samples, ribs, i + 1);

    let (ax0, ay0) = match j0 {
        JointMode::Smooth(nx, ny) => (nx, ny),
        JointMode::Split { .. } => n_seg,
    };
    let (ax1, ay1) = match j1 {
        JointMode::Smooth(nx, ny) => (nx, ny),
        JointMode::Split { .. } => n_seg,
    };

    let r0 = RibProfile {
        axis_x: ax0,
        axis_y: ay0,
        ..ribs[i]
    };
    let r1 = RibProfile {
        axis_x: ax1,
        axis_y: ay1,
        ..ribs[i + 1]
    };
    emit_ribbon_quad(out, bounds, samples[i], r0, samples[i + 1], r1, style.color);

    if i + 1 < samples.len() - 1
        && let JointMode::Split { d_in, d_out } = j1
    {
        emit_round_join(out, bounds, samples[i + 1], ribs[i + 1], style.color, d_in, d_out);
    }
}

// Renderers can skip frames or alternate between two GPU buffers. Keep
// enough recent edits for both and fall back to a full copy for older ones.
#[derive(Debug, Clone, Default)]
struct MeshHistory {
    changes: [(u64, usize); 16],
    latest: usize,
}

impl MeshHistory {
    fn record(&mut self, unchanged: usize) {
        // Tokens must not alias across strokes, pages or different bridges.
        static NEXT: AtomicU64 = AtomicU64::new(1);
        self.latest = (self.latest + 1) % self.changes.len();
        self.changes[self.latest] = (NEXT.fetch_add(1, Ordering::Relaxed), unchanged);
    }

    fn since(&self, token: u64, count: usize) -> (u64, usize) {
        let current = self.changes[self.latest].0;
        let mut prefix = count;
        if token != 0 {
            for age in 0..self.changes.len() {
                let idx = (self.latest + self.changes.len() - age) % self.changes.len();
                let (revision, unchanged) = self.changes[idx];
                if revision == token {
                    return (current, prefix);
                }
                prefix = prefix.min(unchanged);
            }
        }
        (current, 0)
    }
}

/// Persistent incremental tessellator for an active in-progress stroke.
///
/// Maintains deduplicated control points, spline samples, rib profiles, and flat GPU vertices
/// so `append_points` runs in `O(batch)` and late estimation patches run in `O(tail)` while
/// producing bit-for-bit identical output to `tessellate_stroke`.
#[derive(Debug, Clone)]
pub(crate) struct IncrementalTessellator {
    history: MeshHistory,
    style: StrokeStyle,
    clean: Vec<StrokePoint>,
    clean_raw_indices: Vec<usize>,
    /// For each clean segment `i` in `0..clean.len()-1`, the index in `samples` of its first
    /// emitted sample (immediately after `clean[i]`).
    seg_sample_start: Vec<usize>,
    /// For each emitted spline segment `i` in `0..samples.len()-1`, the vertex offset in `vertices`
    /// right before segment `i` (and its trailing join at `i+1`).
    sample_vert_start: Vec<usize>,
    samples: Vec<SplineSample>,
    ribs: Vec<RibProfile>,
    vertices: Vec<NotatorInkVertex>,
    bounds: NotatorRect,
}

impl IncrementalTessellator {
    pub fn new(style: StrokeStyle, first_point: StrokePoint) -> Self {
        let mut tess = Self {
            history: MeshHistory::default(),
            style,
            clean: Vec::with_capacity(64),
            clean_raw_indices: Vec::with_capacity(64),
            seg_sample_start: Vec::with_capacity(64),
            sample_vert_start: Vec::with_capacity(128),
            samples: Vec::with_capacity(128),
            ribs: Vec::with_capacity(128),
            vertices: Vec::with_capacity(1024),
            bounds: NotatorRect::EMPTY,
        };
        tess.reset_and_rebuild(&[first_point]);
        tess
    }

    #[inline]
    pub fn vertices(&self) -> &[NotatorInkVertex] {
        &self.vertices
    }

    pub fn unchanged_prefix(&self, revision: u64) -> (u64, usize) {
        self.history.since(revision, self.vertices.len())
    }

    #[inline]
    pub fn bounds(&self) -> NotatorRect {
        self.bounds
    }

    #[inline]
    pub fn is_single_point(&self) -> bool {
        self.clean.len() <= 1
    }

    pub fn tail_anchor(&self) -> Option<PredictedTailAnchor> {
        let last_clean = *self.clean.last()?;
        let last_sample = *self.samples.last()?;
        let last_rib = *self.ribs.last()?;
        let prev_clean = if self.clean.len() >= 2 {
            Some(self.clean[self.clean.len() - 2])
        } else {
            None
        };
        Some(PredictedTailAnchor {
            prev_clean,
            last_clean,
            last_sample,
            last_rib,
            single_point_active: self.samples.len() == 1,
        })
    }

    /// Rebuilds the entire active mesh from `raw_points`, reusing existing Vec allocations.
    pub fn reset_and_rebuild(&mut self, raw_points: &[StrokePoint]) {
        self.clean.clear();
        self.clean_raw_indices.clear();
        dedup_at_scale(raw_points, 0, &mut self.clean, &mut self.clean_raw_indices, self.style.capture_scale());
        self.rebuild_from_segment(0, false);
    }

    /// Incrementally tessellates points newly appended to `raw_points[old_raw_len..]`.
    /// Returns the tight dirty bounding box of the newly modified tail.
    pub fn append_points(&mut self, raw_points: &[StrokePoint], old_raw_len: usize) -> NotatorRect {
        let old_clean_len = self.clean.len();
        let prev_first = if old_clean_len == 1 {
            self.clean.first().copied()
        } else {
            None
        };
        let old_bounds = self.bounds;
        let added = dedup_at_scale(
            raw_points,
            old_raw_len,
            &mut self.clean,
            &mut self.clean_raw_indices,
            self.style.capture_scale(),
        );
        if added == 0 {
            if self.clean.len() == 1 && self.clean.first().copied() != prev_first {
                let new_bounds = self.rebuild_from_segment(0, false);
                return old_bounds.union(new_bounds);
            }
            return NotatorRect::EMPTY;
        }
        if old_clean_len <= 1 {
            return old_bounds.union(self.rebuild_from_segment(0, false));
        }
        // Only segment `old_clean_len - 2` had its Catmull-Rom `p3` phantom endpoint replaced.
        let rebuild_seg = old_clean_len - 2;
        self.rebuild_from_segment(rebuild_seg, false)
    }

    /// Rebuilds the spline controls affected by estimated Pencil attributes or live smoothing.
    pub fn rebuild_from_raw_index(
        &mut self,
        raw_points: &[StrokePoint],
        min_raw_idx: usize,
    ) -> NotatorRect {
        let old_bounds = self.bounds;
        if self.clean.len() < 2 || min_raw_idx <= self.clean_raw_indices[1] {
            self.reset_and_rebuild(raw_points);
            return old_bounds.union(self.bounds);
        }
        // Find the first deduplicated control point at or after `min_raw_idx`.
        let first_clean_idx = match self.clean_raw_indices.binary_search(&min_raw_idx) {
            Ok(i) | Err(i) => i,
        };
        let keep_clean = first_clean_idx.min(self.clean.len());
        let start_raw = if keep_clean > 0 {
            self.clean_raw_indices[keep_clean - 1] + 1
        } else {
            0
        };
        self.clean.truncate(keep_clean);
        self.clean_raw_indices.truncate(keep_clean);
        dedup_at_scale(
            raw_points,
            start_raw,
            &mut self.clean,
            &mut self.clean_raw_indices,
            self.style.capture_scale(),
        );
        if self.clean.len() <= 1 {
            return self.rebuild_from_segment(0, false);
        }
        // Control point `c` affects segments `c - 2` (as `p3`), `c - 1` (as `p2`), `c` (as `p1`),
        // and `c + 1` (as `p0`), so start rebuilding at `keep_clean.saturating_sub(2)`.
        let rebuild_seg = keep_clean.saturating_sub(2);
        self.rebuild_from_segment(rebuild_seg, false)
    }

    /// Re-tessellates segments `rebuild_seg .. clean.len()-1` in place (`O(tail)`).
    fn rebuild_from_segment(&mut self, rebuild_seg: usize, is_finished: bool) -> NotatorRect {
        if self.clean.is_empty() {
            self.history.record(0);
            self.seg_sample_start.clear();
            self.sample_vert_start.clear();
            self.samples.clear();
            self.ribs.clear();
            self.vertices.clear();
            self.bounds = NotatorRect::EMPTY;
            return NotatorRect::EMPTY;
        }

        if self.clean.len() == 1 {
            self.history.record(0);
            self.seg_sample_start.clear();
            self.sample_vert_start.clear();
            self.samples.clear();
            self.ribs.clear();
            self.vertices.clear();
            self.bounds = NotatorRect::EMPTY;

            let s0 = make_initial_sample(&self.clean);
            let r0 = evaluate_rib(s0, self.style, 0.0, is_finished, None, 0.0);
            self.samples.push(s0);
            self.ribs.push(r0);
            emit_disc(&mut self.vertices, &mut self.bounds, s0, r0, self.style);
            return self.bounds;
        }

        let can_incremental = !is_finished
            && rebuild_seg >= 1
            && self.samples.len() >= 2
            && rebuild_seg < self.seg_sample_start.len()
            && self.seg_sample_start[rebuild_seg] >= 2
            && self.seg_sample_start[rebuild_seg] - 2 < self.sample_vert_start.len();

        if !can_incremental {
            self.history.record(0);
            // Full rebuild reusing existing Vec capacities.
            self.seg_sample_start.clear();
            self.sample_vert_start.clear();
            self.samples.clear();
            self.ribs.clear();
            self.vertices.clear();
            self.bounds = NotatorRect::EMPTY;

            self.samples.push(make_initial_sample(&self.clean));
            let mut cumulative_len = 0.0f32;
            for seg_idx in 0..self.clean.len() - 1 {
                self.seg_sample_start.push(self.samples.len());
                resample_segment_into(
                    &self.clean,
                    seg_idx,
                    None,
                    &mut self.samples,
                    &mut cumulative_len,
                );
            }
            recompute_tangents_range(&mut self.samples, 0);

            let total_len = self.samples.last().map_or(0.0, |s| s.arc_len);
            let mut prev_base_hw: Option<f32> = None;
            let mut prev_arc = 0.0f32;
            for &s in &self.samples {
                let rem = if is_finished {
                    (total_len - s.arc_len).max(0.0)
                } else {
                    0.0
                };
                let rib = evaluate_rib(
                    s,
                    self.style,
                    rem,
                    is_finished,
                    prev_base_hw,
                    s.arc_len - prev_arc,
                );
                prev_base_hw = Some(rib.base_half_width);
                prev_arc = s.arc_len;
                self.ribs.push(rib);
            }

            if needs_round_caps(self.style.tool) {
                let (d0, _) = segment_dir_len(self.samples[0], self.samples[1]);
                let start_rib = RibProfile {
                    axis_x: -d0.1,
                    axis_y: d0.0,
                    ..self.ribs[0]
                };
                emit_semicircle_cap(
                    &mut self.vertices,
                    &mut self.bounds,
                    self.samples[0],
                    start_rib,
                    self.style.color,
                    (-d0.0, -d0.1),
                );
            }

            for i in 0..self.samples.len() - 1 {
                self.sample_vert_start.push(self.vertices.len());
                emit_stroke_segment(
                    &mut self.vertices,
                    &mut self.bounds,
                    &self.samples,
                    &self.ribs,
                    i,
                    self.style,
                );
            }

            if needs_round_caps(self.style.tool) {
                let last_idx = self.samples.len() - 1;
                let (d_end, _) = segment_dir_len(self.samples[last_idx - 1], self.samples[last_idx]);
                let end_rib = RibProfile {
                    axis_x: -d_end.1,
                    axis_y: d_end.0,
                    ..self.ribs[last_idx]
                };
                emit_semicircle_cap(
                    &mut self.vertices,
                    &mut self.bounds,
                    self.samples[last_idx],
                    end_rib,
                    self.style.color,
                    d_end,
                );
            }

            return self.bounds;
        }

        // Incremental tail rebuild: `samples[..sample_trunc]` and segments `0..anchor-1` stay intact.
        let sample_trunc = self.seg_sample_start[rebuild_seg];
        debug_assert!(sample_trunc >= 2);
        let anchor = sample_trunc - 1;
        let mut cumulative_len = self.samples[anchor].arc_len;

        self.seg_sample_start.truncate(rebuild_seg);
        self.samples.truncate(sample_trunc);
        self.ribs.truncate(anchor);
        let trunc_seg = anchor - 1;
        self.history.record(self.sample_vert_start[trunc_seg]);
        self.vertices.truncate(self.sample_vert_start[trunc_seg]);
        self.sample_vert_start.truncate(trunc_seg);

        for seg_idx in rebuild_seg..self.clean.len() - 1 {
            self.seg_sample_start.push(self.samples.len());
            resample_segment_into(
                &self.clean,
                seg_idx,
                None,
                &mut self.samples,
                &mut cumulative_len,
            );
        }
        recompute_tangents_range(&mut self.samples, anchor);

        let mut prev_base_hw = if anchor > 0 {
            Some(self.ribs[anchor - 1].base_half_width)
        } else {
            None
        };
        let mut prev_arc = if anchor > 0 {
            self.samples[anchor - 1].arc_len
        } else {
            0.0
        };
        for &s in &self.samples[anchor..] {
            let rib = evaluate_rib(
                s,
                self.style,
                0.0,
                false,
                prev_base_hw,
                s.arc_len - prev_arc,
            );
            prev_base_hw = Some(rib.base_half_width);
            prev_arc = s.arc_len;
            self.ribs.push(rib);
        }

        let mut tail_dirty = NotatorRect::EMPTY;
        for i in trunc_seg..(self.samples.len() - 1) {
            self.sample_vert_start.push(self.vertices.len());
            emit_stroke_segment(
                &mut self.vertices,
                &mut tail_dirty,
                &self.samples,
                &self.ribs,
                i,
                self.style,
            );
        }

        if needs_round_caps(self.style.tool) {
            let last_idx = self.samples.len() - 1;
            let (d_end, _) = segment_dir_len(self.samples[last_idx - 1], self.samples[last_idx]);
            let end_rib = RibProfile {
                axis_x: -d_end.1,
                axis_y: d_end.0,
                ..self.ribs[last_idx]
            };
            emit_semicircle_cap(
                &mut self.vertices,
                &mut tail_dirty,
                self.samples[last_idx],
                end_rib,
                self.style.color,
                d_end,
            );
        }

        self.bounds = self.bounds.union(tail_dirty);
        tail_dirty
    }

    /// Finalizes the active stroke into a committed `TessellatedStroke` with `is_finished = true`
    /// in O(tail) time (re-evaluating only the final velocity lift taper) and moves the vertex
    /// buffer out with zero full-stroke re-tessellation.
    pub fn finalize_into_committed(mut self) -> TessellatedStroke {
        let taper_window = match self.style.tool {
            NotatorToolKind::FountainPen => 10.0,
            NotatorToolKind::BrushPen => 13.0,
            NotatorToolKind::Ballpoint => 6.0,
            _ => 0.0,
        };
        if taper_window > 0.0 && self.samples.len() >= 2 {
            let total_len = self.samples.last().unwrap().arc_len;
            let mut taper_start = self.samples.len();
            while taper_start > 0
                && (total_len - self.samples[taper_start - 1].arc_len) * dynamics_scale(self.style) < taper_window
            {
                taper_start -= 1;
            }
            if taper_start <= 1 {
                // Entire stroke is shorter than taper window: re-emit start cap + quads + end cap cleanly.
                self.rebuild_from_segment(0, true);
            } else if taper_start < self.samples.len() {
                let mut prev_base_hw = Some(self.ribs[taper_start - 1].base_half_width);
                let mut prev_arc = self.samples[taper_start - 1].arc_len;
                for k in taper_start..self.samples.len() {
                    let s = self.samples[k];
                    let rem = (total_len - s.arc_len).max(0.0);
                    let rib = evaluate_rib(
                        s,
                        self.style,
                        rem,
                        true,
                        prev_base_hw,
                        s.arc_len - prev_arc,
                    );
                    prev_base_hw = Some(rib.base_half_width);
                    prev_arc = s.arc_len;
                    self.ribs[k] = rib;
                }
                let trunc_seg = taper_start - 1;
                self.vertices.truncate(self.sample_vert_start[trunc_seg]);
                self.sample_vert_start.truncate(trunc_seg);
                let mut dummy = NotatorRect::EMPTY;
                for i in trunc_seg..(self.samples.len() - 1) {
                    self.sample_vert_start.push(self.vertices.len());
                    emit_stroke_segment(
                        &mut self.vertices,
                        &mut dummy,
                        &self.samples,
                        &self.ribs,
                        i,
                        self.style,
                    );
                }
                let last_idx = self.samples.len() - 1;
                let (d_end, _) = segment_dir_len(self.samples[last_idx - 1], self.samples[last_idx]);
                let end_rib = RibProfile {
                    axis_x: -d_end.1,
                    axis_y: d_end.0,
                    ..self.ribs[last_idx]
                };
                emit_semicircle_cap(
                    &mut self.vertices,
                    &mut dummy,
                    self.samples[last_idx],
                    end_rib,
                    self.style.color,
                    d_end,
                );
            }
        }

        // Exact tight bounding box for committed spatial indexing.
        let mut bounds = NotatorRect::EMPTY;
        for v in &self.vertices {
            bounds.include_point(v.x, v.y);
        }
        // Release Vec doubling slack once on pen-lift commit (never on the 240Hz hot path).
        self.vertices.shrink_to_fit();
        TessellatedStroke {
            vertices: self.vertices,
            bounds,
        }
    }
}

/// Tessellates a full stroke (`points` + `style`) into flat GPU triangle-list `NotatorInkVertex`s
/// using curvature-adaptive resampling, 2-triangle ribbon quads, and clean round corner joins.
pub fn tessellate_stroke(
    points: &[StrokePoint],
    style: StrokeStyle,
    is_finished: bool,
) -> TessellatedStroke {
    let samples = resample_at_scale(points, None, style.capture_scale());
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
    let mut vertices = Vec::with_capacity(samples.len() * 6 + 48);
    let mut bounds = NotatorRect::EMPTY;

    if samples.len() == 1 {
        let rib = evaluate_rib(samples[0], style, 0.0, is_finished, None, 0.0);
        emit_disc(&mut vertices, &mut bounds, samples[0], rib, style);
        return TessellatedStroke { vertices, bounds };
    }

    let mut ribs = Vec::with_capacity(samples.len());
    let mut prev_base_hw: Option<f32> = None;
    let mut prev_arc = 0.0f32;
    for &s in samples {
        let rib = evaluate_rib(
            s,
            style,
            (total_len - s.arc_len).max(0.0),
            is_finished,
            prev_base_hw,
            s.arc_len - prev_arc,
        );
        prev_base_hw = Some(rib.base_half_width);
        prev_arc = s.arc_len;
        ribs.push(rib);
    }

    // Pencil sweeps include their own ends. Highlighter ends are flat.
    if needs_round_caps(style.tool) {
        let (d0, _) = segment_dir_len(samples[0], samples[1]);
        let start_rib = RibProfile {
            axis_x: -d0.1,
            axis_y: d0.0,
            ..ribs[0]
        };
        emit_semicircle_cap(
            &mut vertices,
            &mut bounds,
            samples[0],
            start_rib,
            style.color,
            (-d0.0, -d0.1),
        );
    }

    for i in 0..samples.len() - 1 {
        emit_stroke_segment(&mut vertices, &mut bounds, samples, &ribs, i, style);
    }

    // End cap
    if needs_round_caps(style.tool) {
        let last_idx = samples.len() - 1;
        let (d_end, _) = segment_dir_len(samples[last_idx - 1], samples[last_idx]);
        let end_rib = RibProfile {
            axis_x: -d_end.1,
            axis_y: d_end.0,
            ..ribs[last_idx]
        };
        emit_semicircle_cap(
            &mut vertices,
            &mut bounds,
            samples[last_idx],
            end_rib,
            style.color,
            d_end,
        );
    }

    TessellatedStroke { vertices, bounds }
}

/// Reusable scratch buffers for zero-allocation predicted tail tessellation at 120–240Hz.
#[derive(Debug, Default)]
pub(crate) struct PredictedTailScratch {
    local_clean: Vec<StrokePoint>,
    samples: Vec<SplineSample>,
    ribs: Vec<RibProfile>,
}

impl PredictedTailScratch {
    pub fn new() -> Self {
        Self {
            local_clean: Vec::with_capacity(16),
            samples: Vec::with_capacity(64),
            ribs: Vec::with_capacity(64),
        }
    }

    pub fn shrink_if_oversized(&mut self) {
        self.local_clean.clear();
        if self.local_clean.capacity() > 64 {
            self.local_clean.shrink_to(64);
        }
        self.samples.clear();
        if self.samples.capacity() > 256 {
            self.samples.shrink_to(256);
        }
        self.ribs.clear();
        if self.ribs.capacity() > 256 {
            self.ribs.shrink_to(256);
        }
    }
}

/// Tessellates ephemeral predicted samples into `out_vertices` (reusing `scratch` and `out_vertices`
/// capacities for zero steady-state allocations). Only integrate motion beyond the last real sample.
pub(crate) fn tessellate_predicted_tail_into(
    anchor: PredictedTailAnchor,
    predicted: &[StrokePoint],
    style: StrokeStyle,
    scratch: &mut PredictedTailScratch,
    out_vertices: &mut Vec<NotatorInkVertex>,
) -> NotatorRect {
    out_vertices.clear();
    if predicted.is_empty() {
        return NotatorRect::EMPTY;
    }

    scratch.local_clean.clear();
    if let Some(prev) = anchor.prev_clean {
        scratch.local_clean.push(prev);
    }
    let join_clean_idx = scratch.local_clean.len();
    scratch.local_clean.push(anchor.last_clean);

    let min_d2 = (CLEAN_MIN_DIST_PT / style.capture_scale()).powi(2);
    for &p in predicted {
        let prev = *scratch.local_clean.last().unwrap();
        let dx = p.x - prev.x;
        let dy = p.y - prev.y;
        if dx * dx + dy * dy >= min_d2 {
            scratch.local_clean.push(p);
        }
    }

    if scratch.local_clean.len() <= join_clean_idx + 1 {
        return NotatorRect::EMPTY;
    }

    scratch.samples.clear();
    scratch.samples.push(anchor.last_sample);
    let mut cumulative_len = anchor.last_sample.arc_len;
    for seg_idx in join_clean_idx..scratch.local_clean.len() - 1 {
        resample_segment_into(
            &scratch.local_clean,
            seg_idx,
            None,
            &mut scratch.samples,
            &mut cumulative_len,
        );
    }

    if scratch.samples.len() < 2 {
        return NotatorRect::EMPTY;
    }

    // Preserve active tip tangent for C1 continuity; if active was a single dot, orient forward.
    if anchor.single_point_active {
        recompute_tangents_range(&mut scratch.samples, 0);
    } else {
        recompute_tangents_range(&mut scratch.samples, 1);
    }

    scratch.ribs.clear();
    if anchor.single_point_active {
        scratch
            .ribs
            .push(evaluate_rib(scratch.samples[0], style, 0.0, false, None, 0.0));
    } else {
        // Exact bit-for-bit match with active stroke's last ribbon rib -> zero gap/kink/width jump.
        scratch.ribs.push(anchor.last_rib);
    }
    let mut prev_base_width = scratch.ribs[0].base_half_width;
    let mut prev_arc = scratch.samples[0].arc_len;
    for &sample in &scratch.samples[1..] {
        let rib = evaluate_rib(
            sample, style, 0.0, false, Some(prev_base_width), sample.arc_len - prev_arc,
        );
        prev_base_width = rib.base_half_width;
        prev_arc = sample.arc_len;
        scratch.ribs.push(rib);
    }

    let mut bounds = NotatorRect::EMPTY;

    if style.tool == NotatorToolKind::Pencil {
        for i in 0..scratch.samples.len() - 1 {
            emit_graphite(
                out_vertices, &mut bounds,
                [scratch.samples[i], scratch.samples[i + 1]],
                [scratch.ribs[i], scratch.ribs[i + 1]], style,
            );
        }
        return bounds;
    }

    if style.tool == NotatorToolKind::Highlighter {
        if !anchor.single_point_active {
            let incoming = (anchor.last_sample.tangent_x, anchor.last_sample.tangent_y);
            let (outgoing, _) = segment_dir_len(scratch.samples[0], scratch.samples[1]);
            emit_round_join(
                out_vertices, &mut bounds, anchor.last_sample, anchor.last_rib,
                style.color, incoming, outgoing,
            );
        }
        for i in 0..scratch.samples.len() - 1 {
            emit_stroke_segment(out_vertices, &mut bounds, &scratch.samples, &scratch.ribs, i, style);
        }
        return bounds;
    }

    // Emit ONLY forward continuation quads (no start cap, no overlap over [n-2..n-1]).
    for i in 0..scratch.samples.len() - 1 {
        emit_ribbon_quad(
            out_vertices,
            &mut bounds,
            scratch.samples[i],
            scratch.ribs[i],
            scratch.samples[i + 1],
            scratch.ribs[i + 1],
            style.color,
        );
    }

    let last_idx = scratch.samples.len() - 1;
    emit_semicircle_cap(
        out_vertices,
        &mut bounds,
        scratch.samples[last_idx],
        scratch.ribs[last_idx],
        style.color,
        (
            scratch.samples[last_idx].tangent_x,
            scratch.samples[last_idx].tangent_y,
        ),
    );

    bounds
}

/// Build a predicted continuation without repainting the initial contact.
pub(crate) fn tessellate_predicted_tail_from_anchor(
    anchor: PredictedTailAnchor,
    predicted: &[StrokePoint],
    style: StrokeStyle,
) -> TessellatedStroke {
    let mut scratch = PredictedTailScratch::default();
    let mut vertices = Vec::new();
    let bounds =
        tessellate_predicted_tail_into(anchor, predicted, style, &mut scratch, &mut vertices);
    TessellatedStroke { vertices, bounds }
}

/// Tessellates ephemeral predicted samples anchored cleanly onto `anchor_tail`'s last point
/// with zero overlapping triangles over `[n-2..n-1]` and zero start cap.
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
    let mut tess = IncrementalTessellator::new(style, anchor_tail[anchor_start]);
    if anchor_tail.len() > anchor_start + 1 {
        tess.append_points(&anchor_tail[anchor_start..], 1);
    }
    let Some(anchor) = tess.tail_anchor() else {
        return TessellatedStroke::default();
    };
    tessellate_predicted_tail_from_anchor(anchor, predicted, style)
}

/// Variable stroke widths in paper points for vector clients.
pub fn compute_pdf_point_widths(points: &[StrokePoint], style: StrokeStyle) -> Vec<(f32, f32, f32)> {
    pdf_stroke(points, style).0
}

/// Project the tilted lead onto the stroke normal for a vector PDF. Use
/// one mean opacity per stroke so overlapping round line caps don't bead.
pub(crate) fn pdf_stroke(points: &[StrokePoint], style: StrokeStyle) -> (Vec<(f32, f32, f32)>, f32) {
    let samples = resample_at_scale(points, Some(1.5), style.capture_scale());
    let total_len = samples.last().map_or(0.0, |s| s.arc_len);
    let mut prev_base_hw: Option<f32> = None;
    let mut prev_arc = 0.0f32;
    let mut alpha = 0.0;
    let count = samples.len().max(1) as f32;
    let line = samples
        .into_iter()
        .map(|s| {
            let rib = evaluate_rib(
                s,
                style,
                (total_len - s.arc_len).max(0.0),
                true,
                prev_base_hw,
                s.arc_len - prev_arc,
            );
            prev_base_hw = Some(rib.base_half_width);
            prev_arc = s.arc_len;
            alpha += rib.alpha;
            let mut width = rib.half_width * 2.0 * rib.cross_axis().2;
            if style.tool == NotatorToolKind::Pencil {
                let shade = graphite_shade(s.altitude, style.tilt_sensitivity);
                let cross = s.azimuth_x * s.tangent_y - s.azimuth_y * s.tangent_x;
                let (major, minor) = graphite_axes(shade);
                width *= (minor * minor + (major * major - minor * minor) * cross * cross).sqrt();
            }
            (s.x, s.y, width)
        })
        .collect();
    let opacity = if style.tool == NotatorToolKind::Pencil { alpha / count } else { style.color[3] };
    (line, opacity)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{NotatorBrushConfig, NotatorInputSample};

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

    fn realistic_cursive_stroke(n: usize) -> Vec<StrokePoint> {
        (0..n)
            .map(|i| {
                let t = i as f32;
                let x = 20.0 + t * 2.4 + (t * 0.14).sin() * 6.0;
                let y = 120.0 + (t * 0.22).cos() * 14.0 + (t * 0.05).sin() * 8.0;
                let force = (0.35 + 0.45 * (t * 0.09).sin().abs()).clamp(0.1, 1.0);
                StrokePoint::from_input(NotatorInputSample {
                    x,
                    y,
                    timestamp: i as f64 / 240.0,
                    force,
                    altitude: 0.85 + 0.15 * (t * 0.04).cos(),
                    azimuth_x: (t * 0.02).cos(),
                    azimuth_y: (t * 0.02).sin(),
                    roll_angle: 0.2 * (t * 0.03).sin(),
                    estimation_id: (i + 1) as u64,
                    ..Default::default()
                })
            })
            .collect()
    }

    fn assert_vertices_close(a: &[NotatorInkVertex], b: &[NotatorInkVertex], context: &str) {
        assert_eq!(
            a.len(),
            b.len(),
            "{context}: vertex count mismatch (incremental={} vs full={})",
            a.len(),
            b.len()
        );
        for (idx, (va, vb)) in a.iter().zip(b.iter()).enumerate() {
            let max_diff = (va.x - vb.x)
                .abs()
                .max((va.y - vb.y).abs())
                .max((va.u - vb.u).abs())
                .max((va.v - vb.v).abs())
                .max((va.r - vb.r).abs())
                .max((va.g - vb.g).abs())
                .max((va.b - vb.b).abs())
                .max((va.a - vb.a).abs())
                .max((va.edge_dist - vb.edge_dist).abs())
                .max((va.grain - vb.grain).abs());
            assert!(
                max_diff < 1e-4,
                "{context}: vertex[{idx}] mismatch (max_diff={max_diff}): inc={va:?} vs full={vb:?}"
            );
        }
    }

    #[test]
    fn rolled_fountain_nib_keeps_one_ellipse_across_stem_cap_and_dot() {
        let style = StrokeStyle::from(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 6.0,
            tilt_sensitivity: 0.75,
            ..Default::default()
        });
        let (major, minor) = fountain_axes(style.tilt_sensitivity);
        for angle in [0.0, 0.7, FRAC_PI_2, PI] {
            let pts = sample_line(0.5, FRAC_PI_2, angle - 0.733);
            let sample = make_initial_sample(&pts[..1]);
            let rib = evaluate_rib(sample, style, 0.0, false, None, 0.0);
            let (sin, cos) = angle.sin_cos();
            let projected = ((sin * major).powi(2) + (cos * minor).powi(2)).sqrt();
            assert!((rib.cross_axis().2 - projected).abs() < 1e-5);
            let dot = tessellate_stroke(&pts[..1], style, true);
            let mut cap = Vec::new();
            let mut bounds = NotatorRect::EMPTY;
            emit_semicircle_cap(&mut cap, &mut bounds, sample, rib, style.color, (1.0, 0.0));
            for vertex in dot.vertices.iter().chain(&cap) {
                if vertex.u == 0.0 && vertex.v == 0.0 { continue; }
                let (x, y) = (vertex.x - sample.x, vertex.y - sample.y);
                let u = (x * cos + y * sin) / major;
                let v = (y * cos - x * sin) / minor;
                assert!((u.hypot(v) - (3.0 + AA_FEATHER_PT)).abs() < 1e-4);
            }
        }
    }

    #[test]
    fn pen_dynamics_follow_glass_speed_and_distance_only_on_new_ink() {
        for tool in [NotatorToolKind::FountainPen, NotatorToolKind::Ballpoint, NotatorToolKind::BrushPen] {
            let style = StrokeStyle::from(NotatorBrushConfig { tool, width_pt: 4.0, ..Default::default() });
            let mut sample = make_initial_sample(&sample_line(0.55, FRAC_PI_2, 0.15));
            sample.speed_pt_per_sec = 720.0;
            sample.arc_len = 0.9;
            let width = |density: u8, pen_v2, scale| {
                let scaled = SplineSample {
                    speed_pt_per_sec: sample.speed_pt_per_sec / scale,
                    arc_len: sample.arc_len / scale,
                    ..sample
                };
                let style = StrokeStyle { density, pen_v2, ..style };
                evaluate_rib(scaled, style, 1.2 / scale, true, Some(1.1), 0.7 / scale).half_width
            };
            assert!(style.pen_v2);
            assert_eq!(width(0, true, 1.0), width(12, true, 4.0));
            assert_eq!(width(0, false, 1.0), width(12, false, 1.0));
            assert_ne!(width(0, false, 1.0), width(12, false, 4.0));
        }
    }

    #[test]
    fn marker_turns_keep_full_width_and_flat_ends_at_32_percent() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::Highlighter,
            width_pt: 16.0,
            color: [0.95, 0.82, 0.36, 0.32],
            pressure_sensitivity: 0.0,
            tilt_sensitivity: 0.0,
        };
        let mut points = sample_line(0.22, 1.3, 0.0);
        for (i, p) in points.iter_mut().enumerate().skip(7) {
            p.x = 34.0;
            p.y = 20.0 + (i - 6) as f32 * 4.0;
        }
        let live = tessellate_stroke(&points, style, false);
        let radius = style.width_pt / 2.0 + AA_FEATHER_PT;
        assert!((live.bounds.min_x - 10.0).abs() < 0.001, "flat entry");
        assert!((live.bounds.max_y - 52.0).abs() < 0.001, "flat exit");
        assert!(live.vertices.iter().all(|v| v.a == 0.32));
        assert!(live.vertices.iter().any(|v| v.y > 44.0 && v.x > 34.0 + radius - 0.01));
        assert!(live.vertices.iter().any(|v| v.x > 39.0 && v.y < 15.0), "filled outside turn");

        for (i, p) in points.iter_mut().enumerate() {
            p.azimuth_x = (i as f32).cos();
            p.azimuth_y = (i as f32).sin();
            p.roll_angle = 0.8;
        }
        let committed = tessellate_stroke(&points, style, true);
        assert_vertices_close(&live.vertices, &committed.vertices, "marker after lift");
        let mut incremental = IncrementalTessellator::new(style, points[0]);
        incremental.append_points(&points, 1);
        assert_vertices_close(&live.vertices, incremental.vertices(), "live marker");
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
                density: 0,
                pen_v2: false,
                tool,
                width_pt: if tool == NotatorToolKind::Highlighter {
                    16.0
                } else {
                    3.0
                },
                color: [
                    0.1,
                    0.1,
                    0.1,
                    if tool == NotatorToolKind::Highlighter {
                        0.32
                    } else {
                        1.0
                    },
                ],
                pressure_sensitivity: 0.85,
                tilt_sensitivity: 0.8,
            };
            let tess = tessellate_stroke(&sample_line(0.8, 0.7, 0.3), style, true);
            assert!(!tess.vertices.is_empty(), "empty vertices for {tool:?}");
            assert_eq!(tess.vertices.len() % 3, 0, "must be triangle list for {tool:?}");
            assert!(!tess.bounds.is_empty());
            for v in &tess.vertices {
                assert!(v.x.is_finite() && v.y.is_finite() && v.edge_dist.is_finite());
                assert!(v.edge_dist > 0.0, "edge_dist must carry positive half_width");
            }
            if tool == NotatorToolKind::Pencil {
                assert!(tess.vertices.iter().any(|v| v.grain > 0.3));
            } else {
                assert!(tess.vertices.iter().all(|v| v.grain == 0.0));
            }
        }

        // Fountain pen pressure variance: heavy pressure wider than light pressure.
        let fp_style = StrokeStyle {
            density: 0,
            pen_v2: false,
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
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::Pencil,
            width_pt: 2.5,
            color: [0.2, 0.2, 0.2, 1.0],
            pressure_sensitivity: 0.5,
            tilt_sensitivity: 1.0,
        };
        let upright = tessellate_stroke(&sample_line(0.6, FRAC_PI_2, 0.0), pencil_style, true);
        let tilted = tessellate_stroke(&sample_line(0.6, 0.25, 0.0), pencil_style, true);
        // The barrel points along x, so only a broadside pass gets the full width.
        assert!(tilted.bounds.height() < upright.bounds.height() * 1.4);
        let mut across = sample_line(0.6, 0.25, 0.0);
        for p in &mut across {
            p.azimuth_x = 0.0;
            p.azimuth_y = 1.0;
        }
        let broadside = tessellate_stroke(&across, pencil_style, true);
        assert!(broadside.bounds.height() > tilted.bounds.height() * 2.0);
    }

    #[test]
    fn graphite_sweeps_stay_convex_at_reversals_and_do_not_repeat_contact_on_prediction() {
        let style = StrokeStyle::from(crate::types::NotatorBrushConfig {
            tool: NotatorToolKind::Pencil,
            width_pt: 6.24,
            tilt_sensitivity: 1.0,
            ..Default::default()
        });
        let mut pts = sample_line(0.5, 0.35, 0.0);
        for (i, p) in pts.iter_mut().enumerate() {
            p.y += if i % 2 == 0 { 0.0 } else { 15.0 };
        }
        let mut active = IncrementalTessellator::new(style, pts[0]);
        active.append_points(&pts[..9], 1);
        let pred = tessellate_predicted_tail_from_anchor(active.tail_anchor().unwrap(), &pts[9..], style);
        assert!(!pred.vertices.is_empty());
        assert!(pred.vertices.iter().all(|v| v.edge_dist > 1.0));
        for mesh in [active.vertices(), &pred.vertices] {
            assert_eq!(mesh.len() % 6, 0);
            for quad in mesh.as_chunks::<6>().0 {
                for tri in quad.as_chunks::<3>().0 {
                    let (a, b, c) = (tri[0], tri[1], tri[2]);
                    let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
                    assert!(area > 0.0);
                    assert_eq!(a.edge_dist, c.edge_dist);
                    assert!(a.u.abs() > a.edge_dist && a.v.abs() > 1.0);
                }
            }
        }
    }

    #[test]
    fn graphite_pressure_changes_tone_more_than_width_at_writing_angles() {
        let style = StrokeStyle::from(crate::types::NotatorBrushConfig {
            tool: NotatorToolKind::Pencil,
            width_pt: 3.4,
            tilt_sensitivity: 1.0,
            ..Default::default()
        });
        let line = |force, altitude| pdf_stroke(&sample_line(force, altitude, 0.0), style);
        let (light, pale) = line(0.08, 1.05);
        let (firm, dark) = line(1.0, 1.05);
        assert!(dark - pale > 0.4);
        assert!(firm[0].2 / light[0].2 < 1.3);
        assert_eq!(line(0.5, 1.05), line(0.5, FRAC_PI_2));
    }

    #[test]
    fn incremental_tessellation_matches_full_tessellation_across_all_brushes_and_patches() {
        let tools = [
            NotatorToolKind::FountainPen,
            NotatorToolKind::Ballpoint,
            NotatorToolKind::Monoline,
            NotatorToolKind::Pencil,
            NotatorToolKind::Highlighter,
        ];
        let base_pts = realistic_cursive_stroke(120);

        for tool in tools {
            let style = StrokeStyle {
                density: 0,
                pen_v2: matches!(tool, NotatorToolKind::FountainPen | NotatorToolKind::Ballpoint),
                tool,
                width_pt: if tool == NotatorToolKind::Highlighter {
                    16.0
                } else {
                    2.6
                },
                color: [0.1, 0.1, 0.1, 1.0],
                pressure_sensitivity: 0.8,
                tilt_sensitivity: 0.7,
            };

            let mut raw = vec![base_pts[0]];
            let mut inc = IncrementalTessellator::new(style, base_pts[0]);

            // Stream points in realistic 240Hz batches of 2..4 points.
            let mut cursor = 1usize;
            while cursor < base_pts.len() {
                let batch = (cursor % 3) + 2;
                let next = (cursor + batch).min(base_pts.len());
                let old_len = raw.len();
                raw.extend_from_slice(&base_pts[cursor..next]);
                inc.append_points(&raw, old_len);
                cursor = next;
            }

            let full_active = tessellate_stroke(&raw, style, false);
            assert_vertices_close(
                inc.vertices(),
                &full_active.vertices,
                &format!("{tool:?} active append parity"),
            );

            // Simulate late Apple Pencil estimation patches on the last few samples.
            let patch_idx = raw.len() - 6;
            raw[patch_idx].force = 1.15;
            raw[patch_idx + 2].altitude = 0.35;
            raw[patch_idx + 2].roll_angle = 1.1;
            inc.rebuild_from_raw_index(&raw, patch_idx);

            let full_patched = tessellate_stroke(&raw, style, false);
            assert_vertices_close(
                inc.vertices(),
                &full_patched.vertices,
                &format!("{tool:?} estimation patch parity"),
            );

            // Finalize into committed stroke (`is_finished = true`) and verify parity.
            let committed = inc.finalize_into_committed();
            let full_committed = tessellate_stroke(&raw, style, true);
            assert_vertices_close(
                &committed.vertices,
                &full_committed.vertices,
                &format!("{tool:?} finalize parity"),
            );
            assert!((committed.bounds.min_x - full_committed.bounds.min_x).abs() < 1e-3);
            assert!((committed.bounds.max_x - full_committed.bounds.max_x).abs() < 1e-3);
            assert!((committed.bounds.min_y - full_committed.bounds.min_y).abs() < 1e-3);
            assert!((committed.bounds.max_y - full_committed.bounds.max_y).abs() < 1e-3);
        }
    }

    #[test]
    fn predicted_tail_continues_across_the_whole_cap_seam() {
        for pen_v2 in [false, true] {
            check_predicted_seam(StrokeStyle {
                density: 0,
                pen_v2,
                tool: NotatorToolKind::FountainPen,
                width_pt: 3.0,
                color: [0.1, 0.1, 0.1, 1.0],
                pressure_sensitivity: 0.85,
                tilt_sensitivity: 0.6,
            });
        }
    }

    fn check_predicted_seam(style: StrokeStyle) {
        let pts = sample_line(0.7, 0.9, 0.0);
        let active_pts = &pts[..12];
        let pred_pts = &pts[12..];

        let mut inc = IncrementalTessellator::new(style, active_pts[0]);
        inc.append_points(active_pts, 1);

        let anchor = inc.tail_anchor().unwrap();
        let pred = tessellate_predicted_tail_from_anchor(anchor, pred_pts, style);
        assert!(!pred.vertices.is_empty());
        assert_eq!(pred.vertices.len() % 3, 0);

        // The tilted seam is oblique, so its endpoints can straddle the tip.
        let seam_x = pred.vertices[0].x.min(pred.vertices[1].x);
        assert!(pred.vertices.iter().all(|v| v.x >= seam_x - 0.01));

        // First predicted quad's starting left/right vertices match active's last rib bit-for-bit.
        let active_end_cap_verts = (cap_segments_for_radius(anchor.last_rib.half_width) - 1) * 3;
        let last_active_quad_start = inc.vertices().len() - active_end_cap_verts - 6;
        let active_last_ri1 = inc.vertices()[last_active_quad_start + 2];
        let active_last_l1 = inc.vertices()[last_active_quad_start + 5];

        let cap = &inc.vertices()[inc.vertices().len() - 3..];
        assert_eq!(cap[0], active_last_l1);
        assert_eq!(cap[2], active_last_ri1);
        assert_eq!(pred.vertices[0], active_last_l1);
        assert_eq!(pred.vertices[1], active_last_ri1);
    }

    #[test]
    fn sharp_hairpin_corners_emit_bounded_round_joins_with_incremental_parity() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::Ballpoint,
            width_pt: 2.5,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.72,
            tilt_sensitivity: 0.0,
        };
        // Hairpin retrace like handwritten 'h' / 'n' stem + sharp 'Z' turn.
        let coords = [
            (10.0, 0.0),
            (10.0, 6.0),
            (10.0, 12.0),
            (10.0, 18.0),
            (10.0, 22.0),
            (10.6, 17.0),
            (12.0, 11.0),
            (16.0, 9.0),
            (20.0, 12.0),
            (20.0, 22.0),
        ];
        let pts: Vec<StrokePoint> = coords
            .iter()
            .enumerate()
            .map(|(i, &(x, y))| {
                StrokePoint::from_input(NotatorInputSample {
                    x,
                    y,
                    timestamp: i as f64 / 240.0,
                    force: 0.5,
                    ..Default::default()
                })
            })
            .collect();

        let mut raw = vec![pts[0]];
        let mut inc = IncrementalTessellator::new(style, pts[0]);
        for &p in &pts[1..] {
            let old_len = raw.len();
            raw.push(p);
            inc.append_points(&raw, old_len);
        }

        let full_active = tessellate_stroke(&raw, style, false);
        assert_vertices_close(inc.vertices(), &full_active.vertices, "hairpin active parity");

        let committed = inc.finalize_into_committed();
        let full_committed = tessellate_stroke(&raw, style, true);
        assert_vertices_close(
            &committed.vertices,
            &full_committed.vertices,
            "hairpin finalize parity",
        );

        // No folded-quad spike may shoot past max_stroke_radius + AA_FEATHER_PT beyond the stroke's bbox.
        let max_pad = style.width_pt * 0.75 + AA_FEATHER_PT + 0.5;
        assert!(
            committed.bounds.min_x >= 10.0 - max_pad,
            "left spike beyond radius: min_x={}",
            committed.bounds.min_x
        );
        assert!(
            committed.bounds.max_y <= 22.0 + max_pad,
            "bottom spike beyond radius: max_y={}",
            committed.bounds.max_y
        );
    }

    #[test]
    fn stationary_pressure_sensitive_dots_match_incremental_and_committed_rendering() {
        let tools = [
            NotatorToolKind::FountainPen,
            NotatorToolKind::Ballpoint,
            NotatorToolKind::Pencil,
        ];

        for tool in tools {
            let style = StrokeStyle {
                density: 0,
                pen_v2: false,
                tool,
                width_pt: 4.0,
                color: [0.1, 0.1, 0.1, 1.0],
                pressure_sensitivity: 1.0,
                tilt_sensitivity: 0.8,
            };

            let light_only = vec![StrokePoint::from_input(NotatorInputSample {
                x: 80.0,
                y: 80.0,
                timestamp: 0.0,
                force: 0.15,
                altitude: FRAC_PI_2,
                estimation_id: 1,
                ..Default::default()
            })];
            let light_tess = tessellate_stroke(&light_only, style, true);

            // Multi-sample stationary dot (all within < CLEAN_MIN_DIST_PT): light -> heavy -> lift.
            let p0 = light_only[0];
            let p1 = StrokePoint::from_input(NotatorInputSample {
                x: 80.1,
                y: 80.05,
                timestamp: 1.0 / 240.0,
                force: 1.05,
                altitude: FRAC_PI_2,
                estimation_id: 2,
                ..Default::default()
            });
            let p2 = StrokePoint::from_input(NotatorInputSample {
                x: 80.1,
                y: 80.05,
                timestamp: 2.0 / 240.0,
                force: 0.05,
                altitude: FRAC_PI_2,
                estimation_id: 3,
                ..Default::default()
            });

            let mut raw = vec![p0];
            let mut inc = IncrementalTessellator::new(style, p0);
            let initial_width = inc.bounds().width();

            raw.push(p1);
            let dirty_heavy = inc.append_points(&raw, 1);
            assert!(
                !dirty_heavy.is_empty(),
                "{tool:?}: pressure increase on stationary dot must emit dirty rect"
            );
            let heavy_width = inc.bounds().width();
            assert!(
                heavy_width > initial_width * 1.08,
                "{tool:?}: heavy stationary dot ({heavy_width}) must be wider than light ({initial_width})"
            );

            // Lift-off low-force sample at same spot must not shrink peak dot.
            raw.push(p2);
            inc.append_points(&raw, 2);
            assert!(
                (inc.bounds().width() - heavy_width).abs() < 1e-4,
                "{tool:?}: lift sample must not shrink stationary dot"
            );

            let full_active = tessellate_stroke(&raw, style, false);
            assert_vertices_close(
                inc.vertices(),
                &full_active.vertices,
                &format!("{tool:?} stationary dot active parity"),
            );

            // Late estimation patch on non-zero raw sample (idx 1) must update dot consistently.
            raw[1].force = 0.45;
            inc.rebuild_from_raw_index(&raw, 1);
            let full_patched = tessellate_stroke(&raw, style, false);
            assert_vertices_close(
                inc.vertices(),
                &full_patched.vertices,
                &format!("{tool:?} stationary dot patch-down parity"),
            );

            raw[1].force = 1.25;
            inc.rebuild_from_raw_index(&raw, 1);
            let full_patched_up = tessellate_stroke(&raw, style, false);
            assert_vertices_close(
                inc.vertices(),
                &full_patched_up.vertices,
                &format!("{tool:?} stationary dot patch-up parity"),
            );

            let committed = inc.finalize_into_committed();
            let full_committed = tessellate_stroke(&raw, style, true);
            assert_vertices_close(
                &committed.vertices,
                &full_committed.vertices,
                &format!("{tool:?} stationary dot committed parity"),
            );
            assert!(
                committed.bounds.width() > light_tess.bounds.width() * 1.08,
                "{tool:?}: committed heavy dot must stay wider than light dot"
            );
        }
    }

    #[test]
    fn predicted_tail_into_reuses_scratch_and_matches_allocating_helper() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::FountainPen,
            width_pt: 3.0,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.85,
            tilt_sensitivity: 0.6,
        };
        let pts = sample_line(0.7, 0.9, 0.0);
        let active_pts = &pts[..12];
        let pred_pts = &pts[12..];

        let mut inc = IncrementalTessellator::new(style, active_pts[0]);
        inc.append_points(active_pts, 1);
        let anchor = inc.tail_anchor().unwrap();

        let expected = tessellate_predicted_tail_from_anchor(anchor, pred_pts, style);
        let mut scratch = PredictedTailScratch::new();
        let mut out_vertices = Vec::with_capacity(128);

        let b0 =
            tessellate_predicted_tail_into(anchor, pred_pts, style, &mut scratch, &mut out_vertices);
        assert_eq!(out_vertices, expected.vertices);
        assert_eq!(b0, expected.bounds);

        let verts_ptr = out_vertices.as_ptr();
        let clean_ptr = scratch.local_clean.as_ptr();
        let samples_ptr = scratch.samples.as_ptr();
        let ribs_ptr = scratch.ribs.as_ptr();

        for _ in 0..8 {
            let b = tessellate_predicted_tail_into(
                anchor,
                pred_pts,
                style,
                &mut scratch,
                &mut out_vertices,
            );
            assert_eq!(out_vertices, expected.vertices);
            assert_eq!(b, expected.bounds);
            assert_eq!(out_vertices.as_ptr(), verts_ptr);
            assert_eq!(scratch.local_clean.as_ptr(), clean_ptr);
            assert_eq!(scratch.samples.as_ptr(), samples_ptr);
            assert_eq!(scratch.ribs.as_ptr(), ribs_ptr);
        }
    }

    #[test]
    fn ballpoint_is_fully_opaque_and_fountain_pen_resists_azimuth_jitter() {
        // 1. Ballpoint stays 100% opaque at realistic light/normal Apple Pencil force (0.12..0.25)
        //    so overlapping letter loops never double-blend into dark knots.
        let bp_style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::Ballpoint,
            width_pt: 2.27,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.72,
            tilt_sensitivity: 0.0,
        };
        let bp = tessellate_stroke(&sample_line(0.14, FRAC_PI_2, 0.0), bp_style, true);
        assert!(
            bp.vertices.iter().all(|v| (v.a - 1.0).abs() < 1e-5),
            "ballpoint must stay 100% opaque at normal writing pressure"
        );

        // 2. FountainPen is immune to noisy upright azimuth jitter, while responding cleanly to Pencil Pro roll.
        let fp_style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.4,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.75,
            tilt_sensitivity: 0.75,
        };
        let mut noisy_az = sample_line(0.22, 1.35, 0.0);
        for (i, p) in noisy_az.iter_mut().enumerate() {
            let ang = if i % 2 == 0 { 0.0f32 } else { 1.4f32 };
            p.azimuth_x = ang.cos();
            p.azimuth_y = ang.sin();
        }
        let steady = tessellate_stroke(&sample_line(0.22, 1.35, 0.0), fp_style, true);
        let jittered = tessellate_stroke(&noisy_az, fp_style, true);
        assert_vertices_close(&steady.vertices, &jittered.vertices, "fountain azimuth immunity");

        // Rolling Pencil Pro barrel rotates the calligraphic nib ratio on horizontal stroke.
        let rolled = tessellate_stroke(&sample_line(0.22, 1.35, FRAC_PI_2), fp_style, true);
        assert!(
            (steady.bounds.height() - rolled.bounds.height()).abs() > 0.05,
            "fountain pen should respond to Pencil Pro barrel roll"
        );
    }

    #[test]
    fn analytic_circular_sdf_uvs_and_spatial_width_smoothing_hold() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.6,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.85,
            tilt_sensitivity: 0.5,
        };
        let mut pts = sample_line(0.12, 1.2, 0.0);
        // Inject a sudden force step in the middle; spatial smoothing keeps edge_dist continuous.
        for p in pts[7..].iter_mut() {
            p.force = 0.85;
        }
        let tess = tessellate_stroke(&pts, style, true);
        for v in &tess.vertices {
            let uv_len = (v.u * v.u + v.v * v.v).sqrt();
            assert!(
                uv_len <= 1.001,
                "radial SDF uv must stay within unit circle: u={}, v={}, len={uv_len}",
                v.u,
                v.v
            );
        }
        // Single-point disc uses unit radial rim & zero center.
        let dot = tessellate_stroke(&pts[..1], style, true);
        assert!(!dot.vertices.is_empty());
        assert!(dot.vertices.iter().any(|v| v.u == 0.0 && v.v == 0.0));
        assert!(dot
            .vertices
            .iter()
            .any(|v| ((v.u * v.u + v.v * v.v).sqrt() - 1.0).abs() < 1e-4));
    }

    #[test]
    fn brush_pen_pressure_dynamics_and_incremental_parity_hold() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: false,
            tool: NotatorToolKind::BrushPen,
            width_pt: 2.6,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.85,
            tilt_sensitivity: 0.70, // tip sharpness
        };
        let light = tessellate_stroke(&sample_line(0.10, FRAC_PI_2, 0.0), style, true);
        let heavy = tessellate_stroke(&sample_line(0.95, FRAC_PI_2, 0.0), style, true);
        let light_core = light.bounds.height() - 2.0 * AA_FEATHER_PT;
        let heavy_core = heavy.bounds.height() - 2.0 * AA_FEATHER_PT;
        assert!(
            heavy_core > light_core * 1.85,
            "brush pen should swell expressively with pressure: light_core={light_core}, heavy_core={heavy_core}"
        );
        assert!(
            light.vertices.iter().all(|v| (v.a - 1.0).abs() < 1e-5),
            "brush pen must remain 100% opaque"
        );

        let pts = sample_line(0.35, FRAC_PI_2, 0.0);
        let mut inc = IncrementalTessellator::new(style, pts[0]);
        for i in 1..pts.len() {
            inc.append_points(&pts[..=i], i);
        }
        let committed = inc.finalize_into_committed();
        let full = tessellate_stroke(&pts, style, true);
        assert_vertices_close(&committed.vertices, &full.vertices, "brush pen finalize parity");
    }

    #[test]
    fn gradient_adaptive_width_smoothing_tracks_steps_with_incremental_parity() {
        let style = StrokeStyle {
            density: 0,
            pen_v2: true,
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.4,
            color: [0.1, 0.1, 0.1, 1.0],
            pressure_sensitivity: 0.80,
            tilt_sensitivity: 0.55,
        };
        let pts: Vec<StrokePoint> = (0..32)
            .map(|i| {
                let force = if i >= 16 { 0.85 } else { 0.20 };
                StrokePoint::from_input(NotatorInputSample {
                    x: 10.0 + i as f32 * 1.0,
                    y: 20.0,
                    timestamp: i as f64 / 240.0,
                    force,
                    altitude: FRAC_PI_2,
                    azimuth_x: 1.0,
                    azimuth_y: 0.0,
                    ..Default::default()
                })
            })
            .collect();

        let mut inc = IncrementalTessellator::new(style, pts[0]);
        for i in 1..pts.len() {
            inc.append_points(&pts[..=i], i);
        }
        let committed = inc.finalize_into_committed();
        let full = tessellate_stroke(&pts, style, true);
        assert_vertices_close(
            &committed.vertices,
            &full.vertices,
            "gradient-adaptive width smoothing incremental parity",
        );

        let samples = resample_at_scale(&pts, None, style.capture_scale());
        let mut prev_base_hw = None;
        let mut prev_arc = 0.0f32;
        let mut step_rib = None;
        let mut high_rib = None;
        for s in samples {
            let rib = evaluate_rib(s, style, 0.0, false, prev_base_hw, s.arc_len - prev_arc);
            prev_base_hw = Some(rib.base_half_width);
            prev_arc = s.arc_len;
            if s.x >= 26.5 && step_rib.is_none() {
                step_rib = Some(rib.base_half_width);
            }
            if s.x >= 38.0 {
                high_rib = Some(rib.base_half_width);
            }
        }
        let low_r = evaluate_rib(
            SplineSample {
                x: 15.0,
                y: 20.0,
                tangent_x: 1.0,
                tangent_y: 0.0,
                arc_len: 5.0,
                force: 0.20,
                altitude: FRAC_PI_2,
                azimuth_x: 1.0,
                azimuth_y: 0.0,
                roll_angle: 0.0,
                speed_pt_per_sec: 240.0,
            },
            style,
            0.0,
            false,
            None,
            0.0,
        )
        .base_half_width;
        let high_r = high_rib.unwrap();
        let step_r = step_rib.unwrap();
        let progress = (step_r - low_r) / (high_r - low_r);
        assert!(
            progress > 0.80,
            "expected gradient-adaptive width smoothing to reach >80% of pressure step within 1.5pt: progress={progress:.3}"
        );
    }
}
