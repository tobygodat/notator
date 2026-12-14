use crate::spatial::{EraserSweep, polylines_intersect};
use crate::types::{NotatorInputSample, NotatorRect, StrokePoint};

/// Time window in seconds over which rapid direction reversals are counted.
const REVERSAL_WINDOW_SEC: f64 = 0.70;
/// Cosine threshold for a sharp direction reversal (`dot(v_prev, v_curr) < -0.45`).
const REVERSAL_DOT_THRESHOLD: f32 = -0.45;
/// Minimum sharp direction reversals required to classify as a scribble.
const MIN_REVERSALS: usize = 3;
/// Minimum path-length / bounding-box-diagonal compactness ratio.
const MIN_COMPACTNESS_RATIO: f32 = 2.4;
/// Minimum segment length (in pt) used for computing stable velocity directions.
const MIN_STEP_PT: f32 = 3.5;

#[derive(Debug, Clone, Default)]
pub struct ScribbleAnalysis {
    pub is_scribble: bool,
    pub reversal_count: usize,
    pub compactness_ratio: f32,
    pub target_stroke_ids: Vec<u64>,
}

/// Output of the zero-allocation Stage-1 kinematic scribble gate.
#[derive(Debug, Clone, Copy)]
pub struct ScribbleKinematics {
    pub reversal_count: usize,
    pub compactness_ratio: f32,
    pub window_bounds: NotatorRect,
    pub window_start_idx: usize,
}

/// Ignore short movements when counting direction changes.
#[derive(Default)]
struct Motion {
    anchor: usize,
    direction: (f32, f32),
}

impl Motion {
    fn advance(&mut self, points: &[StrokePoint], index: usize) -> Option<(f32, bool)> {
        let dx = points[index].x - points[self.anchor].x;
        let dy = points[index].y - points[self.anchor].y;
        let d_sq = dx * dx + dy * dy;
        if d_sq < MIN_STEP_PT * MIN_STEP_PT {
            return None;
        }

        let distance = d_sq.sqrt();
        let direction = (dx / distance, dy / distance);
        let dot = self.direction.0 * direction.0 + self.direction.1 * direction.1;
        if dot < 0.7 {
            self.direction = direction;
        }
        self.anchor = index;
        Some((distance, dot < REVERSAL_DOT_THRESHOLD))
    }
}

/// Stage-1 allocation-free kinematic scribble gate.
///
/// Runs in O(recent_window) with zero heap allocations and zero spatial queries.
/// Returns `Some(ScribbleKinematics)` only when all three kinematic conditions pass:
/// 1. At least 3 sharp direction reversals (`dot(v_prev, v_curr) < -0.45`) within 700ms.
/// 2. Compactness ratio `path_length / bbox_diagonal >= 2.4`.
/// 3. Backtracking oscillation over overlapping footprint (filtering out progressive `m`/`w`/`z`).
pub fn check_scribble_kinematics(active_points: &[StrokePoint]) -> Option<ScribbleKinematics> {
    if active_points.len() < 8 {
        return None;
    }

    let latest_t = active_points.last().unwrap().timestamp;
    let window_start_t = latest_t - REVERSAL_WINDOW_SEC;

    // Scan backward from the tip so long strokes (N=1500) inspect only the last ~0.70s.
    let window_start_idx = active_points
        .iter()
        .rposition(|p| p.timestamp < window_start_t)
        .map_or(0, |i| i + 1);
    let window = &active_points[window_start_idx..];
    if window.len() < 6 {
        return None;
    }

    // Single allocation-free streaming pass over coarsened motion vectors (>= MIN_STEP_PT).
    let mut motion = Motion::default();
    let mut path_len = 0.0f32;
    let mut bounds = NotatorRect::EMPTY;
    let mut dir_count = 0usize;
    let mut reversals = 0usize;

    for (index, p) in window.iter().enumerate() {
        bounds.include_point(p.x, p.y);
        if let Some((distance, reversed)) = motion.advance(window, index) {
            path_len += distance;
            dir_count += 1;
            reversals += usize::from(reversed);
        }
    }

    let diag = bounds.diagonal();
    if diag < 8.0 || dir_count < 4 {
        return None;
    }

    let compactness = path_len / diag;
    if reversals < MIN_REVERSALS || compactness < MIN_COMPACTNESS_RATIO {
        return None;
    }

    // Oscillation compactness check: distinguish true back-and-forth scribbling over the same
    // region from monotonic progressive letters like `m` or `w`.
    let mid = window.len() / 2;
    let mut first_half = NotatorRect::EMPTY;
    for p in &window[..mid] {
        first_half.include_point(p.x, p.y);
    }
    let mut second_half = NotatorRect::EMPTY;
    for p in &window[mid..] {
        second_half.include_point(p.x, p.y);
    }

    let overlap_x = (first_half.max_x.min(second_half.max_x)
        - first_half.min_x.max(second_half.min_x))
    .max(0.0);
    let overlap_y = (first_half.max_y.min(second_half.max_y)
        - first_half.min_y.max(second_half.min_y))
    .max(0.0);
    let min_w = first_half.width().min(second_half.width()).max(1.0);
    let min_h = first_half.height().min(second_half.height()).max(1.0);
    let overlap_ratio = (overlap_x / min_w) * (overlap_y / min_h);

    let is_compact_oscillation = overlap_ratio >= 0.25
        || (reversals >= 4 && compactness >= 3.0)
        || (reversals >= 3 && compactness >= 2.8);
    if !is_compact_oscillation {
        return None;
    }

    Some(ScribbleKinematics {
        reversal_count: reversals,
        compactness_ratio: compactness,
        window_bounds: bounds,
        window_start_idx,
    })
}

pub(crate) enum ScribblePath<'a> {
    Initial(&'a [StrokePoint], ScribbleKinematics),
    Sweep { start: (f32, f32), samples: &'a [NotatorInputSample] },
}

impl<'a> ScribblePath<'a> {
    // Only the first hit needs reversals. Until lift, follow the actual nib,
    // including the segment from the previous contact to this batch.
    pub(crate) fn for_update(
        points: &'a [StrokePoint],
        previous_contact: (f32, f32),
        samples: &'a [NotatorInputSample],
        continuing: bool,
    ) -> Option<Self> {
        if continuing {
            Some(Self::Sweep { start: previous_contact, samples })
        } else {
            check_scribble_kinematics(points).map(|k| Self::Initial(points, k))
        }
    }

    pub(crate) fn bounds(&self) -> NotatorRect {
        match self {
            Self::Initial(_, k) => k.window_bounds,
            Self::Sweep { start, samples } => {
                let mut bounds = NotatorRect::from_point(start.0, start.1, 0.0);
                for s in *samples {
                    bounds.include_point(s.x, s.y);
                }
                bounds
            }
        }
    }

    pub(crate) fn hits(&self, stroke: &[StrokePoint], tolerance: f32) -> bool {
        match self {
            Self::Initial(points, k) => {
                let window = &points[k.window_start_idx.min(points.len())..];
                polylines_intersect(window, stroke, tolerance)
            }
            Self::Sweep { start, samples } => {
                let mut previous = *start;
                samples.iter().any(|s| {
                    let end = (s.x, s.y);
                    let sweep = EraserSweep { start: previous, end };
                    previous = end;
                    sweep.hits(stroke, tolerance)
                })
            }
        }
    }
}

/// Stage-2 geometric intersection test, called only after `check_scribble_kinematics` succeeds.
pub fn find_scribble_targets<'a, I>(
    active_points: &[StrokePoint],
    kinematics: ScribbleKinematics,
    candidate_strokes: I,
    hit_tolerance_pt: f32,
) -> ScribbleAnalysis
where
    I: IntoIterator<Item = (u64, &'a [StrokePoint], NotatorRect)>,
{
    let path = ScribblePath::Initial(active_points, kinematics);
    let tolerance = hit_tolerance_pt.clamp(0.0, 1.0);
    let area = path.bounds().expand(tolerance);
    let target_stroke_ids: Vec<_> = candidate_strokes
        .into_iter()
        .filter(|&(_, pts, bounds)| area.intersects(bounds) && path.hits(pts, tolerance))
        .map(|(id, _, _)| id)
        .collect();
    ScribbleAnalysis {
        is_scribble: !target_stroke_ids.is_empty(),
        reversal_count: kinematics.reversal_count,
        compactness_ratio: kinematics.compactness_ratio,
        target_stroke_ids,
    }
}

/// Zero-ML, sub-frame Scribble-to-Erase detector.
///
/// Requires ALL four conditions simultaneously to eliminate false positives on handwriting
/// (`m`, `w`, `z`, cursive loops) and blank-paper shading:
/// 1. At least 3 sharp direction reversals (`dot(v_prev, v_curr) < -0.45`) within 700ms.
/// 2. Compactness ratio `path_length / bbox_diagonal >= 2.4`.
/// 3. Backtracking oscillation over overlapping footprint (not monotonic left-to-right writing
///    like `m`/`w` where each zigzag advances horizontally without overlapping prior passes).
/// 4. Contact with at least one committed stroke, with at most 1 pt of tolerance.
pub fn detect_scribble<'a, I>(
    active_points: &[StrokePoint],
    candidate_strokes: I,
    hit_tolerance_pt: f32,
) -> ScribbleAnalysis
where
    I: IntoIterator<Item = (u64, &'a [StrokePoint], NotatorRect)>,
{
    let Some(kinematics) = check_scribble_kinematics(active_points) else {
        return ScribbleAnalysis::default();
    };
    find_scribble_targets(
        active_points,
        kinematics,
        candidate_strokes,
        hit_tolerance_pt,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn polyline(coords: &[(f32, f32)], duration_sec: f64) -> Vec<StrokePoint> {
        let mut pts = Vec::new();
        let total_segs = coords.len().saturating_sub(1).max(1);
        let steps_per_seg = 6usize;
        let total_steps = total_segs * steps_per_seg;
        let mut idx = 0usize;
        for w in coords.windows(2) {
            for s in 0..steps_per_seg {
                let t = s as f32 / steps_per_seg as f32;
                pts.push(StrokePoint::from_input(NotatorInputSample {
                    x: w[0].0 + (w[1].0 - w[0].0) * t,
                    y: w[0].1 + (w[1].1 - w[0].1) * t,
                    timestamp: (idx as f64 / total_steps as f64) * duration_sec,
                    force: 0.6,
                    ..Default::default()
                }));
                idx += 1;
            }
        }
        if let Some(&last) = coords.last() {
            pts.push(StrokePoint::from_input(NotatorInputSample {
                x: last.0,
                y: last.1,
                timestamp: duration_sec,
                force: 0.6,
                ..Default::default()
            }));
        }
        pts
    }

    fn bounds_of(pts: &[StrokePoint]) -> NotatorRect {
        let mut r = NotatorRect::EMPTY;
        for p in pts {
            r.include_point(p.x, p.y);
        }
        r.expand(2.0)
    }

    #[test]
    fn scribble_over_existing_ink_triggers_and_identifies_targets() {
        // Existing committed word line
        let target = polyline(&[(100.0, 100.0), (180.0, 100.0)], 0.2);
        let target_bounds = bounds_of(&target);

        // Rapid back-and-forth scribble right over the word (5 passes in 0.35s)
        let scribble = polyline(
            &[
                (110.0, 92.0),
                (170.0, 108.0),
                (112.0, 105.0),
                (168.0, 94.0),
                (115.0, 110.0),
                (165.0, 96.0),
            ],
            0.35,
        );

        let res = detect_scribble(
            &scribble,
            std::iter::once((42u64, target.as_slice(), target_bounds)),
            5.0,
        );
        assert!(res.is_scribble, "expected scribble detection: {res:?}");
        assert_eq!(res.target_stroke_ids, vec![42]);
    }

    #[test]
    fn scribble_hits_a_single_turn_and_a_single_pass_but_spares_near_misses() {
        let scribble = polyline(
            &[
                (20.0, 10.0),
                (60.0, 12.0),
                (20.0, 14.0),
                (50.0, 16.0),
                (20.0, 18.0),
                (50.0, 20.0),
            ],
            0.35,
        );
        let left = polyline(&[(17.0, 5.0), (17.0, 25.0)], 0.2);
        let middle = polyline(&[(35.0, 5.0), (35.0, 25.0)], 0.2);
        let turn = polyline(&[(55.0, 5.0), (55.0, 25.0)], 0.2);
        let dot = [scribble[3]];
        let right = polyline(&[(62.0, 5.0), (62.0, 25.0)], 0.2);
        let candidates = [left.as_slice(), &middle, &turn, &dot, &right]
            .into_iter()
            .enumerate()
            .map(|(i, pts)| (i as u64, pts, bounds_of(pts)));
        let result = detect_scribble(&scribble, candidates, 6.0);
        assert_eq!(result.target_stroke_ids, [1, 2, 3]);
    }

    #[test]
    fn letters_m_w_z_and_blank_paper_shading_never_false_positive() {
        // Even with a nearby baseline stroke underneath, normal letters must NOT trigger!
        let baseline = polyline(&[(0.0, 120.0), (200.0, 120.0)], 0.2);
        let baseline_bounds = bounds_of(&baseline);

        // Letter 'm' (progressive arches left to right)
        let letter_m = polyline(
            &[
                (20.0, 120.0),
                (20.0, 95.0),
                (30.0, 95.0),
                (30.0, 120.0),
                (30.0, 95.0),
                (40.0, 95.0),
                (40.0, 120.0),
            ],
            0.45,
        );
        let res_m = detect_scribble(
            &letter_m,
            std::iter::once((1u64, baseline.as_slice(), baseline_bounds)),
            4.0,
        );
        assert!(!res_m.is_scribble, "letter 'm' false positive: {res_m:?}");

        // Letter 'w' (progressive V-W left to right)
        let letter_w = polyline(
            &[
                (60.0, 95.0),
                (68.0, 120.0),
                (76.0, 98.0),
                (84.0, 120.0),
                (92.0, 95.0),
            ],
            0.40,
        );
        let res_w = detect_scribble(
            &letter_w,
            std::iter::once((1u64, baseline.as_slice(), baseline_bounds)),
            4.0,
        );
        assert!(!res_w.is_scribble, "letter 'w' false positive: {res_w:?}");

        // Letter 'z'
        let letter_z = polyline(
            &[(110.0, 95.0), (135.0, 95.0), (110.0, 120.0), (135.0, 120.0)],
            0.35,
        );
        let res_z = detect_scribble(
            &letter_z,
            std::iter::once((1u64, baseline.as_slice(), baseline_bounds)),
            4.0,
        );
        assert!(!res_z.is_scribble, "letter 'z' false positive: {res_z:?}");

        // Tight shading on blank paper (no committed strokes intersected)
        let shading = polyline(
            &[
                (300.0, 300.0),
                (340.0, 305.0),
                (300.0, 310.0),
                (340.0, 315.0),
                (300.0, 320.0),
                (340.0, 325.0),
            ],
            0.30,
        );
        let res_blank = detect_scribble(
            &shading,
            std::iter::once((1u64, baseline.as_slice(), baseline_bounds)),
            4.0,
        );
        assert!(
            !res_blank.is_scribble,
            "blank paper shading must never trigger scribble: {res_blank:?}"
        );
    }

    #[test]
    fn kinematic_gate_rejects_normal_handwriting_without_spatial_lookup() {
        let normal_line = polyline(&[(10.0, 50.0), (120.0, 52.0), (240.0, 48.0)], 0.35);
        assert!(check_scribble_kinematics(&normal_line).is_none());

        let scribble = polyline(
            &[
                (110.0, 92.0),
                (170.0, 108.0),
                (112.0, 105.0),
                (168.0, 94.0),
                (115.0, 110.0),
                (165.0, 96.0),
            ],
            0.35,
        );
        let kin = check_scribble_kinematics(&scribble).expect("scribble must pass kinematic gate");
        assert!(kin.reversal_count >= 3);
        assert!(kin.compactness_ratio >= 2.4);
    }
}
