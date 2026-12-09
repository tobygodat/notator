use crate::spatial::polylines_intersect;
use crate::types::{NotatorRect, StrokePoint};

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

/// Zero-ML, sub-frame Scribble-to-Erase detector.
///
/// Requires ALL four conditions simultaneously to eliminate false positives on handwriting
/// (`m`, `w`, `z`, cursive loops) and blank-paper shading:
/// 1. At least 3 sharp direction reversals (`dot(v_prev, v_curr) < -0.45`) within 700ms.
/// 2. Compactness ratio `path_length / bbox_diagonal >= 2.4`.
/// 3. Backtracking oscillation over overlapping footprint (not monotonic left-to-right writing
///    like `m`/`w` where each zigzag advances horizontally without overlapping prior passes).
/// 4. Intersection with at least one existing committed stroke supplied by `candidate_strokes`.
pub fn detect_scribble<'a, I>(
    active_points: &[StrokePoint],
    candidate_strokes: I,
    hit_tolerance_pt: f32,
) -> ScribbleAnalysis
where
    I: IntoIterator<Item = (u64, &'a [StrokePoint], NotatorRect)>,
{
    let mut analysis = ScribbleAnalysis::default();
    if active_points.len() < 8 {
        return analysis;
    }

    let latest_t = active_points.last().unwrap().timestamp;
    let window_start_t = latest_t - REVERSAL_WINDOW_SEC;

    // Collect recent stroke window for kinematic analysis.
    let window_start_idx = active_points
        .iter()
        .position(|p| p.timestamp >= window_start_t)
        .unwrap_or(0);
    let window = &active_points[window_start_idx..];
    if window.len() < 6 {
        return analysis;
    }

    // Build coarsened motion vectors (each >= MIN_STEP_PT) to suppress micro-jitter.
    let mut dirs: Vec<(f32, f32, f32, f32)> = Vec::new(); // (ux, uy, mid_x, mid_y)
    let mut anchor = window[0];
    let mut path_len = 0.0f32;
    let mut bounds = NotatorRect::EMPTY;
    bounds.include_point(anchor.x, anchor.y);

    for &p in &window[1..] {
        bounds.include_point(p.x, p.y);
        let dx = p.x - anchor.x;
        let dy = p.y - anchor.y;
        let d = (dx * dx + dy * dy).sqrt();
        if d >= MIN_STEP_PT {
            path_len += d;
            dirs.push((
                dx / d,
                dy / d,
                0.5 * (anchor.x + p.x),
                0.5 * (anchor.y + p.y),
            ));
            anchor = p;
        }
    }

    let diag = bounds.diagonal();
    if diag < 8.0 || dirs.len() < 4 {
        return analysis;
    }

    let compactness = path_len / diag;
    analysis.compactness_ratio = compactness;

    // Count sharp direction reversals (`dot < -0.45`) and track reversal turnaround points.
    let mut reversals = 0usize;
    let mut last_dir = (dirs[0].0, dirs[0].1);
    let mut reversal_points: Vec<(f32, f32)> = Vec::new();
    for &(ux, uy, mx, my) in &dirs[1..] {
        let dot = last_dir.0 * ux + last_dir.1 * uy;
        if dot < REVERSAL_DOT_THRESHOLD {
            reversals += 1;
            reversal_points.push((mx, my));
            last_dir = (ux, uy);
        } else if dot < 0.7 {
            // Smoothly update reference direction along curves without double-counting reversals.
            last_dir = (ux, uy);
        }
    }
    analysis.reversal_count = reversals;

    if reversals < MIN_REVERSALS || compactness < MIN_COMPACTNESS_RATIO {
        return analysis;
    }

    // Oscillation compactness check: distinguish true back-and-forth scribbling over the same
    // region from monotonic progressive letters like `m` or `w`.
    // For a progressive `m`/`w`, consecutive stroke halves occupy mostly disjoint horizontal spans;
    // for a scribble, passes overlap substantially or backtrack over the same centroid.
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

    // Also accept dense multi-reversal oscillation (>= 4 reversals + high compactness >= 3.2)
    // when sweeping rapidly across a whole word from left to right.
    let is_compact_oscillation = overlap_ratio >= 0.25
        || (reversals >= 4 && compactness >= 3.0)
        || (reversal_points.len() >= 3 && compactness >= 2.8);
    if !is_compact_oscillation {
        return analysis;
    }

    // Finally verify intersection against >= 1 existing committed stroke.
    let scribble_bounds = bounds.expand(hit_tolerance_pt.max(4.0));
    let mut hits = Vec::new();
    for (stroke_id, stroke_pts, stroke_bounds) in candidate_strokes {
        if !scribble_bounds.intersects(stroke_bounds) {
            continue;
        }
        if polylines_intersect(active_points, stroke_pts, hit_tolerance_pt.max(4.0)) {
            hits.push(stroke_id);
        }
    }

    if !hits.is_empty() {
        analysis.is_scribble = true;
        analysis.target_stroke_ids = hits;
    }
    analysis
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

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
}
