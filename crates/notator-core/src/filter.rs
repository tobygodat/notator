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

/// 1D One-Euro adaptive low-pass filter (Casiez et al., CHI 2012).
#[derive(Debug, Clone, Copy)]
pub struct OneEuro1D {
    min_cutoff: f32,
    beta: f32,
    d_cutoff: f32,
    x_filter: LowPass,
    dx_filter: LowPass,
    last_x: Option<f32>,
}

impl OneEuro1D {
    pub fn new(min_cutoff: f32, beta: f32, d_cutoff: f32) -> Self {
        Self {
            min_cutoff: min_cutoff.max(0.05),
            beta: beta.max(0.0),
            d_cutoff: d_cutoff.max(0.05),
            x_filter: LowPass::new(),
            dx_filter: LowPass::new(),
            last_x: None,
        }
    }

    pub fn filter(&mut self, value: f32, dt: f32) -> f32 {
        let Some(prev) = self.last_x else {
            self.last_x = Some(value);
            self.dx_filter.filter(0.0, 1.0);
            return self.x_filter.filter(value, 1.0);
        };
        let dt = dt.clamp(1.0 / 1000.0, 0.1);
        let dx = (value - prev) / dt;
        let a_d = smoothing_factor(dt, self.d_cutoff);
        let edx = self.dx_filter.filter(dx, a_d);
        let cutoff = self.min_cutoff + self.beta * edx.abs();
        let a = smoothing_factor(dt, cutoff);
        self.last_x = Some(value);
        self.x_filter.filter(value, a)
    }

    pub fn reset(&mut self) {
        self.x_filter.reset();
        self.dx_filter.reset();
        self.last_x = None;
    }
}

/// Full per-stroke input filter: One-Euro on (x, y) + lightweight EMA on force/altitude.
#[derive(Debug, Clone)]
pub struct StrokeFilter {
    smoothing: f32,
    x_filter: OneEuro1D,
    y_filter: OneEuro1D,
    force_ema: LowPass,
    altitude_ema: LowPass,
    last_timestamp: Option<f64>,
}

impl StrokeFilter {
    /// Creates a filter tuned from the user-facing `smoothing` knob in `[0.0, 1.0]`.
    /// - `0.0`: bypasses spatial smoothing (zero lag).
    /// - `0.4` (default): removes slow micro-jitter while keeping fast strokes crisp.
    /// - `1.0`: strong calligraphy stabilization.
    pub fn new(smoothing: f32) -> Self {
        let s = smoothing.clamp(0.0, 1.0);
        // Higher smoothing => lower min_cutoff (stronger slow-speed stabilization) and lower beta.
        let min_cutoff = 18.0 * (1.0 - s) + 1.2 * s;
        let beta = 0.16 * (1.0 - s) + 0.018 * s;
        Self {
            smoothing: s,
            x_filter: OneEuro1D::new(min_cutoff, beta, 1.5),
            y_filter: OneEuro1D::new(min_cutoff, beta, 1.5),
            force_ema: LowPass::new(),
            altitude_ema: LowPass::new(),
            last_timestamp: None,
        }
    }

    pub fn reset(&mut self) {
        self.x_filter.reset();
        self.y_filter.reset();
        self.force_ema.reset();
        self.altitude_ema.reset();
        self.last_timestamp = None;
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
            pt.x = self.x_filter.filter(pt.x, dt);
            pt.y = self.y_filter.filter(pt.y, dt);
        }

        // Light EMA on force & altitude suppresses wireless packet jitter without lag.
        let force_alpha = 0.55 - 0.25 * self.smoothing;
        let alt_alpha = 0.45 - 0.20 * self.smoothing;
        pt.force = self.force_ema.filter(pt.force, force_alpha);
        pt.altitude = self.altitude_ema.filter(pt.altitude, alt_alpha);
        pt
    }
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
}
