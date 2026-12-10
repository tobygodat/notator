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

/// Precision Eraser: splits a stroke cleanly around an eraser circle `(ex, ey, radius)`.
/// Returns `None` if the eraser does not touch the stroke; otherwise returns `Some(fragments)`
/// where `fragments` may be empty (entire stroke erased) or 1..N clean sub-strokes.
pub fn split_stroke_by_eraser(
    points: &[StrokePoint],
    ex: f32,
    ey: f32,
    radius: f32,
) -> Option<Vec<Vec<StrokePoint>>> {
    if !polyline_hits_circle(points, ex, ey, radius) {
        return None;
    }
    if points.len() == 1 {
        return Some(Vec::new());
    }

    // Subdivide long segments slightly so boundary cuts land right at the eraser circumference.
    let mut dense = Vec::with_capacity(points.len() * 2);
    dense.push(points[0]);
    for w in points.windows(2) {
        let dx = w[1].x - w[0].x;
        let dy = w[1].y - w[0].y;
        let d = (dx * dx + dy * dy).sqrt();
        let steps = (d / (radius * 0.35).clamp(1.0, 4.0)).ceil() as usize;
        let steps = steps.clamp(1, 32);
        for s in 1..=steps {
            let t = s as f32 / steps as f32;
            dense.push(lerp_stroke_point(w[0], w[1], t));
        }
    }

    let r2 = radius * radius;
    let mut fragments: Vec<Vec<StrokePoint>> = Vec::new();
    let mut current: Vec<StrokePoint> = Vec::new();

    for pt in dense {
        let dx = pt.x - ex;
        let dy = pt.y - ey;
        let inside = dx * dx + dy * dy <= r2;
        if inside {
            if current.len() >= 2 {
                fragments.push(std::mem::take(&mut current));
            } else {
                current.clear();
            }
        } else {
            current.push(pt);
        }
    }
    if current.len() >= 2 {
        fragments.push(current);
    }

    Some(fragments)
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
