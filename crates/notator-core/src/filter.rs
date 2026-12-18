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

/// Isotropic 2D One-Euro adaptive low-pass filter (Casiez et al., CHI 2012) with
/// corner-release tracking.
/// Uses a single shared 2D speed magnitude `hypot(edx, edy)` so `x` and `y` always share the
/// exact same smoothing factor `alpha` (preserving straight lines at any angle and eliminating
/// anisotropic axis-lag hooks), while a jitter-immune 2-step directional corner detector releases
/// causal lag right at sharp letter corners (`w`, `v`, `z`, `L`, `M`) so straight legs never bow.
#[derive(Debug, Clone, Copy)]
pub struct OneEuro2D {
    min_cutoff: f32,
    beta: f32,
    d_cutoff: f32,
    x_filter: LowPass,
    y_filter: LowPass,
    dx_filter: LowPass,
    dy_filter: LowPass,
    tan_x_filter: LowPass,
    tan_y_filter: LowPass,
    slow_dx_filter: LowPass,
    slow_dy_filter: LowPass,
    last_pos: Option<(f32, f32)>,
    last_step_dir: Option<(f32, f32)>,
    dir_anchor: Option<(f32, f32)>,
    prev_dir: Option<(f32, f32)>,
    straight_run: u8,
    corner_boost: f32,
    pen_follow: f32,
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
            tan_x_filter: LowPass::new(),
            tan_y_filter: LowPass::new(),
            slow_dx_filter: LowPass::new(),
            slow_dy_filter: LowPass::new(),
            last_pos: None,
            last_step_dir: None,
            dir_anchor: None,
            prev_dir: None,
            straight_run: 0,
            corner_boost: 0.0,
            pen_follow: 0.0,
        }
    }

    pub fn filter(&mut self, x: f32, y: f32, dt: f32) -> (f32, f32) {
        let (fx, fy, _) = self.filter_with_motion(x, y, dt);
        (fx, fy)
    }

    fn filter_with_motion(&mut self, x: f32, y: f32, dt: f32) -> (f32, f32, bool) {
        let Some((prev_x, prev_y)) = self.last_pos else {
            self.last_pos = Some((x, y));
            self.dir_anchor = Some((x, y));
            self.last_step_dir = None;
            self.prev_dir = None;
            self.straight_run = 0;
            self.corner_boost = 0.0;
            self.dx_filter.filter(0.0, 1.0);
            self.dy_filter.filter(0.0, 1.0);
            self.tan_x_filter.reset();
            self.tan_y_filter.reset();
            self.slow_dx_filter.filter(0.0, 1.0);
            self.slow_dy_filter.filter(0.0, 1.0);
            return (self.x_filter.filter(x, 1.0), self.y_filter.filter(y, 1.0), false);
        };
        let dt = dt.clamp(1.0 / 1000.0, 0.1);
        let step_dx = x - prev_x;
        let step_dy = y - prev_y;
        let step_d = (step_dx * step_dx + step_dy * step_dy).sqrt();
        let dx = step_dx / dt;
        let dy = step_dy / dt;
        let a_d = smoothing_factor(dt, self.d_cutoff);
        let edx = self.dx_filter.filter(dx, a_d);
        let edy = self.dy_filter.filter(dy, a_d);
        let speed = (edx * edx + edy * edy).sqrt();
        let a_sd = smoothing_factor(dt, 1.0);
        let sdx = self.slow_dx_filter.filter(dx, a_sd);
        let sdy = self.slow_dy_filter.filter(dy, a_sd);
        let slow_speed = (sdx * sdx + sdy * sdy).sqrt();
        let cutoff = self.min_cutoff + self.beta * speed;
        let mut a = smoothing_factor(dt, cutoff);

        // Smooth decaying corner-release envelope: prevents a sudden 1-sample knee when exiting
        // sharp letter corners (`w`, `v`, `z`, `L`) while eliminating post-corner leg bowing.
        let previous_step = self.last_step_dir;
        self.corner_boost *= 0.58;
        let moving = step_d >= 0.25;
        if moving {
            let cur_step = (step_dx / step_d, step_dy / step_d);
            let step_dot = self
                .last_step_dir
                .map(|p| (p.0 * cur_step.0 + p.1 * cur_step.1).clamp(-1.0, 1.0));
            let step_consistent = step_dot.is_some_and(|d| d > 0.55);
            self.last_step_dir = Some(cur_step);

            let prev_straight = self.straight_run;
            if step_consistent {
                self.straight_run = self.straight_run.saturating_add(1);
            } else {
                self.straight_run = 0;
            }

            // Immediate sharp-vertex release: when the nib snaps decisively across a corner
            // out of a steady incoming leg (immune to back-and-forth glass tremor), drop lag
            // on the turn sample itself instead of waiting for two consistent exit steps.
            if prev_straight >= 1
                && step_d >= 0.50
                && speed >= 55.0
                && let Some(d) = step_dot
                && d < 0.65
            {
                let turn = ((0.65 - d) / 1.65).clamp(0.0, 1.0);
                let boost = turn.sqrt();
                self.corner_boost = self.corner_boost.max(boost);
                let _ = self.dx_filter.filter(dx, 0.80 * boost);
                let _ = self.dy_filter.filter(dy, 0.80 * boost);
                self.tan_x_filter.initialized = true;
                self.tan_x_filter.y = cur_step.0;
                self.tan_y_filter.initialized = true;
                self.tan_y_filter.y = cur_step.1;
            }

            if let Some((ax, ay)) = self.dir_anchor {
                let cdx = x - ax;
                let cdy = y - ay;
                let cdist = (cdx * cdx + cdy * cdy).sqrt();
                if step_consistent && cdist >= 0.70 {
                    let cur_dir = (cdx / cdist, cdy / cdist);
                    if let Some((pdx, pdy)) = self.prev_dir {
                        let dot = (pdx * cur_dir.0 + pdy * cur_dir.1).clamp(-1.0, 1.0);
                        if dot < 0.65 {
                            let turn = ((0.65 - dot) / 1.15).clamp(0.0, 1.0);
                            self.corner_boost = self.corner_boost.max(turn.sqrt());
                            // Re-align derivative filter on reversal so `speed` doesn't collapse to 0.
                            let _ = self.dx_filter.filter(dx, 0.65 * self.corner_boost);
                            let _ = self.dy_filter.filter(dy, 0.65 * self.corner_boost);
                        }
                    }
                    if cdist >= 1.4 {
                        self.prev_dir = Some(cur_dir);
                        self.dir_anchor = Some((x, y));
                    }
                } else if !step_consistent && cdist >= 3.0 {
                    // Re-anchor if jitter drifted without advancing cleanly.
                    self.dir_anchor = Some((x, y));
                }
            } else {
                self.dir_anchor = Some((x, y));
            }
        }
        if self.corner_boost > 0.02 {
            a = a + (0.94 - a).max(0.0) * self.corner_boost;
        }

        self.last_pos = Some((x, y));
        let fx = self.x_filter.filter(x, a);
        let fy = self.y_filter.filter(y, a);
        // Release only forward causal lag along an adaptive unit motion tangent so straight
        // runs stay free of cross-track tremor leakage, curves/loops track instantaneously, and
        // a sudden stop can never overshoot or snap backward.
        if self.pen_follow > 0.0 {
            if moving
                && let (Some((px, py)), Some((cx, cy))) = (previous_step, self.last_step_dir)
                && speed >= 42.0
            {
                let step_dot = (px * cx + py * cy).clamp(-1.0, 1.0);
                let agreement = ((step_dot - 0.25) / 0.50).clamp(0.0, 1.0);
                let bx = px + cx;
                let by = py + cy;
                let blen = (bx * bx + by * by).sqrt();
                if blen > 1e-4 && agreement > 0.0 {
                    let (bux, buy) = (bx / blen, by / blen);
                    let (tx_f, ty_f) = if !self.tan_x_filter.initialized {
                        (self.tan_x_filter.filter(bux, 1.0), self.tan_y_filter.filter(buy, 1.0))
                    } else {
                        let tlen = (self.tan_x_filter.y * self.tan_x_filter.y
                            + self.tan_y_filter.y * self.tan_y_filter.y)
                            .sqrt();
                        if tlen > 1e-4 {
                            let (tux, tuy) = (self.tan_x_filter.y / tlen, self.tan_y_filter.y / tlen);
                            let mis = 1.0 - (tux * bux + tuy * buy).clamp(-1.0, 1.0);
                            // Calm 1.5 Hz on straight runs (kills 9.4 Hz tremor cross-leakage);
                            // opens instantly when the bisector rotates around a curve or loop.
                            let t_cutoff = 1.5 + 2400.0 * (mis - 0.005).max(0.0);
                            let a_t = smoothing_factor(dt, t_cutoff);
                            (
                                self.tan_x_filter.filter(bux, a_t),
                                self.tan_y_filter.filter(buy, a_t),
                            )
                        } else {
                            (self.tan_x_filter.filter(bux, 1.0), self.tan_y_filter.filter(buy, 1.0))
                        }
                    };
                    let tlen = (tx_f * tx_f + ty_f * ty_f).sqrt();
                    if tlen > 1e-4 {
                        let (utx, uty) = (tx_f / tlen, ty_f / tlen);
                        let travel = ((speed - 42.0) / 38.0).clamp(0.0, 1.0);
                        let lag = (x - fx) * utx + (y - fy) * uty;
                        let advance = lag.max(0.0) * self.pen_follow * agreement * travel;
                        self.x_filter.y += advance * utx;
                        self.y_filter.y += advance * uty;
                    }
                }
            } else if !moving
                && slow_speed > 20.0
                && step_d > 0.02
                && (step_dx * sdx + step_dy * sdy) > 0.12 * step_d * slow_speed
            {
                // Slow precision writing: advance lag strictly along the calm 1.0 Hz velocity
                // direction while the nib is still advancing forward (zero overshoot on stops).
                let travel = ((slow_speed - 20.0) / 18.0).clamp(0.0, 1.0);
                let (utx, uty) = (sdx / slow_speed, sdy / slow_speed);
                let lag = (x - fx) * utx + (y - fy) * uty;
                let advance = lag.max(0.0) * (self.pen_follow * 0.78) * travel;
                self.x_filter.y += advance * utx;
                self.y_filter.y += advance * uty;
            }
        }
        (self.x_filter.y, self.y_filter.y, moving)
    }

    pub fn reset(&mut self) {
        self.x_filter.reset();
        self.y_filter.reset();
        self.dx_filter.reset();
        self.dy_filter.reset();
        self.tan_x_filter.reset();
        self.tan_y_filter.reset();
        self.slow_dx_filter.reset();
        self.slow_dy_filter.reset();
        self.last_pos = None;
        self.last_step_dir = None;
        self.dir_anchor = None;
        self.prev_dir = None;
        self.straight_run = 0;
        self.corner_boost = 0.0;
    }
}

/// Full per-stroke input filter: isotropic 2D One-Euro on (x, y) + lightweight EMA on
/// force, altitude, azimuth unit vector, and Pencil Pro barrel roll.
#[derive(Debug, Clone)]
pub struct StrokeFilter {
    pub(crate) zoom: f32,
    smoothing: f32,
    pos_filter: OneEuro2D,
    force_ema: LowPass,
    dforce_ema: LowPass,
    altitude_ema: LowPass,
    az_x_ema: LowPass,
    az_y_ema: LowPass,
    roll_cos_ema: LowPass,
    roll_sin_ema: LowPass,
    last_timestamp: Option<f64>,
}

impl StrokeFilter {
    /// Creates a filter tuned from the user-facing `smoothing` knob in `[0.0, 1.0]`.
    /// - `0.0`: bypasses spatial smoothing (zero lag).
    /// - `0.2..0.4`: nimble low-lag live feel while suppressing 240Hz micro-jitter
    ///   (paired with corner-preserving Taubin polishing for silky glass-slip removal).
    /// - `1.0`: strong calligraphy stabilization.
    pub fn new(smoothing: f32) -> Self {
        let s = smoothing.clamp(0.0, 1.0);
        // Snappy perceptual cutoff curve: kills 240Hz micro-jitter with minimal causal lag while
        // corner-segmented zero-phase smoothing polishes mid-frequency hand wobble right behind the nib.
        let min_cutoff = 18.0 * (3.2_f32 / 18.0).powf(s);
        let beta = 0.28 * (0.075_f32 / 0.28).powf(s);
        Self {
            zoom: 1.0,
            smoothing: s,
            pos_filter: OneEuro2D::new(min_cutoff, beta, 8.0),
            force_ema: LowPass::new(),
            dforce_ema: LowPass::new(),
            altitude_ema: LowPass::new(),
            az_x_ema: LowPass::new(),
            az_y_ema: LowPass::new(),
            roll_cos_ema: LowPass::new(),
            roll_sin_ema: LowPass::new(),
            last_timestamp: None,
        }
    }

    pub fn reset(&mut self) {
        self.pos_filter.reset();
        self.force_ema.reset();
        self.dforce_ema.reset();
        self.altitude_ema.reset();
        self.az_x_ema.reset();
        self.az_y_ema.reset();
        self.roll_cos_ema.reset();
        self.roll_sin_ema.reset();
        self.last_timestamp = None;
    }

    /// Synchronizes force and altitude EMA state after a late estimation patch updates the
    /// latest sample in-place, preventing subsequent samples and predicted tails from snapping
    /// back toward stale pre-patch estimates.
    pub fn sync_dynamics(&mut self, force: f32, altitude: f32) {
        self.force_ema.initialized = true;
        self.force_ema.y = force;
        self.dforce_ema.reset();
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

        let mut moving = false;
        if self.smoothing > 1e-3 {
            // Motion thresholds describe the hand moving on the glass.
            let (x, y) = (pt.x * self.zoom, pt.y * self.zoom);
            let (fx, fy, advanced) = self.pos_filter.filter_with_motion(x, y, dt);
            moving = advanced;
            pt.x = fx / self.zoom;
            pt.y = fy / self.zoom;
        }

        self.filter_dynamics_in_place(&mut pt, moving, dt);
        pt
    }

    pub(crate) fn enable_pen_response(&mut self) {
        self.pos_filter.pen_follow = 0.96 * (1.0 - 0.40 * self.smoothing * self.smoothing);
    }

    /// Filters a UIKit ephemeral predicted sample on a transient clone of the active filter.
    /// Bridges any causal One-Euro lag cleanly toward the live nib + predicted trajectory
    /// while scaling reach smoothly with stabilization and stroke speed so curves & slowdowns
    /// never rubber-band or jitter.
    pub fn filter_predicted_sample(
        &mut self,
        sample: NotatorInputSample,
        prev_pos: (f32, f32),
        tip_tangent: Option<(f32, f32)>,
        tip_speed_pt_per_sec: f32,
    ) -> StrokePoint {
        let mut pt = StrokePoint::from_input(sample);
        let dx = pt.x - prev_pos.0;
        let dy = pt.y - prev_pos.1;
        let dist = (dx * dx + dy * dy).sqrt();

        if dist > 1e-4 {
            // Scale lookahead reach smoothly with stabilization AND stroke speed:
            // - Brisk everyday writing at low/mid stabilization gets full low-latency reach right under the nib.
            // - High stabilization or slow precision curves calmly attenuate predicted overshoot so the tip
            //   never twitches or retracts abruptly when UIKit prediction fluctuates.
            let stab_blend = (0.84 - 0.34 * self.smoothing).clamp(0.44, 0.84);
            let speed_gate = ((tip_speed_pt_per_sec * self.zoom - 15.0) / 110.0).clamp(0.28, 1.0);
            let mut blend = stab_blend * speed_gate;

            if let Some((tx, ty)) = tip_tangent {
                let dot = ((dx / dist) * tx + (dy / dist) * ty).clamp(-1.0, 1.0);
                // Slightly broader alignment guard under higher stabilization keeps curved turns silky.
                let guard_dot = 0.35 + 0.25 * self.smoothing;
                if dot < guard_dot {
                    let align = ((dot + 0.45) / (guard_dot + 0.45)).clamp(0.14, 1.0);
                    blend *= align * align;
                }
            }
            let max_step = (11.5 - 4.0 * self.smoothing).clamp(6.0, 11.5) / self.zoom;
            let step = (dist * blend).min(max_step);
            let scale = step / dist;
            pt.x = prev_pos.0 + dx * scale;
            pt.y = prev_pos.1 + dy * scale;
        }

        self.filter_dynamics_in_place(&mut pt, false, 1.0 / 240.0);
        pt
    }

    fn filter_dynamics_in_place(&mut self, pt: &mut StrokePoint, moving: bool, dt: f32) {
        // Rate-sensitive dt-aware 1D pressure filter: crushes high-frequency Bluetooth force
        // ripple on steady plateaus while snapping open symmetrically for downstroke accents,
        // upstroke hairlines, and pen lifts.
        let dt = dt.clamp(1.0 / 480.0, 0.05);
        let base_force_cutoff = 14.0 - 6.0 * self.smoothing;
        let base_force_alpha = smoothing_factor(dt, base_force_cutoff);
        let mut force_alpha = if self.force_ema.initialized && pt.force < self.force_ema.y {
            base_force_alpha.max(smoothing_factor(dt, 45.0))
        } else {
            base_force_alpha
        };
        if self.force_ema.initialized {
            let delta = (pt.force - self.force_ema.y).abs();
            let dforce = (pt.force - self.force_ema.y) / dt;
            let edforce = self.dforce_ema.filter(dforce, smoothing_factor(dt, 18.0));
            // Open only on moving strokes so stationary dots retain peak force without overfilling.
            if moving && self.pos_filter.pen_follow > 0.0 {
                let step_accent = ((delta - 0.04) / 0.14).clamp(0.0, 1.0);
                let rate_accent = ((edforce.abs() - 1.2) / 6.0).clamp(0.0, 1.0);
                let accent = step_accent.max(rate_accent);
                let target_alpha = 0.96;
                force_alpha += (target_alpha - force_alpha) * accent;
            }
        } else {
            self.dforce_ema.filter(0.0, 1.0);
        }
        let alt_alpha = 0.35 - 0.14 * self.smoothing;
        // Azimuth jitters noticeably when Pencil is held upright; strong vector EMA stabilizes nibs.
        let az_alpha = 0.22 - 0.08 * self.smoothing;
        // Circular EMA on barrel roll keeps Pencil Pro rotation silky without 0/2pi wrap glitches.
        let roll_alpha = 0.42 - 0.14 * self.smoothing;

        pt.force = self.force_ema.filter(pt.force, force_alpha);
        pt.altitude = self.altitude_ema.filter(pt.altitude, alt_alpha);

        let ax = self.az_x_ema.filter(pt.azimuth_x, az_alpha);
        let ay = self.az_y_ema.filter(pt.azimuth_y, az_alpha);
        let alen = (ax * ax + ay * ay).sqrt();
        if alen > 1e-4 {
            pt.azimuth_x = ax / alen;
            pt.azimuth_y = ay / alen;
        }

        let rc = self.roll_cos_ema.filter(pt.roll_angle.cos(), roll_alpha);
        let rs = self.roll_sin_ema.filter(pt.roll_angle.sin(), roll_alpha);
        if rc * rc + rs * rs > 1e-6 {
            pt.roll_angle = rs.atan2(rc);
        }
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

fn compute_cum_len(points: &[StrokePoint], zoom: f32) -> Vec<f32> {
    let mut cum_len = Vec::with_capacity(points.len());
    cum_len.push(0.0f32);
    for w in points.windows(2) {
        let dx = w[1].x - w[0].x;
        let dy = w[1].y - w[0].y;
        cum_len.push(*cum_len.last().unwrap() + (dx * dx + dy * dy).sqrt() * zoom);
    }
    cum_len
}

fn median_body_force(points: &[StrokePoint]) -> f32 {
    let lo = points.len() / 5;
    let hi = ((points.len() * 4) / 5).max(lo + 1);
    let mut body_forces: Vec<f32> = points[lo..hi].iter().map(|p| p.force).collect();
    let mid = body_forces.len() / 2;
    *body_forces.select_nth_unstable_by(mid, f32::total_cmp).1
}

/// Estimates incoming unit tangent and signed curvature right before `points[k]`.
fn incoming_tangent_and_kappa(
    points: &[StrokePoint],
    cum_len: &[f32],
    k: usize,
    zoom: f32,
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
    if in_d * zoom < 0.5 {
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
        if p_d * zoom >= 0.5 {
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

fn find_tail_hook_cut(points: &[StrokePoint], cum_len: &[f32], body_force: f32, zoom: f32) -> Option<usize> {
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
        if tail_dt > 0.018 || tail_len > (total_len * 0.20).min(5.5) {
            break;
        }
        if tail_len < 0.15 {
            continue;
        }
        let Some(((in_ux, in_uy), prev_kappa, ref1)) =
            incoming_tangent_and_kappa(points, cum_len, k, zoom)
        else {
            continue;
        };

        let t_dx = end_pt.x - points[k].x;
        let t_dy = end_pt.y - points[k].y;
        let t_d = (t_dx * t_dx + t_dy * t_dy).sqrt();
        if t_d * zoom < 0.1 {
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
            if sd * zoom > 0.25 {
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
        let sharp_hook = tail_dt <= 0.016 && tail_len <= 5.0 && max_excess > 0.87;
        let low_force_flick = low_force_lift && tail_len <= 5.5 && max_excess > 0.45;
        let reversal = tail_len <= 3.0 && max_excess > 1.50;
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
    trim_hooks_at_zoom(points, 1.0)
}

pub(crate) fn trim_hooks_at_zoom(points: &mut Vec<StrokePoint>, zoom: f32) -> EndpointTrimResult {
    let mut result = EndpointTrimResult::default();
    if points.len() < 6 {
        return result;
    }

    let mut cum_len = compute_cum_len(points, zoom);
    let total_len = *cum_len.last().unwrap();
    let total_dt = points.last().unwrap().timestamp - points[0].timestamp;
    // Leave dots, punctuation, accents, and very short strokes untouched.
    if total_len < 10.0 || total_dt < 0.030 {
        return result;
    }

    let body_force = median_body_force(points);

    // 1. Trim terminal lift-off hook (only final <= 18 ms and <= 4.0 pt of nib detachment).
    if let Some(k) = find_tail_hook_cut(points, &cum_len, body_force, zoom)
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
            if out_d * zoom < 0.5 {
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
                if n_d * zoom >= 0.5 {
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
            if h_d * zoom < 0.1 {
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
    catch_up_at_zoom(points, raw_tail_xy, preserve_anti_hooks, 1.0).is_some()
}

pub(crate) fn catch_up_at_zoom(
    points: &mut [StrokePoint],
    raw_tail_xy: &[(f32, f32)],
    preserve_anti_hooks: bool,
    zoom: f32,
) -> Option<usize> {
    let n = points.len();
    if n < 2 || raw_tail_xy.is_empty() {
        return None;
    }
    let target_xy = *raw_tail_xy.last().unwrap();
    let last_pt = points[n - 1];
    let lag_dx = target_xy.0 - last_pt.x;
    let lag_dy = target_xy.1 - last_pt.y;
    let lag_dist = (lag_dx * lag_dx + lag_dy * lag_dy).sqrt();
    if lag_dist * zoom <= 1e-3 {
        return None;
    }

    // Guard against re-introducing an involuntary raw lift-off hook that strong smoothing had
    // attenuated below `trim_endpoint_hooks`'s threshold.
    let body_force = if preserve_anti_hooks && n >= 6 {
        let cum_len = compute_cum_len(points, zoom);
        let total_len = *cum_len.last().unwrap();
        let total_dt = last_pt.timestamp - points[0].timestamp;
        if total_len >= 10.0 && total_dt >= 0.030 {
            let bf = median_body_force(points);
            if let Some(((in_ux, in_uy), prev_kappa, ref1)) =
                incoming_tangent_and_kappa(points, &cum_len, n - 1, zoom)
            {
                let (c_ux, c_uy) = (lag_dx / lag_dist, lag_dy / lag_dist);
                let cross = in_ux * c_uy - in_uy * c_ux;
                let dot = (in_ux * c_ux + in_uy * c_uy).clamp(-1.0, 1.0);
                let catch_ang = cross.atan2(dot);
                let expected_ang = (0.5 * prev_kappa * lag_dist * zoom).clamp(-1.0, 1.0);
                let excess = (catch_ang - expected_ang).abs();
                let low_force_lift = bf > 0.03
                    && last_pt.force < (bf * 0.40).max(0.05)
                    && last_pt.force < points[ref1].force * 0.70;
                if excess > 1.50
                    || (lag_dist * zoom <= 4.5 && (excess > 0.87 || (low_force_lift && excess > 0.45)))
                {
                    return None;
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
        return None;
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
        let blended_cum = compute_cum_len(points, zoom);
        if find_tail_hook_cut(points, &blended_cum, bf, zoom).is_some() {
            for step in 1..=blend_count {
                let rev_offset = blend_count - step;
                let pt_idx = n - 1 - rev_offset;
                points[pt_idx].x = saved_xy[step - 1].0;
                points[pt_idx].y = saved_xy[step - 1].1;
            }
            return None;
        }
    }

    Some(n - blend_count)
}

/// Evaluates a polyline `pts` with monotonic cumulative arc lengths `cum_len` at exact
/// arc-length position `target_s`, advancing `cursor` monotonically in O(1) amortized time.
#[inline]
fn eval_at_arc_len(
    pts: &[(f32, f32)],
    cum_len: &[f32],
    target_s: f32,
    cursor: &mut usize,
) -> (f32, f32) {
    let last = pts.len() - 1;
    if target_s <= 0.0 {
        return pts[0];
    }
    if target_s >= cum_len[last] {
        return pts[last];
    }
    while *cursor + 1 < last && cum_len[*cursor + 1] < target_s {
        *cursor += 1;
    }
    while *cursor > 0 && cum_len[*cursor] > target_s {
        *cursor -= 1;
    }
    let s0 = cum_len[*cursor];
    let s1 = cum_len[*cursor + 1];
    let seg = s1 - s0;
    let t = if seg > 1e-5 {
        ((target_s - s0) / seg).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let a = pts[*cursor];
    let b = pts[*cursor + 1];
    (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t)
}

#[inline]
fn rebuild_cum_len_slice(pts: &[(f32, f32)], cum: &mut [f32]) -> f32 {
    cum[0] = 0.0;
    for i in 1..pts.len() {
        let dx = pts[i].0 - pts[i - 1].0;
        let dy = pts[i].1 - pts[i - 1].1;
        cum[i] = cum[i - 1] + (dx * dx + dy * dy).sqrt();
    }
    cum[pts.len() - 1]
}

#[inline]
fn turn_components(pb: (f32, f32), p: (f32, f32), pf: (f32, f32)) -> Option<(f32, f32)> {
    let dx0 = p.0 - pb.0;
    let dy0 = p.1 - pb.1;
    let d0 = (dx0 * dx0 + dy0 * dy0).sqrt();
    let dx1 = pf.0 - p.0;
    let dy1 = pf.1 - p.1;
    let d1 = (dx1 * dx1 + dy1 * dy1).sqrt();
    if d0 < 1e-4 || d1 < 1e-4 {
        return None;
    }
    let cross = (dx0 * dy1 - dy0 * dx1) / (d0 * d1);
    let dot = ((dx0 * dx1 + dy0 * dy1) / (d0 * d1)).clamp(-1.0, 1.0);
    Some((cross, dot))
}

#[inline]
fn loop_turn(pb: (f32, f32), p: (f32, f32), pf: (f32, f32)) -> Option<f32> {
    let (cross, dot) = turn_components(pb, p, pf)?;
    // Straight legs cannot pass the loop test. Avoid atan2 for these on every sample.
    if dot >= 0.12_f32.cos() {
        return None;
    }
    Some(cross.atan2(dot))
}

/// Unified stateless, corner-segmented, variation-diminishing zero-phase polyline smoother.
///
/// Computes the smoothed target purely from immutable `raw_xy` into `buf_a` (zero heap
/// allocations when backed by stack buffers):
/// 1. Dual-scale corner detection (`d_short = 2.0 pt`, `d_med = 4.2 pt`) locks genuine letter
///    corners (`w`, `v`, `z`, `L`, `M`, `N`, `A`, `K`) while ignoring both straight-line tremor
///    (`cos_med ≈ 1`) and smooth tight loops (`o`, `e`, `cos_short > 0.85`).
/// 2. Two linear sweeps compute `max_span[i]`: arc-length distance to the nearest corner barrier.
///    Every point's symmetric kernel radius is clamped to `max_span[i]`, making cross-corner
///    bleeding between legs of a `w` mathematically impossible.
/// 3. Strictly convex 5-tap Gaussian `[1, 4, 6, 4, 1]/16` arc-length passes polish wobble onto
///    clean straight legs or arcs without ever creating Gibbs bumps or curvature sign flips.
/// 4. A curvature-consistent radial restore activates *only* on genuine constant-sign arcs well
///    away from corners so tight circles (`o`, `e`) preserve ~99% of their radius with zero shrinkage.
#[allow(clippy::too_many_arguments)]
fn smooth_polyline_in_buffers(
    raw_xy: &[(f32, f32)],
    buf_a: &mut [(f32, f32)],
    buf_b: &mut [(f32, f32)],
    cum: &mut [f32],
    is_corner: &mut [bool],
    max_span: &mut [f32],
    left_is_endpoint: bool,
    right_is_endpoint: bool,
    smoothing: f32,
) -> bool {
    let m = raw_xy.len();
    let s = smoothing.clamp(0.0, 1.0);
    if s <= 1e-3 || m < 5 {
        buf_a.copy_from_slice(raw_xy);
        return false;
    }

    let total_len0 = rebuild_cum_len_slice(raw_xy, cum);
    if total_len0 < 4.0 {
        buf_a.copy_from_slice(raw_xy);
        return false;
    }

    // 1. Dual-scale corner detection on immutable `raw_xy`.
    is_corner.fill(false);
    let short_span = 2.0f32;
    let med_span = 4.2f32;
    let mut sb = 0usize;
    let mut sf = 0usize;
    let mut mb = 0usize;
    let mut mf = 0usize;
    for i in 1..(m - 1) {
        let si = cum[i];
        let edge_d = si.min(total_len0 - si);
        let ds = short_span.min(edge_d);
        if ds < 0.55 {
            continue;
        }
        let psb = eval_at_arc_len(raw_xy, cum, si - ds, &mut sb);
        let psf = eval_at_arc_len(raw_xy, cum, si + ds, &mut sf);
        let Some((_, cos_s)) = turn_components(psb, raw_xy[i], psf) else {
            continue;
        };
        if cos_s < 0.35 {
            is_corner[i] = true;
            continue;
        }
        if cos_s < 0.72 {
            let dm = med_span.min(edge_d);
            if dm >= 0.90 {
                let pmb = eval_at_arc_len(raw_xy, cum, si - dm, &mut mb);
                let pmf = eval_at_arc_len(raw_xy, cum, si + dm, &mut mf);
                if let Some((_, cos_m)) = turn_components(pmb, raw_xy[i], pmf)
                    && cos_m < 0.74
                {
                    is_corner[i] = true;
                }
            }
        }
    }

    // 2. Compute distance to nearest corner/endpoint barrier so legs never bleed across corners.
    let mut last_barrier = if left_is_endpoint { 0.0f32 } else { -1.0e6f32 };
    for i in 0..m {
        if is_corner[i] {
            last_barrier = cum[i];
        }
        max_span[i] = (cum[i] - last_barrier).max(0.0);
    }
    let mut next_barrier = if right_is_endpoint {
        total_len0
    } else {
        total_len0 + 1.0e6
    };
    for i in (0..m).rev() {
        if is_corner[i] {
            next_barrier = cum[i];
        }
        max_span[i] = max_span[i].min((next_barrier - cum[i]).max(0.0));
    }

    // 3. Pure convex 5-tap Gaussian [1, 4, 6, 4, 1]/16 arc-length passes (variation-diminishing).
    let passes: usize = if s >= 0.65 {
        3
    } else if s >= 0.22 {
        2
    } else {
        1
    };
    let r_span = 1.6 + 1.5 * s;
    let alpha_smooth = (0.58 + 0.32 * s).min(0.90);
    let max_total_disp = 0.55 + 0.65 * s;

    buf_a.copy_from_slice(raw_xy);
    for _ in 0..passes {
        let total = rebuild_cum_len_slice(buf_a, cum);
        buf_b[0] = buf_a[0];
        buf_b[m - 1] = buf_a[m - 1];
        let mut cm2 = 0usize;
        let mut cm1 = 0usize;
        let mut cp1 = 0usize;
        let mut cp2 = 0usize;
        for i in 1..(m - 1) {
            let si = cum[i];
            let d = r_span.min(max_span[i]).min(si).min(total - si);
            if d < 0.35 {
                buf_b[i] = buf_a[i];
                continue;
            }
            let pm2 = eval_at_arc_len(buf_a, cum, si - d, &mut cm2);
            let pm1 = eval_at_arc_len(buf_a, cum, si - 0.5 * d, &mut cm1);
            let pp1 = eval_at_arc_len(buf_a, cum, si + 0.5 * d, &mut cp1);
            let pp2 = eval_at_arc_len(buf_a, cum, si + d, &mut cp2);
            let p = buf_a[i];
            let gx = (pm2.0 + 4.0 * pm1.0 + 6.0 * p.0 + 4.0 * pp1.0 + pp2.0) * 0.0625;
            let gy = (pm2.1 + 4.0 * pm1.1 + 6.0 * p.1 + 4.0 * pp1.1 + pp2.1) * 0.0625;
            buf_b[i] = (
                p.0 + (gx - p.0) * alpha_smooth,
                p.1 + (gy - p.1) * alpha_smooth,
            );
        }
        buf_a.copy_from_slice(buf_b);
    }

    // 4. Curvature-consistent loop radius preservation: activates strictly on constant-sign
    //    smooth arcs well away from corners (`o`, `e`, `c`, `S`).
    let total = rebuild_cum_len_slice(buf_a, cum);
    buf_b.copy_from_slice(buf_a);
    let restore_k = (0.25 * passes as f32 * alpha_smooth).min(0.68);
    let mut cb2 = 0usize;
    let mut cb1 = 0usize;
    let mut cf1 = 0usize;
    let mut cf2 = 0usize;
    for i in 1..(m - 1) {
        let si = cum[i];
        if max_span[i] >= r_span * 1.1 && si >= 2.0 * r_span && (total - si) >= 2.0 * r_span {
            let pb2 = eval_at_arc_len(buf_a, cum, si - 2.0 * r_span, &mut cb2);
            let pb1 = eval_at_arc_len(buf_a, cum, si - r_span, &mut cb1);
            let pf1 = eval_at_arc_len(buf_a, cum, si + r_span, &mut cf1);
            let pf2 = eval_at_arc_len(buf_a, cum, si + 2.0 * r_span, &mut cf2);
            let p = buf_a[i];
            if let Some(ac) = loop_turn(pb1, p, pf1)
                && let Some(ab) = loop_turn(pb2, pb1, p)
                && let Some(af) = loop_turn(p, pf1, pf2)
            {
                let same_sign =
                    (ab > 0.12 && ac > 0.12 && af > 0.12) || (ab < -0.12 && ac < -0.12 && af < -0.12);
                if same_sign {
                    let min_a = ab.abs().min(ac.abs()).min(af.abs());
                    let g_curv = ((min_a - 0.12) / 0.14).clamp(0.0, 1.0);
                    let steady = ((ab.abs().min(af.abs()) / ac.abs().max(1e-4) - 0.35) / 0.40)
                        .clamp(0.0, 1.0);
                    let w = g_curv * steady * restore_k;
                    if w > 1e-4 {
                        let mid_x = 0.5 * (pb1.0 + pf1.0);
                        let mid_y = 0.5 * (pb1.1 + pf1.1);
                        buf_b[i] = (p.0 - (mid_x - p.0) * w, p.1 - (mid_y - p.1) * w);
                    }
                }
            }
        }

        // Bound total displacement from original anchor to preserve letter intent.
        let mut nx = buf_b[i].0;
        let mut ny = buf_b[i].1;
        let odx = nx - raw_xy[i].0;
        let ody = ny - raw_xy[i].1;
        let omag = (odx * odx + ody * ody).sqrt();
        if omag > max_total_disp {
            let sc = max_total_disp / omag;
            nx = raw_xy[i].0 + odx * sc;
            ny = raw_xy[i].1 + ody * sc;
        }
        buf_b[i] = (nx, ny);
    }
    buf_a.copy_from_slice(buf_b);
    true
}

/// Applies the corner-segmented, zero-phase, variation-diminishing Clean Ink smoother to a
/// completed stroke when stabilization is enabled.
///
/// Straight legs of sharp-cornered letters (`W`, `V`, `Z`, `L`, `M`) stay dead-straight with zero
/// bumps or corner rounding, hand wobble along smooth strokes is polished cleanly, and tight loops
/// (`b`, `e`, `o`, `a`) retain their full radius.
pub fn smooth_committed_points(points: &mut [StrokePoint], smoothing: f32) -> bool {
    let s = smoothing.clamp(0.0, 1.0);
    let n = points.len();
    if s <= 1e-3 || n < 5 {
        return false;
    }

    let orig_xy: Vec<(f32, f32)> = points.iter().map(|p| (p.x, p.y)).collect();
    let mut buf_a = orig_xy.clone();
    let mut buf_b = orig_xy.clone();
    let mut cum = vec![0.0f32; n];
    let mut is_corner = vec![false; n];
    let mut max_span = vec![0.0f32; n];

    if !smooth_polyline_in_buffers(
        &orig_xy,
        &mut buf_a,
        &mut buf_b,
        &mut cum,
        &mut is_corner,
        &mut max_span,
        true,
        true,
        s,
    ) {
        return false;
    }

    let mut changed = false;
    for i in 1..(n - 1) {
        let dx = buf_a[i].0 - points[i].x;
        let dy = buf_a[i].1 - points[i].y;
        if dx * dx + dy * dy > 1e-10 {
            points[i].x = buf_a[i].0;
            points[i].y = buf_a[i].1;
            changed = true;
        }
    }
    changed
}

/// Stateless progressive live trailing-window stabilization ("StreamLine").
///
/// Evaluates the exact same corner-segmented, variation-diminishing zero-phase target directly
/// from immutable `raw_anchor` using fixed stack buffers (ZERO heap allocations on the 240Hz
/// touch path!). Unlike cumulative sliding-window filters (which over-smooth and ring as the
/// window passes), every settled sample converges cleanly once behind the nib and freezes at its
/// exact final committed position — yielding zero bumps on `w`/`v`/`z`/`L` and zero pop on lift.
///
/// Returns the earliest modified point index so `IncrementalTessellator::rebuild_from_raw_index`
/// re-tessellates only the tiny trailing tail.
pub fn smooth_trailing_window(
    points: &mut [StrokePoint],
    raw_anchor: &[StrokePoint],
    smoothing: f32,
) -> Option<usize> {
    smooth_window_at_zoom(points, raw_anchor, smoothing, 1.0, false)
}

pub(crate) fn smooth_window_at_zoom(
    points: &mut [StrokePoint],
    raw_anchor: &[StrokePoint],
    smoothing: f32,
    zoom: f32,
    settling: bool,
) -> Option<usize> {
    const MAX_WIN: usize = 48;
    let s = smoothing.clamp(0.0, 1.0);
    let n = points.len();
    if s <= 1e-3 || n < 7 || raw_anchor.len() != n {
        return None;
    }

    // Bound the active window by actual kernel arc-length support (min 16 pts, max 48 pts)
    // so fast/brisk strokes avoid re-smoothing dozens of already-settled points behind the nib.
    let min_win_start = n.saturating_sub(MAX_WIN);
    let mut win_start = min_win_start;
    if n > 16 {
        let passes = if s >= 0.65 {
            3.0f32
        } else if s >= 0.22 {
            2.0
        } else {
            1.0
        };
        let r_span = 1.6 + 1.5 * s;
        let needed_arc = (passes + 2.0) * r_span + 16.0;
        let mut arc_back = 0.0f32;
        let mut idx = n - 1;
        while idx > min_win_start {
            let p1 = raw_anchor[idx];
            let p0 = raw_anchor[idx - 1];
            let dx = (p1.x - p0.x) * zoom;
            let dy = (p1.y - p0.y) * zoom;
            arc_back += (dx * dx + dy * dy).sqrt();
            idx -= 1;
            if (n - idx) >= 16 && arc_back >= needed_arc {
                break;
            }
        }
        win_start = idx;
    }
    let win_len = n - win_start;
    if win_len < 7 {
        return None;
    }

    // Stack-allocated fixed buffers -> ZERO heap allocations on the 240Hz touch path!
    let mut orig_xy = [(0.0f32, 0.0f32); MAX_WIN];
    let mut buf_a = [(0.0f32, 0.0f32); MAX_WIN];
    let mut buf_b = [(0.0f32, 0.0f32); MAX_WIN];
    let mut cum = [0.0f32; MAX_WIN];
    let mut is_corner = [false; MAX_WIN];
    let mut max_span = [0.0f32; MAX_WIN];

    for k in 0..win_len {
        let o = raw_anchor[win_start + k];
        orig_xy[k] = (o.x * zoom, o.y * zoom);
    }

    if !smooth_polyline_in_buffers(
        &orig_xy[..win_len],
        &mut buf_a[..win_len],
        &mut buf_b[..win_len],
        &mut cum[..win_len],
        &mut is_corner[..win_len],
        &mut max_span[..win_len],
        win_start == 0,
        true,
        s,
    ) {
        return None;
    }

    // When `win_start > 0`, keep an 8-point read-only left context margin so interior points see
    // the exact same left context as the full stroke and never wobble at the window boundary.
    let edit_start = if win_start == 0 { 1 } else { 8 };
    // At lift the body is already final. Settle only the fading tip and keep
    // endpoint catch-up intact, with a subpixel cap on each adjustment.
    let (edit_start, edit_end) = if settling {
        (edit_start.max(win_len.saturating_sub(6)), win_len - 1)
    } else {
        (edit_start, win_len - 2)
    };
    if edit_start >= edit_end {
        return None;
    }

    let mut first_changed: Option<usize> = None;
    for k in edit_start..edit_end {
        let g = win_start + k;
        let tip_fade = if settling { 1.0 } else { ((edit_end - k) as f32 / 4.0).min(1.0) };
        let blend = tip_fade * tip_fade * (3.0 - 2.0 * tip_fade);
        let nx = raw_anchor[g].x + (buf_a[k].0 - orig_xy[k].0) * (blend / zoom);
        let ny = raw_anchor[g].y + (buf_a[k].1 - orig_xy[k].1) * (blend / zoom);
        let dx = nx - points[g].x;
        let dy = ny - points[g].y;
        let distance_sq = dx * dx + dy * dy;
        // Screen-space convergence threshold (0.02 screen pt) prevents floating-point drift on
        // settled points from forcing redundant tail re-tessellation and vertex re-uploads.
        if distance_sq * zoom * zoom > 0.0004 {
            let gain = if settling { (0.04 / (zoom * distance_sq.sqrt())).min(1.0) } else { 1.0 };
            points[g].x += dx * gain;
            points[g].y += dy * gain;
            if first_changed.is_none() {
                first_changed = Some(g);
            }
        }
    }
    first_changed
}

pub(crate) fn corrected_dynamics(point: StrokePoint, sample: NotatorInputSample) -> StrokePoint {
    let incoming = StrokePoint::from_input(sample);
    StrokePoint {
        force: incoming.force,
        altitude: incoming.altitude,
        azimuth_x: incoming.azimuth_x,
        azimuth_y: incoming.azimuth_y,
        roll_angle: incoming.roll_angle,
        ..point
    }
}

/// Applies a late Apple Pencil estimation patch (`estimation_id`) to a point list in-place.
/// Returns `(patched_index, abs_delta_force, abs_delta_altitude)` if found.
pub fn patch_estimated_point_with_delta(
    points: &mut [StrokePoint],
    sample: NotatorInputSample,
) -> Option<(usize, f32, f32)> {
    if sample.estimation_id == 0 {
        return None;
    }
    let idx = points
        .iter()
        .rposition(|p| p.estimation_id == sample.estimation_id)?;
    let old = points[idx];
    let corrected = corrected_dynamics(old, sample);
    let df = (corrected.force - old.force).abs();
    let da = (corrected.altitude - old.altitude).abs();
    points[idx] = corrected;
    Some((idx, df, da))
}

/// Applies a late Apple Pencil estimation patch (`estimation_id`) to a point list in-place.
/// Returns the index of the patched point if found.
pub fn patch_estimated_point(
    points: &mut [StrokePoint],
    sample: NotatorInputSample,
) -> Option<usize> {
    patch_estimated_point_with_delta(points, sample).map(|(idx, _, _)| idx)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pen_follows_fast_runs_without_overshooting_stops_or_amplifying_tremor() {
        for zoom in [1.0, 4.0] {
            let mut pen = StrokeFilter::new(0.3);
            pen.zoom = zoom;
            let mut reference = pen.clone();
            pen.enable_pen_response();
            let mut last = 0.0;
            let mut lag = 0.0;
            let mut original_lag = 0.0;
            for i in 0..90 {
                let input = NotatorInputSample {
                    x: i.min(80) as f32 * 2.0 / zoom,
                    y: (if i % 2 == 0 { 0.10 } else { -0.10 }) / zoom,
                    timestamp: i as f64 / 240.0,
                    ..Default::default()
                };
                let pt = pen.filter_sample(input);
                let old = reference.filter_sample(input);
                assert!(pt.x >= last - 1e-4 && pt.x <= input.x + 1e-4);
                if (15..80).contains(&i) {
                    lag += input.x - pt.x;
                    original_lag += input.x - old.x;
                    assert!((pt.y - old.y).abs() < 1e-5);
                }
                last = pt.x;
            }
            assert!(lag < original_lag * 0.5);
        }
    }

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

    #[test]
    fn taubin_smoothing_reduces_glass_wobble_without_shrinking_tight_loops() {
        // 1. Tight 6pt-radius circle ('o') must NOT shrink under Taubin smoothing.
        let cx = 50.0f32;
        let cy = 50.0f32;
        let r = 6.0f32;
        let n = 48usize;
        let mut circle: Vec<StrokePoint> = (0..=n)
            .map(|i| {
                let ang = (i as f32 / n as f32) * TAU;
                StrokePoint::from_input(NotatorInputSample {
                    x: cx + r * ang.cos(),
                    y: cy + r * ang.sin(),
                    timestamp: i as f64 / 240.0,
                    force: 0.25,
                    ..Default::default()
                })
            })
            .collect();
        smooth_committed_points(&mut circle, 0.40);
        let mean_r: f32 = circle
            .iter()
            .map(|p| ((p.x - cx).powi(2) + (p.y - cy).powi(2)).sqrt())
            .sum::<f32>()
            / circle.len() as f32;
        assert!(
            (mean_r - r).abs() / r < 0.025,
            "Taubin smoothing shrank tight loop too much: orig_r={r}, mean_r={mean_r}"
        );

        // 2. Dense 240Hz slippery-glass wobble along a gentle line must be meaningfully reduced.
        let mut wobbly: Vec<StrokePoint> = (0..80)
            .map(|i| {
                let x = i as f32 * 0.65;
                // Spatial wavelength ~4.5pt (classic slippery-glass tremor)
                let wobble = ((x / 4.5) * TAU).sin() * 0.55;
                StrokePoint::from_input(NotatorInputSample {
                    x,
                    y: 40.0 + wobble,
                    timestamp: i as f64 / 240.0,
                    force: 0.22,
                    ..Default::default()
                })
            })
            .collect();
        let err_before: f32 = wobbly[8..72].iter().map(|p| (p.y - 40.0).abs()).sum();
        assert!(smooth_committed_points(&mut wobbly, 0.35));
        let err_after: f32 = wobbly[8..72].iter().map(|p| (p.y - 40.0).abs()).sum();
        assert!(
            err_after < err_before * 0.65,
            "expected significant glass-slip wobble reduction: before={err_before}, after={err_after}"
        );
    }

    #[test]
    fn stroke_filter_stabilizes_azimuth_and_wraps_barrel_roll_smoothly() {
        let mut filter = StrokeFilter::new(0.30);
        let mut raw_az_var = 0.0f32;
        let mut filt_az_var = 0.0f32;
        for i in 0..40 {
            let jitter_ang = if i % 2 == 0 { 0.45f32 } else { -0.45f32 };
            let roll = if i < 20 { 3.10f32 } else { -3.10f32 }; // crosses ±pi cleanly
            let out = filter.filter_sample(NotatorInputSample {
                x: i as f32 * 2.0,
                y: 20.0,
                timestamp: i as f64 / 240.0,
                force: 0.22,
                azimuth_x: jitter_ang.cos(),
                azimuth_y: jitter_ang.sin(),
                roll_angle: roll,
                ..Default::default()
            });
            if i >= 6 {
                raw_az_var += jitter_ang.abs();
                filt_az_var += out.azimuth_angle().abs();
            }
            if i >= 20 {
                // Smooth circular wrap near ±pi MUST stay near ±pi, never jump near 0!
                assert!(
                    out.roll_angle.abs() > 2.8,
                    "barrel roll jumped through 0 instead of wrapping ±pi: {}",
                    out.roll_angle
                );
            }
        }
        assert!(
            filt_az_var < raw_az_var * 0.40,
            "azimuth jitter should be damped: raw={raw_az_var}, filt={filt_az_var}"
        );
    }

    #[test]
    fn live_trailing_smoothing_polishes_wobble_without_moving_tip_or_shrinking_loops() {
        let mut pts = Vec::new();
        let mut raw = Vec::new();
        for i in 0..70 {
            let x = i as f32 * 0.7;
            let wobble = ((x / 4.5) * TAU).sin() * 0.55;
            let sp = StrokePoint::from_input(NotatorInputSample {
                x,
                y: 40.0 + wobble,
                timestamp: i as f64 / 240.0,
                force: 0.22,
                ..Default::default()
            });
            pts.push(sp);
            raw.push(sp);
            if pts.len() >= 7 {
                let tip_before = (pts[pts.len() - 1].x, pts[pts.len() - 1].y);
                let _ = smooth_trailing_window(&mut pts, &raw, 0.40);
                // Live nib endpoint must NEVER lag or shift under trailing-window stabilization.
                assert_eq!((pts[pts.len() - 1].x, pts[pts.len() - 1].y), tip_before);
            }
        }
        let err_raw: f32 = raw[8..62].iter().map(|p| (p.y - 40.0).abs()).sum();
        let err_live: f32 = pts[8..62].iter().map(|p| (p.y - 40.0).abs()).sum();
        assert!(
            err_live < err_raw * 0.65,
            "live trailing smoothing should polish glass wobble progressively: raw={err_raw}, live={err_live}"
        );
    }

    #[test]
    fn predicted_filter_damps_slow_stabilized_overshoot() {
        let mut fast_filter = StrokeFilter::new(0.20);
        let mut calm_filter = StrokeFilter::new(0.85);
        let sample = NotatorInputSample {
            x: 112.0,
            y: 50.0,
            timestamp: 0.05,
            force: 0.25,
            is_predicted: 1,
            ..Default::default()
        };
        let fast_pt = fast_filter.filter_predicted_sample(sample, (100.0, 50.0), Some((1.0, 0.0)), 420.0);
        let slow_pt = calm_filter.filter_predicted_sample(sample, (100.0, 50.0), Some((1.0, 0.0)), 25.0);
        assert!(
            (fast_pt.x - 100.0) > (slow_pt.x - 100.0) * 2.0,
            "slow/high-stabilization prediction should attenuate smoothly: fast={}, slow={}",
            fast_pt.x - 100.0,
            slow_pt.x - 100.0
        );
    }

    #[test]
    fn corner_segmented_smoothing_keeps_w_straight_without_bumps_or_lift_pop() {
        let verts = [
            (100.0f32, 100.0),
            (106.0, 116.0),
            (112.0, 104.0),
            (118.0, 116.0),
            (124.0, 100.0),
        ];
        let mut tagged = Vec::new();
        let mut t = 0.0f64;
        for leg in 0..4 {
            let a = verts[leg];
            let b = verts[leg + 1];
            for s in 0..16 {
                if leg > 0 && s == 0 {
                    continue;
                }
                let u = s as f32 / 15.0;
                tagged.push((
                    NotatorInputSample {
                        x: a.0 + (b.0 - a.0) * u,
                        y: a.1 + (b.1 - a.1) * u,
                        force: 0.45,
                        altitude: 1.0,
                        azimuth_x: 1.0,
                        azimuth_y: 0.0,
                        timestamp: t,
                        ..Default::default()
                    },
                    leg,
                ));
                t += 1.0 / 240.0;
            }
        }

        for &smoothing in &[0.30f32, 0.70] {
            let mut filter = StrokeFilter::new(smoothing);
            let mut pts = vec![filter.filter_sample(tagged[0].0)];
            let mut raw = pts.clone();
            for chunk in tagged[1..].chunks(2) {
                for &(sample, _) in chunk {
                    let p = filter.filter_sample(sample);
                    pts.push(p);
                    raw.push(p);
                }
                if pts.len() >= 7 {
                    let _ = smooth_trailing_window(&mut pts, &raw, smoothing);
                }
            }
            let before_lift = pts.clone();
            let _ = smooth_window_at_zoom(&mut pts, &raw, smoothing, 1.0, true);

            let mut max_leg_dev = 0.0f32;
            let mut max_lift_pop = 0.0f32;
            let mut max_smoother_worse = 0.0f32;
            for (i, &(_, leg)) in tagged.iter().enumerate() {
                let a = verts[leg];
                let b = verts[leg + 1];
                let dx = b.0 - a.0;
                let dy = b.1 - a.1;
                let len = (dx * dx + dy * dy).sqrt();
                let d_raw = (((raw[i].x - a.0) * (-dy) + (raw[i].y - a.1) * dx) / len).abs();
                let d_end = (((pts[i].x - a.0) * (-dy) + (pts[i].y - a.1) * dx) / len).abs();
                max_leg_dev = max_leg_dev.max(d_end);
                max_smoother_worse = max_smoother_worse.max(d_end - d_raw);
                let pop = ((pts[i].x - before_lift[i].x).powi(2)
                    + (pts[i].y - before_lift[i].y).powi(2))
                .sqrt();
                max_lift_pop = max_lift_pop.max(pop);
            }
            assert!(
                max_leg_dev < 0.75,
                "w straight leg bowed too much at s={smoothing}: max_leg_dev={max_leg_dev}"
            );
            assert!(
                max_smoother_worse < 0.05,
                "smoother added bumps to straight leg at s={smoothing}: worse=+{max_smoother_worse}"
            );
            assert!(
                max_lift_pop < 0.05,
                "pen lift popped on live-smoothed 'w' at s={smoothing}: pop={max_lift_pop}"
            );
        }
    }

    #[test]
    fn instant_ink_slow_lag_zero_stop_overshoot_and_sharp_corner_release() {
        let mut pen = StrokeFilter::new(0.30);
        let mut reference = pen.clone();
        pen.enable_pen_response();

        // 1. Slow precision stroke (32 pt/s at 240Hz) followed by sudden stop.
        let mut slow_lag = 0.0f32;
        let mut ref_lag = 0.0f32;
        let mut max_stop_overshoot = 0.0f32;
        let stop_x = 120.0 * (32.0 / 240.0);
        for i in 0..140 {
            let x = i.min(120) as f32 * (32.0 / 240.0);
            let s = NotatorInputSample {
                x,
                y: 50.0,
                timestamp: i as f64 / 240.0,
                force: 0.4,
                ..Default::default()
            };
            let pt = pen.filter_sample(s);
            let old = reference.filter_sample(s);
            if (60..120).contains(&i) {
                slow_lag += x - pt.x;
                ref_lag += x - old.x;
            }
            if i >= 120 {
                max_stop_overshoot = max_stop_overshoot.max(pt.x - stop_x);
            }
        }
        assert!(
            slow_lag < ref_lag * 0.50,
            "expected slow-writing lag cut by >50%: pen={slow_lag}, ref={ref_lag}"
        );
        assert!(
            max_stop_overshoot <= 1e-4,
            "unexpected overshoot after sudden stop: {max_stop_overshoot}"
        );

        // 2. Immediate sharp-corner release on a 90° turn at writing speed.
        let mut corner_pen = StrokeFilter::new(0.30);
        corner_pen.enable_pen_response();
        for i in 0..20 {
            let s = NotatorInputSample {
                x: i as f32 * 1.2,
                y: 0.0,
                timestamp: i as f64 / 240.0,
                force: 0.4,
                ..Default::default()
            };
            corner_pen.filter_sample(s);
        }
        let turn_pt = corner_pen.filter_sample(NotatorInputSample {
            x: 19.0 * 1.2,
            y: 1.5,
            timestamp: 20.0 / 240.0,
            force: 0.4,
            ..Default::default()
        });
        assert!(
            turn_pt.y > 1.0,
            "sharp corner must release lag immediately on the turn sample: y={}",
            turn_pt.y
        );
    }

    #[test]
    fn adaptive_pressure_filter_crushes_plateau_ripple_and_tracks_accents() {
        let mut filter = StrokeFilter::new(0.30);
        filter.enable_pen_response();
        let mut raw_ripple_sq = 0.0f32;
        let mut filt_ripple_sq = 0.0f32;
        let mut count = 0usize;

        for i in 0..60 {
            let t = i as f32 / 240.0;
            let raw_f = 0.45 + 0.025 * (415.0 * t).sin();
            let out = filter.filter_sample(NotatorInputSample {
                x: i as f32 * 1.0,
                y: 20.0,
                timestamp: t as f64,
                force: raw_f,
                ..Default::default()
            });
            if i >= 12 {
                raw_ripple_sq += (raw_f - 0.45).powi(2);
                filt_ripple_sq += (out.force - 0.45).powi(2);
                count += 1;
            }
        }
        let raw_rms = (raw_ripple_sq / count as f32).sqrt();
        let filt_rms = (filt_ripple_sq / count as f32).sqrt();
        assert!(
            filt_rms < raw_rms * 0.45,
            "plateau ripple must be strongly damped: raw={raw_rms}, filt={filt_rms}"
        );

        // Downstroke accent jump must respond immediately on moving stroke.
        let accent = filter.filter_sample(NotatorInputSample {
            x: 61.0,
            y: 20.0,
            timestamp: 60.0 / 240.0,
            force: 0.90,
            ..Default::default()
        });
        assert!(
            accent.force > 0.82,
            "rising accent must react within 1 sample: got {}",
            accent.force
        );

        // Stationary dot must NOT amplify provisional spikes.
        let mut dot = StrokeFilter::new(0.30);
        dot.enable_pen_response();
        dot.filter_sample(NotatorInputSample {
            x: 10.0,
            y: 10.0,
            timestamp: 0.0,
            force: 0.20,
            ..Default::default()
        });
        let spike = dot.filter_sample(NotatorInputSample {
            x: 10.05,
            y: 10.0,
            timestamp: 1.0 / 240.0,
            force: 0.80,
            ..Default::default()
        });
        assert!(
            spike.force < 0.50,
            "stationary dot must stay calm on provisional spike: got {}",
            spike.force
        );
    }
}
