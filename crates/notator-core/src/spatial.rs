use std::collections::HashMap;

use crate::types::{NotatorPoint2D, NotatorRect, StrokePoint};

/// Uniform 2D spatial hash grid cell size in canvas points.
pub const SPATIAL_CELL_SIZE_PT: f32 = 64.0;

#[derive(Debug, Default, Clone)]
pub struct SpatialIndex {
    cells: HashMap<(i32, i32), Vec<u64>>,
    stroke_cells: HashMap<u64, Vec<(i32, i32)>>,
}

impl SpatialIndex {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn clear(&mut self) {
        self.cells.clear();
        self.stroke_cells.clear();
    }

    fn cell_range(rect: NotatorRect) -> (i32, i32, i32, i32) {
        let min_cx = (rect.min_x / SPATIAL_CELL_SIZE_PT).floor() as i32;
        let min_cy = (rect.min_y / SPATIAL_CELL_SIZE_PT).floor() as i32;
        let max_cx = (rect.max_x / SPATIAL_CELL_SIZE_PT).floor() as i32;
        let max_cy = (rect.max_y / SPATIAL_CELL_SIZE_PT).floor() as i32;
        (min_cx, min_cy, max_cx, max_cy)
    }

    pub fn insert(&mut self, stroke_id: u64, bounds: NotatorRect) {
        self.remove(stroke_id);
        if bounds.is_empty() {
            return;
        }
        let (min_cx, min_cy, max_cx, max_cy) = Self::cell_range(bounds);
        let mut occupied = Vec::new();
        for cx in min_cx..=max_cx {
            for cy in min_cy..=max_cy {
                self.cells.entry((cx, cy)).or_default().push(stroke_id);
                occupied.push((cx, cy));
            }
        }
        self.stroke_cells.insert(stroke_id, occupied);
    }

    pub fn remove(&mut self, stroke_id: u64) {
        if let Some(coords) = self.stroke_cells.remove(&stroke_id) {
            for cell in coords {
                if let Some(bucket) = self.cells.get_mut(&cell) {
                    bucket.retain(|&id| id != stroke_id);
                    if bucket.is_empty() {
                        self.cells.remove(&cell);
                    }
                }
            }
        }
    }

    /// Appends deduplicated candidate stroke IDs intersecting `rect` into `out` (clears `out` first).
    /// Uses sort+dedup on the caller's scratch buffer to avoid per-query `HashSet` allocations.
    pub fn query_rect_into(&self, rect: NotatorRect, out: &mut Vec<u64>) {
        out.clear();
        if rect.is_empty() {
            return;
        }
        let (min_cx, min_cy, max_cx, max_cy) = Self::cell_range(rect);
        for cx in min_cx..=max_cx {
            for cy in min_cy..=max_cy {
                if let Some(bucket) = self.cells.get(&(cx, cy)) {
                    out.extend_from_slice(bucket);
                }
            }
        }
        out.sort_unstable();
        out.dedup();
    }

    /// Returns candidate stroke IDs intersecting `rect` (deduplicated).
    pub fn query_rect(&self, rect: NotatorRect) -> Vec<u64> {
        let mut out = Vec::new();
        self.query_rect_into(rect, &mut out);
        out
    }

    /// Appends candidate stroke IDs near `(x, y)` within `radius` into `out`.
    pub fn query_point_into(&self, x: f32, y: f32, radius: f32, out: &mut Vec<u64>) {
        self.query_rect_into(NotatorRect::from_point(x, y, radius.max(1.0)), out);
    }

    /// Returns candidate stroke IDs near `(x, y)` within `radius`.
    pub fn query_point(&self, x: f32, y: f32, radius: f32) -> Vec<u64> {
        self.query_rect(NotatorRect::from_point(x, y, radius.max(1.0)))
    }
}

/// Squared distance from point `p` to line segment `a-b`.
pub fn point_segment_dist_sq(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let abx = bx - ax;
    let aby = by - ay;
    let len_sq = abx * abx + aby * aby;
    if len_sq < 1e-8 {
        let dx = px - ax;
        let dy = py - ay;
        return dx * dx + dy * dy;
    }
    let t = (((px - ax) * abx + (py - ay) * aby) / len_sq).clamp(0.0, 1.0);
    let cx = ax + t * abx;
    let cy = ay + t * aby;
    let dx = px - cx;
    let dy = py - cy;
    dx * dx + dy * dy
}

/// Returns true if polyline `points` comes within `radius` of `(x, y)`.
pub fn polyline_hits_circle(points: &[StrokePoint], x: f32, y: f32, radius: f32) -> bool {
    if points.is_empty() {
        return false;
    }
    let r2 = radius * radius;
    if points.len() == 1 {
        let dx = points[0].x - x;
        let dy = points[0].y - y;
        return dx * dx + dy * dy <= r2;
    }
    for w in points.windows(2) {
        if point_segment_dist_sq(x, y, w[0].x, w[0].y, w[1].x, w[1].y) <= r2 {
            return true;
        }
    }
    false
}

/// Returns true if two line segments `a1-a2` and `b1-b2` intersect or come within `tol`.
pub fn segments_intersect_or_near(
    a1: (f32, f32),
    a2: (f32, f32),
    b1: (f32, f32),
    b2: (f32, f32),
    tol: f32,
) -> bool {
    let orient = |p: (f32, f32), q: (f32, f32), r: (f32, f32)| -> f32 {
        (q.0 - p.0) * (r.1 - p.1) - (q.1 - p.1) * (r.0 - p.0)
    };
    let o1 = orient(a1, a2, b1);
    let o2 = orient(a1, a2, b2);
    let o3 = orient(b1, b2, a1);
    let o4 = orient(b1, b2, a2);
    if ((o1 > 0.0 && o2 < 0.0) || (o1 < 0.0 && o2 > 0.0))
        && ((o3 > 0.0 && o4 < 0.0) || (o3 < 0.0 && o4 > 0.0))
    {
        return true;
    }
    let t2 = tol * tol;
    point_segment_dist_sq(a1.0, a1.1, b1.0, b1.1, b2.0, b2.1) <= t2
        || point_segment_dist_sq(a2.0, a2.1, b1.0, b1.1, b2.0, b2.1) <= t2
        || point_segment_dist_sq(b1.0, b1.1, a1.0, a1.1, a2.0, a2.1) <= t2
        || point_segment_dist_sq(b2.0, b2.1, a1.0, a1.1, a2.0, a2.1) <= t2
}

/// Returns true if polyline `a` intersects or comes within `tol` of polyline `b`.
pub fn polylines_intersect(a: &[StrokePoint], b: &[StrokePoint], tol: f32) -> bool {
    if a.is_empty() || b.is_empty() {
        return false;
    }
    if a.len() == 1 {
        return polyline_hits_circle(b, a[0].x, a[0].y, tol);
    }
    if b.len() == 1 {
        return polyline_hits_circle(a, b[0].x, b[0].y, tol);
    }
    for wa in a.windows(2) {
        let a_min_x = wa[0].x.min(wa[1].x) - tol;
        let a_max_x = wa[0].x.max(wa[1].x) + tol;
        let a_min_y = wa[0].y.min(wa[1].y) - tol;
        let a_max_y = wa[0].y.max(wa[1].y) + tol;
        for wb in b.windows(2) {
            let b_min_x = wb[0].x.min(wb[1].x);
            let b_max_x = wb[0].x.max(wb[1].x);
            let b_min_y = wb[0].y.min(wb[1].y);
            let b_max_y = wb[0].y.max(wb[1].y);
            if a_max_x < b_min_x || a_min_x > b_max_x || a_max_y < b_min_y || a_min_y > b_max_y {
                continue;
            }
            if segments_intersect_or_near(
                (wa[0].x, wa[0].y),
                (wa[1].x, wa[1].y),
                (wb[0].x, wb[0].y),
                (wb[1].x, wb[1].y),
                tol,
            ) {
                return true;
            }
        }
    }
    false
}

fn lerp_stroke_point(a: StrokePoint, b: StrokePoint, t: f32) -> StrokePoint {
    let t = t.clamp(0.0, 1.0);
    StrokePoint {
        x: a.x + (b.x - a.x) * t,
        y: a.y + (b.y - a.y) * t,
        timestamp: a.timestamp + (b.timestamp - a.timestamp) * t as f64,
        force: a.force + (b.force - a.force) * t,
        altitude: a.altitude + (b.altitude - a.altitude) * t,
        azimuth_x: a.azimuth_x + (b.azimuth_x - a.azimuth_x) * t,
        azimuth_y: a.azimuth_y + (b.azimuth_y - a.azimuth_y) * t,
        roll_angle: a.roll_angle + (b.roll_angle - a.roll_angle) * t,
        estimation_id: 0,
    }
}

/// A real eraser movement sweeps a capsule. A stationary touch is its circular special case.
#[derive(Clone, Copy)]
pub(crate) struct EraserSweep {
    pub start: (f32, f32),
    pub end: (f32, f32),
}

impl EraserSweep {
    pub fn bounds(self, radius: f32) -> NotatorRect {
        NotatorRect::from_point(self.start.0, self.start.1, radius)
            .union(NotatorRect::from_point(self.end.0, self.end.1, radius))
    }

    pub fn hits(self, points: &[StrokePoint], radius: f32) -> bool {
        if self.start == self.end {
            return polyline_hits_circle(points, self.start.0, self.start.1, radius);
        }
        if let [dot] = points {
            return self.contains(dot, radius);
        }
        points.windows(2).any(|w| {
            segments_intersect_or_near(
                self.start,
                self.end,
                (w[0].x, w[0].y),
                (w[1].x, w[1].y),
                radius,
            )
        })
    }

    fn contains(self, p: &StrokePoint, r: f32) -> bool {
        point_segment_dist_sq(p.x, p.y, self.start.0, self.start.1, self.end.0, self.end.1) <= r * r
    }

    /// Reverse the roles of ink and tip to find when this sweep touches each ink segment.
    pub fn contact_intervals(self, points: &[StrokePoint], radius: f32, mut emit: impl FnMut(f32, f32)) {
        if self.start == self.end {
            if self.hits(points, radius) {
                emit(0.0, 1.0);
            }
            return;
        }
        let mut interval: Option<(f32, f32)> = None;
        for pair in points.windows(points.len().clamp(1, 2)) {
            let a = pair[0];
            let b = pair[pair.len() - 1];
            let segment = Self { start: (a.x, a.y), end: (b.x, b.y) };
            let Some((lo, hi)) = segment.cut_interval(self.start, self.end, radius) else {
                continue;
            };
            if let Some((start, end)) = interval {
                if lo <= end && hi >= start {
                    interval = Some((start.min(lo), end.max(hi)));
                    continue;
                }
                emit(start, end);
            }
            interval = Some((lo, hi));
        }
        if let Some((start, end)) = interval {
            emit(start, end);
        }
    }

    pub fn section(self, start: f32, end: f32) -> Self {
        let at = |t| (
            self.start.0 + (self.end.0 - self.start.0) * t,
            self.start.1 + (self.end.1 - self.start.1) * t,
        );
        Self { start: at(start), end: at(end) }
    }

    /// In the ink segment's coordinate frame the ink runs along y=0. The extrema of
    /// the two cap chords and two side intersections bound a single convex interval.
    fn cut_interval(self, a: (f32, f32), b: (f32, f32), radius: f32) -> Option<(f32, f32)> {
        let dx = f64::from(b.0) - f64::from(a.0);
        let dy = f64::from(b.1) - f64::from(a.1);
        let length = dx.hypot(dy);
        if length == 0.0 {
            return (point_segment_dist_sq(a.0, a.1, self.start.0, self.start.1, self.end.0, self.end.1)
                <= radius * radius).then_some((0.0, 1.0));
        }
        let project = |(x, y): (f32, f32)| {
            let x = f64::from(x) - f64::from(a.0);
            let y = f64::from(y) - f64::from(a.1);
            ((x * dx + y * dy) / length, (y * dx - x * dy) / length)
        };
        let (x0, y0) = project(self.start);
        let (x1, y1) = project(self.end);
        let r = f64::from(radius);
        let mut left = f64::INFINITY;
        let mut right = f64::NEG_INFINITY;
        for (x, y) in [(x0, y0), (x1, y1)] {
            if y.abs() <= r {
                let half = (r * r - y * y).sqrt();
                left = left.min(x - half);
                right = right.max(x + half);
            }
        }
        let (sx, sy) = (x1 - x0, y1 - y0);
        if sy != 0.0 {
            let scale = r / sx.hypot(sy);
            for offset in [-scale, scale] {
                let t = -(y0 + offset * sx) / sy;
                if (0.0..=1.0).contains(&t) {
                    let x = x0 - offset * sy + t * sx;
                    left = left.min(x);
                    right = right.max(x);
                }
            }
        }
        let enter = (left / length).max(0.0) as f32;
        let exit = (right / length).min(1.0) as f32;
        (enter < exit).then_some((enter, exit))
    }

    pub fn split(self, points: &[StrokePoint], radius: f32) -> Option<Vec<Vec<StrokePoint>>> {
        if let [dot] = points {
            return self.contains(dot, radius).then(Vec::new);
        }
        let mut fragments = Vec::new();
        let mut current = Vec::new();
        let mut next = 0;
        for (i, pair) in points.windows(2).enumerate() {
            let a = (pair[0].x, pair[0].y);
            let b = (pair[1].x, pair[1].y);
            let Some((enter, exit)) = self.cut_interval(a, b, radius) else {
                continue;
            };
            current.extend_from_slice(&points[next..=i]);
            if enter > 0.0 {
                current.push(lerp_stroke_point(pair[0], pair[1], enter));
            }
            if current.len() >= 2 {
                fragments.push(std::mem::take(&mut current));
            } else {
                current.clear();
            }
            if exit < 1.0 {
                current.push(lerp_stroke_point(pair[0], pair[1], exit));
            }
            next = i + 1;
        }
        if next == 0 {
            return None;
        }
        current.extend_from_slice(&points[next..]);
        if current.len() >= 2 {
            fragments.push(current);
        }
        Some(fragments)
    }
}

/// Precision erase at a single center, including a tap without movement.
pub fn split_stroke_by_eraser(
    points: &[StrokePoint],
    ex: f32,
    ey: f32,
    radius: f32,
) -> Option<Vec<Vec<StrokePoint>>> {
    EraserSweep { start: (ex, ey), end: (ex, ey) }.split(points, radius)
}

/// Ray-casting point-in-polygon check for Lasso selection.
pub fn point_in_polygon(x: f32, y: f32, poly: &[NotatorPoint2D]) -> bool {
    if poly.len() < 3 {
        return false;
    }
    let mut inside = false;
    let mut j = poly.len() - 1;
    for i in 0..poly.len() {
        let pi = poly[i];
        let pj = poly[j];
        let intersects = ((pi.y > y) != (pj.y > y))
            && (x < (pj.x - pi.x) * (y - pi.y) / (pj.y - pi.y + 1e-12) + pi.x);
        if intersects {
            inside = !inside;
        }
        j = i;
    }
    inside
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

    fn mk_line(x0: f32, y0: f32, x1: f32, y1: f32, n: usize) -> Vec<StrokePoint> {
        (0..n)
            .map(|i| {
                let t = i as f32 / (n - 1).max(1) as f32;
                StrokePoint::from_input(NotatorInputSample {
                    x: x0 + (x1 - x0) * t,
                    y: y0 + (y1 - y0) * t,
                    timestamp: t as f64 * 0.1,
                    force: 0.6,
                    ..Default::default()
                })
            })
            .collect()
    }

    #[test]
    fn spatial_hash_queries_and_removes_cleanly() {
        let mut grid = SpatialIndex::new();
        grid.insert(1, NotatorRect::new(0.0, 0.0, 40.0, 40.0));
        grid.insert(2, NotatorRect::new(150.0, 150.0, 210.0, 210.0));
        grid.insert(3, NotatorRect::new(30.0, 30.0, 160.0, 160.0));

        let q1 = grid.query_rect(NotatorRect::new(5.0, 5.0, 20.0, 20.0));
        assert!(q1.contains(&1));
        assert!(!q1.contains(&2));

        let q2 = grid.query_rect(NotatorRect::new(140.0, 140.0, 170.0, 170.0));
        assert!(q2.contains(&2));
        assert!(q2.contains(&3));
        assert!(!q2.contains(&1));

        grid.remove(3);
        let q3 = grid.query_rect(NotatorRect::new(140.0, 140.0, 170.0, 170.0));
        assert!(!q3.contains(&3));
        assert!(q3.contains(&2));
    }

    #[test]
    fn precision_eraser_splits_stroke_into_two_clean_substrokes() {
        let line = mk_line(0.0, 50.0, 100.0, 50.0, 20);
        let split = split_stroke_by_eraser(&line, 50.0, 50.0, 8.0).expect("must hit stroke");
        assert_eq!(split.len(), 2, "expected 2 fragments after middle cut");
        assert!(split[0].last().unwrap().x < 43.0);
        assert!(split[1].first().unwrap().x > 57.0);
    }

    #[test]
    fn precision_eraser_clips_diagonal_sides_caps_and_tangents() {
        let mut ink = mk_line(0.0, 50.0, 100.0, 50.0, 2);
        ink[0].force = 0.2;
        ink[1].force = 1.2;
        let diagonal = EraserSweep { start: (0.0, 0.0), end: (100.0, 100.0) };
        let split = diagonal.split(&ink, 10.0).unwrap();
        assert_eq!(split.len(), 2);
        let low = *split[0].last().unwrap();
        let high = split[1][0];
        let reach = 10.0 * std::f32::consts::SQRT_2;
        assert!((low.x - (50.0 - reach)).abs() < 0.001);
        assert!((high.x - (50.0 + reach)).abs() < 0.001);
        assert!((low.force - (0.2 + low.x / 100.0)).abs() < 0.001);
        assert!((high.timestamp - high.x as f64 / 1000.0).abs() < 1e-6);
        assert_eq!(split[0][0], ink[0]);
        assert_eq!(split[1][1], ink[1]);

        let parallel = EraserSweep { start: (70.0, 56.0), end: (30.0, 56.0) };
        let split = parallel.split(&ink, 10.0).unwrap();
        assert_eq!(split[0].last().unwrap().x, 22.0);
        assert_eq!(split[1][0].x, 78.0);

        // A single point of contact removes no length from a precision stroke.
        assert!(split_stroke_by_eraser(&ink, 50.0, 60.0, 10.0).is_none());
        let tap = split_stroke_by_eraser(&ink, 50.0, 50.0, 10.0).unwrap();
        for fragment in tap {
            assert!(split_stroke_by_eraser(&fragment, 50.0, 50.0, 10.0).is_none());
        }
    }

    #[test]
    fn lasso_point_in_polygon_works() {
        let square = vec![
            NotatorPoint2D::new(0.0, 0.0),
            NotatorPoint2D::new(100.0, 0.0),
            NotatorPoint2D::new(100.0, 100.0),
            NotatorPoint2D::new(0.0, 100.0),
        ];
        assert!(point_in_polygon(50.0, 50.0, &square));
        assert!(!point_in_polygon(150.0, 50.0, &square));
    }
}
