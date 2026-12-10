use std::f32::consts::TAU;

use crate::types::{NotatorInputSample, StrokePoint};

/// Low-pass filter state used internally by the One-Euro filter.
#[derive(Debug, Clone, Copy)]
struct LowPass {
    initialized: bool,
    y: f32,
}

impl LowPass {
    const fn new() -> Self {
        Self {
            initialized: false,
            y: 0.0,
        }
    }

    fn filter(&mut self, value: f32, alpha: f32) -> f32 {
        if !self.initialized {
            self.initialized = true;
            self.y = value;
            return value;
        }
        let a = alpha.clamp(0.0, 1.0);
        self.y = a * value + (1.0 - a) * self.y;
        self.y
    }

    fn reset(&mut self) {
        self.initialized = false;
        self.y = 0.0;
    }
}

fn smoothing_factor(dt: f32, cutoff: f32) -> f32 {
    let r = TAU * cutoff * dt;
    r / (r + 1.0)
}

/// Isotropic 2D One-Euro adaptive low-pass filter (Casiez et al., CHI 2012).
/// Uses a single shared 2D speed magnitude `hypot(edx, edy)` so `x` and `y` always share the
/// exact same smoothing factor `alpha`, preserving straight lines at any angle and eliminating
/// anisotropic axis-lag hooks at corners and stops.
#[derive(Debug, Clone, Copy)]
pub struct OneEuro2D {
    min_cutoff: f32,
    beta: f32,
    d_cutoff: f32,
    x_filter: LowPass,
    y_filter: LowPass,
    dx_filter: LowPass,
    dy_filter: LowPass,
    last_pos: Option<(f32, f32)>,
}

impl OneEuro2D {
    pub fn new(min_cutoff: f32, beta: f32, d_cutoff: f32) -> Self {
        Self {
            min_cutoff: min_cutoff.max(0.05),
            beta: beta.max(0.0),
            d_cutoff: d_cutoff.max(0.05),
            x_filter: LowPass::new(),
            y_filter: LowPass::new(),
            dx_filter: LowPass::new(),
            dy_filter: LowPass::new(),
            last_pos: None,
        }
    }

    pub fn filter(&mut self, x: f32, y: f32, dt: f32) -> (f32, f32) {
        let Some((prev_x, prev_y)) = self.last_pos else {
            self.last_pos = Some((x, y));
            self.dx_filter.filter(0.0, 1.0);
            self.dy_filter.filter(0.0, 1.0);
            return (self.x_filter.filter(x, 1.0), self.y_filter.filter(y, 1.0));
        };
        let dt = dt.clamp(1.0 / 1000.0, 0.1);
        let dx = (x - prev_x) / dt;
        let dy = (y - prev_y) / dt;
        let a_d = smoothing_factor(dt, self.d_cutoff);
        let edx = self.dx_filter.filter(dx, a_d);
        let edy = self.dy_filter.filter(dy, a_d);
        let speed = (edx * edx + edy * edy).sqrt();
        let cutoff = self.min_cutoff + self.beta * speed;
        let a = smoothing_factor(dt, cutoff);
        self.last_pos = Some((x, y));
        (self.x_filter.filter(x, a), self.y_filter.filter(y, a))
    }

    pub fn reset(&mut self) {
        self.x_filter.reset();
        self.y_filter.reset();
        self.dx_filter.reset();
        self.dy_filter.reset();
        self.last_pos = None;
    }
}

/// Full per-stroke input filter: isotropic 2D One-Euro on (x, y) + lightweight EMA on force/altitude.
#[derive(Debug, Clone)]
pub struct StrokeFilter {
    smoothing: f32,
    pos_filter: OneEuro2D,
    force_ema: LowPass,
    altitude_ema: LowPass,
    last_timestamp: Option<f64>,
}

impl StrokeFilter {
    /// Creates a filter tuned from the user-facing `smoothing` knob in `[0.0, 1.0]`.
    /// - `0.0`: bypasses spatial smoothing (zero lag).
    /// - `0.2..0.4`: removes slow micro-jitter while keeping fast handwriting crisp.
    /// - `1.0`: strong calligraphy stabilization.
    pub fn new(smoothing: f32) -> Self {
        let s = smoothing.clamp(0.0, 1.0);
        // Perceptually logarithmic cutoff curve so low-to-mid stabilization (e.g. 20%-40%)
        // meaningfully removes 240Hz micro-jitter while keeping fast handwriting responsive.
        let min_cutoff = 14.0 * (1.2_f32 / 14.0).powf(s);
        let beta = 0.14 * (0.015_f32 / 0.14).powf(s);
        Self {
            smoothing: s,
            pos_filter: OneEuro2D::new(min_cutoff, beta, 4.5),
            force_ema: LowPass::new(),
            altitude_ema: LowPass::new(),
            last_timestamp: None,
        }
    }

    pub fn reset(&mut self) {
        self.pos_filter.reset();
        self.force_ema.reset();
        self.altitude_ema.reset();
        self.last_timestamp = None;
    }

    /// Synchronizes force and altitude EMA state after a late estimation patch updates the
    /// latest sample in-place, preventing subsequent samples and predicted tails from snapping
    /// back toward stale pre-patch estimates.
    pub fn sync_dynamics(&mut self, force: f32, altitude: f32) {
        self.force_ema.initialized = true;
        self.force_ema.y = force;
        self.altitude_ema.initialized = true;
        self.altitude_ema.y = altitude;
    }

    pub fn filter_sample(&mut self, sample: NotatorInputSample) -> StrokePoint {
        let mut pt = StrokePoint::from_input(sample);
        let dt = match self.last_timestamp {
            Some(prev_t) => {
                let d = (pt.timestamp - prev_t) as f32;
                if d.is_finite() && d > 1e-5 {
                    d.clamp(1.0 / 480.0, 0.05)
                } else {
                    1.0 / 240.0
                }
            }
            None => 1.0 / 240.0,
        };
        self.last_timestamp = Some(pt.timestamp);

        if self.smoothing > 1e-3 {
            let (fx, fy) = self.pos_filter.filter(pt.x, pt.y, dt);
            pt.x = fx;
            pt.y = fy;
        }

        // Light EMA on force & altitude suppresses wireless packet jitter without lag.
        // Track rapid downward force release faster so lift-off pressure drops aren't smeared.
        let base_force_alpha = 0.55 - 0.25 * self.smoothing;
        let force_alpha = if self.force_ema.initialized && pt.force < self.force_ema.y {
            base_force_alpha.max(0.72)
        } else {
            base_force_alpha
        };
        let alt_alpha = 0.45 - 0.20 * self.smoothing;
        pt.force = self.force_ema.filter(pt.force, force_alpha);
        pt.altitude = self.altitude_ema.filter(pt.altitude, alt_alpha);
        pt
    }
}

/// Distinguishes whether touch-down (head) and/or lift-off (tail) hooks were trimmed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct EndpointTrimResult {
    pub head: bool,
    pub tail: bool,
}

impl EndpointTrimResult {
    pub fn any(self) -> bool {
        self.head || self.tail
    }
}

fn compute_cum_len(points: &[StrokePoint]) -> Vec<f32> {
    let mut cum_len = Vec::with_capacity(points.len());
    cum_len.push(0.0f32);
    for w in points.windows(2) {
        let dx = w[1].x - w[0].x;
        let dy = w[1].y - w[0].y;
        cum_len.push(*cum_len.last().unwrap() + (dx * dx + dy * dy).sqrt());
    }
    cum_len
}

fn median_body_force(points: &[StrokePoint]) -> f32 {
    let lo = points.len() / 5;
    let hi = ((points.len() * 4) / 5).max(lo + 1);
    let mut body_forces: Vec<f32> = points[lo..hi].iter().map(|p| p.force).collect();
    body_forces.sort_by(|a, b| a.total_cmp(b));
    body_forces[body_forces.len() / 2]
}

/// Estimates incoming unit tangent and signed curvature right before `points[k]`.
fn incoming_tangent_and_kappa(
    points: &[StrokePoint],
    cum_len: &[f32],
    k: usize,
) -> Option<((f32, f32), f32, usize)> {
    if k == 0 {
        return None;
    }
    let mut ref1 = k - 1;
    while ref1 > 0 && (cum_len[k] - cum_len[ref1]) < 1.8 {
        ref1 -= 1;
    }
    let in_dx = points[k].x - points[ref1].x;
    let in_dy = points[k].y - points[ref1].y;
    let in_d = (in_dx * in_dx + in_dy * in_dy).sqrt();
    if in_d < 0.5 {
        return None;
    }
    let (in_ux, in_uy) = (in_dx / in_d, in_dy / in_d);

    let prev_kappa = if ref1 > 0 {
        let mut ref2 = ref1 - 1;
        while ref2 > 0 && (cum_len[ref1] - cum_len[ref2]) < 1.8 {
            ref2 -= 1;
        }
        let p_dx = points[ref1].x - points[ref2].x;
        let p_dy = points[ref1].y - points[ref2].y;
        let p_d = (p_dx * p_dx + p_dy * p_dy).sqrt();
        if p_d >= 0.5 {
            let (p_ux, p_uy) = (p_dx / p_d, p_dy / p_d);
            let prev_cross = p_ux * in_uy - p_uy * in_ux;
            let prev_dot = (p_ux * in_ux + p_uy * in_uy).clamp(-1.0, 1.0);
            let prev_ang = prev_cross.atan2(prev_dot);
            let prev_arc = 0.5 * (cum_len[k] - cum_len[ref2]);
            (prev_ang / prev_arc.max(1.0)).clamp(-0.35, 0.35)
        } else {
            0.0
        }
    } else {
        0.0
    };
    Some(((in_ux, in_uy), prev_kappa, ref1))
}

fn find_tail_hook_cut(points: &[StrokePoint], cum_len: &[f32], body_force: f32) -> Option<usize> {
    let n = points.len();
    if n < 6 {
        return None;
    }
    let total_len = *cum_len.last()?;
    let total_dt = points[n - 1].timestamp - points[0].timestamp;
    if total_len < 10.0 || total_dt < 0.030 {
        return None;
    }

    let end_pt = points[n - 1];
    let mut tail_cut: Option<usize> = None;
    for k in (2..n - 1).rev() {
        let tail_dt = end_pt.timestamp - points[k].timestamp;
        let tail_len = total_len - cum_len[k];
        if tail_dt > 0.018 || tail_len > (total_len * 0.16).min(4.0) {
            break;
        }
        if tail_len < 0.15 {
            continue;
        }
        let Some(((in_ux, in_uy), prev_kappa, ref1)) =
            incoming_tangent_and_kappa(points, cum_len, k)
        else {
            continue;
        };

        let t_dx = end_pt.x - points[k].x;
        let t_dy = end_pt.y - points[k].y;
        let t_d = (t_dx * t_dx + t_dy * t_dy).sqrt();
        if t_d < 0.1 {
            continue;
        }
        let (t_ux, t_uy) = (t_dx / t_d, t_dy / t_d);
        let tail_cross = in_ux * t_uy - in_uy * t_ux;
        let tail_dot = (in_ux * t_ux + in_uy * t_uy).clamp(-1.0, 1.0);
        let tail_ang = tail_cross.atan2(tail_dot);

        let tail_arc = 0.5 * ((cum_len[k] - cum_len[ref1]) + tail_len);
        let expected_ang = (prev_kappa * tail_arc).clamp(-1.0, 1.0);
        let mut max_excess = (tail_ang - expected_ang).abs();

        // Also inspect intermediate points in `k+1..n` to catch tight U-hooks that curl back.
        for j in (k + 1)..n {
            let sdx = points[j].x - points[k].x;
            let sdy = points[j].y - points[k].y;
            let sd = (sdx * sdx + sdy * sdy).sqrt();
            if sd > 0.25 {
                let (sux, suy) = (sdx / sd, sdy / sd);
                let scross = in_ux * suy - in_uy * sux;
                let sdot = (in_ux * sux + in_uy * suy).clamp(-1.0, 1.0);
                let sang = scross.atan2(sdot);
                let sarc = 0.5 * ((cum_len[k] - cum_len[ref1]) + (cum_len[j] - cum_len[k]));
                let sexp = (prev_kappa * sarc).clamp(-1.0, 1.0);
                let ex = (sang - sexp).abs();
                if ex > max_excess {
                    max_excess = ex;
                }
            }
        }

        let low_force_lift = body_force > 0.03
            && end_pt.force < (body_force * 0.40).max(0.05)
            && end_pt.force < points[k].force * 0.70;

        // 0.87 rad (~50 deg) abrupt curvature break; 0.45 rad (~26 deg) when force plunges on lift;
        // 1.50 rad (~86 deg) sudden terminal reversal.
        let sharp_hook = tail_dt <= 0.016 && tail_len <= 3.5 && max_excess > 0.87;
        let low_force_flick = low_force_lift && tail_len <= 3.5 && max_excess > 0.45;
        let reversal = tail_len <= 2.5 && max_excess > 1.50;
        if sharp_hook || low_force_flick || reversal {
            tail_cut = Some(k);
        }
    }
    tail_cut
}

/// Removes involuntary Apple Pencil touch-down ticks and lift-off J-hooks ("fishhooks")
/// from a completed ink stroke while preserving intentional letters, smooth tight loops
/// (`b`, `e`, `o`, `c`, `a`), corners (`L`, `v`), and short marks.
///
/// Uses curvature-continuity prediction (`expected_angle = prev_kappa * tail_arc`) so steady
/// circular arcs on small loops have ~0° excess angle and are never clipped, whereas sudden
/// detachment kinks, reversals, and opposite-direction lift flicks stand out cleanly.
pub fn trim_endpoint_hooks_detailed(points: &mut Vec<StrokePoint>) -> EndpointTrimResult {
    let mut result = EndpointTrimResult::default();
    if points.len() < 6 {
        return result;
    }

    let mut cum_len = compute_cum_len(points);
    let total_len = *cum_len.last().unwrap();
    let total_dt = points.last().unwrap().timestamp - points[0].timestamp;
    // Leave dots, punctuation, accents, and very short strokes untouched.
    if total_len < 10.0 || total_dt < 0.030 {
        return result;
    }

    let body_force = median_body_force(points);

    // 1. Trim terminal lift-off hook (only final <= 18 ms and <= 4.0 pt of nib detachment).
    if let Some(k) = find_tail_hook_cut(points, &cum_len, body_force)
        && k >= 2
    {
        points.truncate(k + 1);
        cum_len.truncate(k + 1);
        result.tail = true;
    }

    // 2. Trim initial touch-down landing tick (first <= 14 ms and <= 3.0 pt).
    let n = points.len();
    if n >= 6 {
        let cur_total_len = *cum_len.last().unwrap();
        let start_pt = points[0];
        let mut head_cut: Option<usize> = None;
        for k in 1..(n - 2) {
            let head_dt = points[k].timestamp - start_pt.timestamp;
            let head_len = cum_len[k];
            if head_dt > 0.014 || head_len > (cur_total_len * 0.14).min(3.0) {
                break;
            }
            if head_len < 0.15 {
                continue;
            }
            let mut ref1 = k + 1;
            while ref1 + 1 < n && (cum_len[ref1] - cum_len[k]) < 1.8 {
                ref1 += 1;
            }
            let out_dx = points[ref1].x - points[k].x;
            let out_dy = points[ref1].y - points[k].y;
            let out_d = (out_dx * out_dx + out_dy * out_dy).sqrt();
            if out_d < 0.5 {
                continue;
            }
            let (out_ux, out_uy) = (out_dx / out_d, out_dy / out_d);

            let next_kappa = if ref1 + 1 < n {
                let mut ref2 = ref1 + 1;
                while ref2 + 1 < n && (cum_len[ref2] - cum_len[ref1]) < 1.8 {
                    ref2 += 1;
                }
                let n_dx = points[ref2].x - points[ref1].x;
                let n_dy = points[ref2].y - points[ref1].y;
                let n_d = (n_dx * n_dx + n_dy * n_dy).sqrt();
                if n_d >= 0.5 {
                    let (n_ux, n_uy) = (n_dx / n_d, n_dy / n_d);
                    let n_cross = out_ux * n_uy - out_uy * n_ux;
                    let n_dot = (out_ux * n_ux + out_uy * n_uy).clamp(-1.0, 1.0);
                    let n_ang = n_cross.atan2(n_dot);
                    let n_arc = 0.5 * (cum_len[ref2] - cum_len[k]);
                    (n_ang / n_arc.max(1.0)).clamp(-0.35, 0.35)
                } else {
                    0.0
                }
            } else {
                0.0
            };

            let h_dx = points[k].x - start_pt.x;
            let h_dy = points[k].y - start_pt.y;
            let h_d = (h_dx * h_dx + h_dy * h_dy).sqrt();
            if h_d < 0.1 {
                continue;
            }
            let (h_ux, h_uy) = (h_dx / h_d, h_dy / h_d);
            let h_cross = h_ux * out_uy - h_uy * out_ux;
            let h_dot = (h_ux * out_ux + h_uy * out_uy).clamp(-1.0, 1.0);
            let h_ang = h_cross.atan2(h_dot);
            let h_arc = 0.5 * (head_len + (cum_len[ref1] - cum_len[k]));
            let expected_ang = (next_kappa * h_arc).clamp(-1.0, 1.0);
            let excess = (h_ang - expected_ang).abs();

            let low_force_land = body_force > 0.03
                && start_pt.force < (body_force * 0.40).max(0.05)
                && start_pt.force < points[k].force * 0.70;

            let sharp_entry = head_dt <= 0.012 && head_len <= 2.8 && excess > 0.96;
            let low_force_tick = low_force_land && excess > 0.52;
            if sharp_entry || low_force_tick {
                head_cut = Some(k);
            }
        }
        if let Some(k) = head_cut
            && n - k >= 3
        {
            points.drain(0..k);
            result.head = true;
        }
    }

    result
}

/// Returns `true` if any endpoint samples were trimmed.
pub fn trim_endpoint_hooks(points: &mut Vec<StrokePoint>) -> bool {
    trim_endpoint_hooks_detailed(points).any()
}

/// Smoothly catches up the causal One-Euro filter tail on pen lift so clean fast strokes end at
/// the true final raw sample `raw_tail_xy.last()`, while preserving anti-hook suppression.
///
/// `raw_tail_xy` holds the chronological raw `(x, y)` coordinates aligned to the end of `points`
/// (its last element corresponds to `points.last()`).
/// Returns `true` if `points` was modified.
pub fn catch_up_endpoint_to_raw_tail(
    points: &mut [StrokePoint],
    raw_tail_xy: &[(f32, f32)],
    preserve_anti_hooks: bool,
) -> bool {
    let n = points.len();
    if n < 2 || raw_tail_xy.is_empty() {
        return false;
    }
    let target_xy = *raw_tail_xy.last().unwrap();
    let last_pt = points[n - 1];
    let lag_dx = target_xy.0 - last_pt.x;
    let lag_dy = target_xy.1 - last_pt.y;
    let lag_dist = (lag_dx * lag_dx + lag_dy * lag_dy).sqrt();
    if lag_dist <= 1e-3 {
        return false;
    }

    // Guard against re-introducing an involuntary raw lift-off hook that strong smoothing had
    // attenuated below `trim_endpoint_hooks`'s threshold.
    let body_force = if preserve_anti_hooks && n >= 6 {
        let cum_len = compute_cum_len(points);
        let total_len = *cum_len.last().unwrap();
        let total_dt = last_pt.timestamp - points[0].timestamp;
        if total_len >= 10.0 && total_dt >= 0.030 {
            let bf = median_body_force(points);
            if let Some(((in_ux, in_uy), prev_kappa, ref1)) =
                incoming_tangent_and_kappa(points, &cum_len, n - 1)
            {
                let (c_ux, c_uy) = (lag_dx / lag_dist, lag_dy / lag_dist);
                let cross = in_ux * c_uy - in_uy * c_ux;
                let dot = (in_ux * c_ux + in_uy * c_uy).clamp(-1.0, 1.0);
                let catch_ang = cross.atan2(dot);
                let expected_ang = (0.5 * prev_kappa * lag_dist).clamp(-1.0, 1.0);
                let excess = (catch_ang - expected_ang).abs();
                let low_force_lift = bf > 0.03
                    && last_pt.force < (bf * 0.40).max(0.05)
                    && last_pt.force < points[ref1].force * 0.70;
                if excess > 1.50
                    || (lag_dist <= 4.5 && (excess > 0.87 || (low_force_lift && excess > 0.45)))
                {
                    return false;
                }
            }
            Some(bf)
        } else {
            None
        }
    } else {
        None
    };

    const MAX_BLEND: usize = 8;
    let blend_count = (n - 1).min(raw_tail_xy.len()).min(MAX_BLEND);
    if blend_count == 0 {
        return false;
    }

    let mut saved_xy = [(0.0f32, 0.0f32); MAX_BLEND];
    for step in 1..=blend_count {
        let rev_offset = blend_count - step;
        let pt_idx = n - 1 - rev_offset;
        let raw_idx = raw_tail_xy.len() - 1 - rev_offset;
        saved_xy[step - 1] = (points[pt_idx].x, points[pt_idx].y);
        let u = step as f32 / blend_count as f32;
        let w = u * u;
        points[pt_idx].x += (raw_tail_xy[raw_idx].0 - points[pt_idx].x) * w;
        points[pt_idx].y += (raw_tail_xy[raw_idx].1 - points[pt_idx].y) * w;
    }

    // Post-blend anti-hook verification: if uncovering the raw tail reveals a lift-off hook,
    // roll back the blend so the hook stays suppressed.
    if let Some(bf) = body_force {
        let blended_cum = compute_cum_len(points);
        if find_tail_hook_cut(points, &blended_cum, bf).is_some() {
            for step in 1..=blend_count {
                let rev_offset = blend_count - step;
                let pt_idx = n - 1 - rev_offset;
                points[pt_idx].x = saved_xy[step - 1].0;
                points[pt_idx].y = saved_xy[step - 1].1;
            }
            return false;
        }
    }

    true
}

/// Applies a gentle, corner-preserving zero-phase smoothing pass on stroke completion
/// when Clean Ink / stabilization is enabled, removing residual hand micro-wobble without
/// rounding intentional corners (`V`, `W`, `L`, `Z`, `h`, `r`), flattening tight loops
/// (`b`, `e`, `o`), or moving endpoints.
pub fn smooth_committed_points(points: &mut [StrokePoint], smoothing: f32) -> bool {
    let s = smoothing.clamp(0.0, 1.0);
    if s <= 1e-3 || points.len() < 5 {
        return false;
    }
    let passes = if s >= 0.45 { 2 } else { 1 };
    let base_strength = 0.14 + 0.22 * s;
    let max_disp = 0.35f32;
    let mut prev_xy: Vec<(f32, f32)> = Vec::with_capacity(points.len());
    let mut changed = false;

    for _ in 0..passes {
        prev_xy.clear();
        prev_xy.extend(points.iter().map(|p| (p.x, p.y)));
        for i in 1..(points.len() - 1) {
            let p0 = prev_xy[i - 1];
            let p1 = prev_xy[i];
            let p2 = prev_xy[i + 1];
            let dx01 = p1.0 - p0.0;
            let dy01 = p1.1 - p0.1;
            let d01 = (dx01 * dx01 + dy01 * dy01).sqrt();
            let dx12 = p2.0 - p1.0;
            let dy12 = p2.1 - p1.1;
            let d12 = (dx12 * dx12 + dy12 * dy12).sqrt();
            if d01 < 1e-4 || d12 < 1e-4 {
                continue;
            }
            let cos_turn = ((dx01 * dx12 + dy01 * dy12) / (d01 * d12)).clamp(-1.0, 1.0);
            // Lock sharp corners (turn >= 60 deg) so letter apexes stay crisp.
            let w_corner = ((cos_turn - 0.5) / 0.45).clamp(0.0, 1.0);
            if w_corner <= 1e-4 {
                continue;
            }
            let strength = base_strength * w_corner;
            let mid_x = 0.5 * (p0.0 + p2.0);
            let mid_y = 0.5 * (p0.1 + p2.1);
            let mut dx = (mid_x - p1.0) * strength;
            let mut dy = (mid_y - p1.1) * strength;
            let mag = (dx * dx + dy * dy).sqrt();
            if mag > max_disp {
                let scale = max_disp / mag;
                dx *= scale;
                dy *= scale;
            }
            if mag > 1e-5 {
                points[i].x = p1.0 + dx;
                points[i].y = p1.1 + dy;
                changed = true;
            }
        }
    }
    changed
}

/// Applies a late Apple Pencil estimation patch (`estimation_id`) to a point list in-place.
/// Returns the index of the patched point if found.
pub fn patch_estimated_point(
    points: &mut [StrokePoint],
    sample: NotatorInputSample,
) -> Option<usize> {
    if sample.estimation_id == 0 {
        return None;
    }
    let idx = points
        .iter()
        .rposition(|p| p.estimation_id == sample.estimation_id)?;
    let incoming = StrokePoint::from_input(sample);
    let target = &mut points[idx];
    target.force = incoming.force;
    target.altitude = incoming.altitude;
    target.azimuth_x = incoming.azimuth_x;
    target.azimuth_y = incoming.azimuth_y;
    target.roll_angle = incoming.roll_angle;
    Some(idx)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_euro_reduces_slow_jitter_while_tracking_fast_motion() {
        let mut filter = StrokeFilter::new(0.6);
        let mut raw_jitter = 0.0f32;
        let mut filtered_jitter = 0.0f32;

        // Slow line along y = 50 with +/- 1.5pt high-frequency jitter at 240Hz.
        for i in 0..80 {
            let jitter = if i % 2 == 0 { 1.5 } else { -1.5 };
            let raw_y = 50.0 + jitter;
            let sample = NotatorInputSample {
                x: i as f32 * 0.25,
                y: raw_y,
                timestamp: i as f64 / 240.0,
                force: 0.6,
                ..Default::default()
            };
            let out = filter.filter_sample(sample);
            if i >= 10 {
                raw_jitter += (raw_y - 50.0).abs();
                filtered_jitter += (out.y - 50.0).abs();
            }
        }
        assert!(
            filtered_jitter < raw_jitter * 0.45,
            "expected significant slow jitter reduction: raw={raw_jitter}, filtered={filtered_jitter}"
        );

        // Fast flick: 25 pt per 240Hz tick (~6000 pt/s). Lag should stay very small.
        let mut fast_filter = StrokeFilter::new(0.4);
        let mut last_raw_x = 0.0;
        let mut last_out_x = 0.0;
        for i in 0..30 {
            last_raw_x = i as f32 * 25.0;
            let sample = NotatorInputSample {
                x: last_raw_x,
                y: 100.0,
                timestamp: i as f64 / 240.0,
                force: 0.5,
                ..Default::default()
            };
            last_out_x = fast_filter.filter_sample(sample).x;
        }
        assert!(
            (last_raw_x - last_out_x).abs() < 4.5,
            "fast stroke lag too high: raw={last_raw_x}, out={last_out_x}"
        );
    }

    #[test]
    fn estimation_patch_updates_matching_sample() {
        let mut pts = vec![
            StrokePoint::from_input(NotatorInputSample {
                x: 10.0,
                y: 10.0,
                force: 0.2,
                estimation_id: 101,
                ..Default::default()
            }),
            StrokePoint::from_input(NotatorInputSample {
                x: 20.0,
                y: 15.0,
                force: 0.3,
                estimation_id: 102,
                ..Default::default()
            }),
        ];
        let patch = NotatorInputSample {
            x: 999.0, // position stays anchored to original filtered point
            y: 999.0,
            force: 0.92,
            altitude: 0.45,
            azimuth_x: 0.0,
            azimuth_y: 1.0,
            roll_angle: 1.25,
            estimation_id: 101,
            ..Default::default()
        };
        let patched_idx = patch_estimated_point(&mut pts, patch);
        assert_eq!(patched_idx, Some(0));
        assert!((pts[0].force - 0.92).abs() < 1e-5);
        assert!((pts[0].altitude - 0.45).abs() < 1e-5);
        assert!((pts[0].roll_angle - 1.25).abs() < 1e-5);
        assert!((pts[0].x - 10.0).abs() < 1e-5);
    }

    #[test]
    fn isotropic_one_euro_has_zero_anisotropic_stop_hook_on_slanted_strokes() {
        for &smoothing in &[0.20f32, 0.40, 0.75] {
            let mut filter = StrokeFilter::new(smoothing);
            let dir_x = 0.35f32;
            let dir_y = 2.0f32;
            let norm = (dir_x * dir_x + dir_y * dir_y).sqrt();
            let (ux, uy) = (dir_x / norm, dir_y / norm);
            let mut max_perp_err = 0.0f32;

            for i in 0..26 {
                let k = i.min(19) as f32; // Move steeply slanted, then stop for 6 frames.
                let sample = NotatorInputSample {
                    x: k * dir_x,
                    y: k * dir_y,
                    timestamp: i as f64 / 240.0,
                    force: 0.4,
                    ..Default::default()
                };
                let out = filter.filter_sample(sample);
                let perp = (out.x * (-uy) + out.y * ux).abs();
                max_perp_err = max_perp_err.max(perp);
            }
            assert!(
                max_perp_err < 1e-3,
                "anisotropic hook detected at smoothing={smoothing}: max_perp_err={max_perp_err}"
            );
        }
    }

    #[test]
    fn trim_endpoint_hooks_removes_pencil_lift_and_landing_hooks_without_clipping_letters() {
        // 1. Vertical stem with landing tick at start and low-force J-hook on lift.
        let mut stem = Vec::new();
        let dt = 1.0 / 240.0;
        stem.push(StrokePoint::from_input(NotatorInputSample {
            x: 11.8,
            y: 8.8,
            timestamp: 0.0,
            force: 0.03,
            ..Default::default()
        }));
        stem.push(StrokePoint::from_input(NotatorInputSample {
            x: 10.6,
            y: 9.6,
            timestamp: dt,
            force: 0.12,
            ..Default::default()
        }));
        for i in 0..22 {
            stem.push(StrokePoint::from_input(NotatorInputSample {
                x: 10.0,
                y: 10.0 + i as f32 * 1.1,
                timestamp: (i + 2) as f64 * dt,
                force: 0.35,
                ..Default::default()
            }));
        }
        // Lift-off J-hook curving sharply up-right in the final 12ms as force plunges.
        stem.push(StrokePoint::from_input(NotatorInputSample {
            x: 10.8,
            y: 33.4,
            timestamp: 24.0 * dt,
            force: 0.12,
            ..Default::default()
        }));
        stem.push(StrokePoint::from_input(NotatorInputSample {
            x: 12.6,
            y: 31.8,
            timestamp: 25.0 * dt,
            force: 0.02,
            ..Default::default()
        }));

        assert!(trim_endpoint_hooks(&mut stem));
        assert!(
            (stem.first().unwrap().x - 10.0).abs() < 0.7,
            "landing tick should be trimmed: first={:?}",
            stem.first()
        );
        assert!(
            (stem.last().unwrap().x - 10.0).abs() < 0.1,
            "lift-off hook should be trimmed: last={:?}",
            stem.last()
        );

        // 2. Intentional 'L' (down 18pt, right 10pt over 50ms) MUST NOT be trimmed.
        let mut letter_l = Vec::new();
        for i in 0..16 {
            letter_l.push(StrokePoint::from_input(NotatorInputSample {
                x: 10.0,
                y: 10.0 + i as f32 * 1.2,
                timestamp: i as f64 * dt,
                force: 0.35,
                ..Default::default()
            }));
        }
        for i in 1..=12 {
            letter_l.push(StrokePoint::from_input(NotatorInputSample {
                x: 10.0 + i as f32 * 0.85,
                y: 28.0,
                timestamp: (15 + i) as f64 * dt,
                force: 0.35,
                ..Default::default()
            }));
        }
        let orig_len = letter_l.len();
        assert!(!trim_endpoint_hooks(&mut letter_l));
        assert_eq!(letter_l.len(), orig_len);

        // 3. Short comma / dot (< 10pt) MUST NOT be trimmed.
        let mut comma: Vec<StrokePoint> = (0..8)
            .map(|i| {
                StrokePoint::from_input(NotatorInputSample {
                    x: 20.0 - i as f32 * 0.4,
                    y: 20.0 + i as f32 * 0.6,
                    timestamp: i as f64 * dt,
                    force: 0.3,
                    ..Default::default()
                })
            })
            .collect();
        assert!(!trim_endpoint_hooks(&mut comma));

        // 4. Tight handwritten loops ('b' and 'e', radius ~5pt) with natural lift-off force
        //    release MUST NOT be clipped at the end of the loop.
        let mut loop_e = Vec::new();
        let mut sf_e = StrokeFilter::new(0.20);
        let mut t = 0.0;
        for i in 0..8 {
            let u = i as f32 / 7.0;
            loop_e.push(sf_e.filter_sample(NotatorInputSample {
                x: 10.0 + u * 9.0,
                y: 20.0 - u * 1.0,
                timestamp: t,
                force: 0.35,
                ..Default::default()
            }));
            t += dt;
        }
        for i in 1..=32 {
            let u = i as f32 / 32.0;
            let ang = -u * (1.82 * std::f32::consts::PI);
            let force = if i > 29 {
                (0.35 - (i - 29) as f32 * 0.10).max(0.05)
            } else {
                0.35
            };
            loop_e.push(sf_e.filter_sample(NotatorInputSample {
                x: 14.0 + ang.cos() * 5.2,
                y: 19.5 + ang.sin() * 5.8,
                timestamp: t,
                force,
                ..Default::default()
            }));
            t += dt;
        }
        let e_len = loop_e.len();
        assert!(
            !trim_endpoint_hooks(&mut loop_e),
            "tight 'e' loop must not be clipped on natural lift"
        );
        assert_eq!(loop_e.len(), e_len);

        let mut loop_b = Vec::new();
        let mut sf_b = StrokeFilter::new(0.20);
        t = 0.0;
        for i in 0..20 {
            let u = i as f32 / 19.0;
            loop_b.push(sf_b.filter_sample(NotatorInputSample {
                x: 10.0,
                y: 5.0 + u * 23.0,
                timestamp: t,
                force: 0.38,
                ..Default::default()
            }));
            t += dt;
        }
        for i in 1..=30 {
            let u = i as f32 / 30.0;
            let ang = std::f32::consts::PI + u * (1.92 * std::f32::consts::PI);
            let force = if i > 27 {
                (0.38 - (i - 27) as f32 * 0.11).max(0.05)
            } else {
                0.38
            };
            loop_b.push(sf_b.filter_sample(NotatorInputSample {
                x: 15.2 + ang.cos() * 5.2,
                y: 22.0 + ang.sin() * 5.8,
                timestamp: t,
                force,
                ..Default::default()
            }));
            t += dt;
        }
        let b_len = loop_b.len();
        assert!(
            !trim_endpoint_hooks(&mut loop_b),
            "tight 'b' loop must not be clipped on natural lift"
        );
        assert_eq!(loop_b.len(), b_len);
    }

    #[test]
    fn smooth_committed_points_preserves_sharp_corners_and_endpoints() {
        let mut l_pts: Vec<StrokePoint> = (0..=10)
            .map(|i| {
                let (x, y) = if i <= 5 {
                    (0.0, i as f32 * 4.0)
                } else {
                    ((i - 5) as f32 * 4.0, 20.0)
                };
                StrokePoint::from_input(NotatorInputSample {
                    x,
                    y,
                    timestamp: i as f64 / 240.0,
                    ..Default::default()
                })
            })
            .collect();
        let corner_before = (l_pts[5].x, l_pts[5].y);
        let start_before = (l_pts[0].x, l_pts[0].y);
        let end_before = (l_pts[10].x, l_pts[10].y);
        smooth_committed_points(&mut l_pts, 0.30);
        assert_eq!((l_pts[5].x, l_pts[5].y), corner_before, "90-deg corner must stay sharp");
        assert_eq!((l_pts[0].x, l_pts[0].y), start_before);
        assert_eq!((l_pts[10].x, l_pts[10].y), end_before);
    }

    #[test]
    fn catch_up_fast_lift_reaches_true_sample_while_blocking_raw_lift_hooks() {
        let dt = 1.0 / 240.0;

        // 1. Clean fast curved lift at smoothing = 0.70 must end at true final sample.
        let mut filter = StrokeFilter::new(0.70);
        let mut filtered = Vec::new();
        let mut raw_xy = Vec::new();
        for i in 0..=20 {
            let ang = (i as f32 / 20.0) * std::f32::consts::FRAC_PI_2;
            let x = 100.0 + ang.cos() * 60.0;
            let y = 100.0 + ang.sin() * 60.0;
            raw_xy.push((x, y));
            filtered.push(filter.filter_sample(NotatorInputSample {
                x,
                y,
                timestamp: i as f64 * dt,
                force: if i >= 19 { 0.12 } else { 0.45 },
                ..Default::default()
            }));
        }
        let target = *raw_xy.last().unwrap();
        let lag_before = ((filtered.last().unwrap().x - target.0).powi(2)
            + (filtered.last().unwrap().y - target.1).powi(2))
        .sqrt();
        assert!(lag_before > 1.0, "expected measurable One-Euro lag before catch-up");

        let trim = trim_endpoint_hooks_detailed(&mut filtered);
        assert!(!trim.tail);
        assert!(catch_up_endpoint_to_raw_tail(&mut filtered, &raw_xy, true));
        let end = filtered.last().unwrap();
        assert!(
            (end.x - target.0).abs() < 1e-4 && (end.y - target.1).abs() < 1e-4,
            "curved fast lift did not reach true sample {:?}: got ({}, {})",
            target,
            end.x,
            end.y
        );

        // 2. Vertical stem with strong smoothing (0.95) and sudden low-force raw J-hook on final sample
        //    must NOT snap out to the raw hook.
        let mut hook_filter = StrokeFilter::new(0.95);
        let mut hook_pts = Vec::new();
        let mut hook_raw = Vec::new();
        for i in 0..=20 {
            let (x, y, force) = if i < 20 {
                (50.0, 20.0 + i as f32 * 1.2, 0.45)
            } else {
                (53.2, 41.5, 0.02)
            };
            hook_raw.push((x, y));
            hook_pts.push(hook_filter.filter_sample(NotatorInputSample {
                x,
                y,
                timestamp: i as f64 * dt,
                force,
                ..Default::default()
            }));
        }
        let hook_trim = trim_endpoint_hooks_detailed(&mut hook_pts);
        if !hook_trim.tail {
            assert!(
                !catch_up_endpoint_to_raw_tail(&mut hook_pts, &hook_raw, true),
                "catch-up must reject raw low-force lift-off hook"
            );
        }
        assert!(
            hook_pts.last().unwrap().x < 51.0,
            "hooked stem must stay near x=50: got {}",
            hook_pts.last().unwrap().x
        );
    }
}
