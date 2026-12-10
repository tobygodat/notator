use std::f32::consts::{PI, TAU};

use crate::spatial::point_segment_dist_sq;
use crate::types::{NotatorShapeKind, StrokePoint};

/// Minimum stroke arc length required before attempting Hold-to-Snap.
const MIN_SNAP_LENGTH_PT: f32 = 24.0;

#[derive(Debug, Clone)]
pub enum ShapeGeometry {
    Line {
        start: (f32, f32),
        end: (f32, f32),
    },
    Arrow {
        start: (f32, f32),
        end: (f32, f32),
    },
    Circle {
        cx: f32,
        cy: f32,
        radius: f32,
    },
    Ellipse {
        cx: f32,
        cy: f32,
        rx: f32,
        ry: f32,
        angle: f32,
    },
    Rectangle {
        corners: [(f32, f32); 4],
    },
    Triangle {
        corners: [(f32, f32); 3],
    },
}

#[derive(Debug, Clone)]
pub struct SnappedShape {
    pub kind: NotatorShapeKind,
    pub geometry: ShapeGeometry,
    pub points: Vec<StrokePoint>,
    pub template_point: StrokePoint,
}

fn dist(a: (f32, f32), b: (f32, f32)) -> f32 {
    let dx = b.0 - a.0;
    let dy = b.1 - a.1;
    (dx * dx + dy * dy).sqrt()
}

fn polyline_length(pts: &[(f32, f32)]) -> f32 {
    pts.windows(2).map(|w| dist(w[0], w[1])).sum()
}

fn rdp_simplify(pts: &[(f32, f32)], eps: f32) -> Vec<(f32, f32)> {
    if pts.len() <= 2 {
        return pts.to_vec();
    }
    let first = pts[0];
    let last = *pts.last().unwrap();
    let mut max_d2 = -1.0f32;
    let mut max_idx = 0usize;
    for (i, &p) in pts.iter().enumerate().skip(1).take(pts.len() - 2) {
        let d2 = point_segment_dist_sq(p.0, p.1, first.0, first.1, last.0, last.1);
        if d2 > max_d2 {
            max_d2 = d2;
            max_idx = i;
        }
    }
    if max_d2 > eps * eps {
        let mut left = rdp_simplify(&pts[..=max_idx], eps);
        let right = rdp_simplify(&pts[max_idx..], eps);
        left.pop();
        left.extend_from_slice(&right);
        left
    } else {
        vec![first, last]
    }
}

/// Resamples a geometric polyline into clean `StrokePoint`s preserving nib attributes.
fn sample_polyline(vertices: &[(f32, f32)], tmpl: StrokePoint, spacing: f32) -> Vec<StrokePoint> {
    let mut out = Vec::new();
    if vertices.is_empty() {
        return out;
    }
    let mut t_acc = tmpl.timestamp;
    for (seg_idx, w) in vertices.windows(2).enumerate() {
        let d = dist(w[0], w[1]);
        let steps = ((d / spacing).ceil() as usize).clamp(1, 96);
        let start_s = usize::from(seg_idx > 0);
        for s in start_s..=steps {
            let u = s as f32 / steps as f32;
            t_acc += 1.0 / 240.0;
            out.push(StrokePoint {
                x: w[0].0 + (w[1].0 - w[0].0) * u,
                y: w[0].1 + (w[1].1 - w[0].1) * u,
                timestamp: t_acc,
                estimation_id: 0,
                ..tmpl
            });
        }
    }
    out
}

pub fn generate_shape_points(geom: &ShapeGeometry, tmpl: StrokePoint) -> Vec<StrokePoint> {
    match *geom {
        ShapeGeometry::Line { start, end } => sample_polyline(&[start, end], tmpl, 4.0),
        ShapeGeometry::Arrow { start, end } => {
            let dx = end.0 - start.0;
            let dy = end.1 - start.1;
            let len = (dx * dx + dy * dy).sqrt().max(1.0);
            let ux = dx / len;
            let uy = dy / len;
            let head_len = (len * 0.18).clamp(10.0, 26.0);
            let spread = 28.0_f32.to_radians();
            let wing = |angle: f32| {
                let c = angle.cos();
                let s = angle.sin();
                let rx = -(ux * c - uy * s);
                let ry = -(ux * s + uy * c);
                (end.0 + rx * head_len, end.1 + ry * head_len)
            };
            let w1 = wing(spread);
            let w2 = wing(-spread);
            // Continuous path: shaft -> tip -> wing1 -> tip -> wing2
            sample_polyline(&[start, end, w1, end, w2], tmpl, 3.0)
        }
        ShapeGeometry::Circle { cx, cy, radius } => {
            let segs = ((TAU * radius / 4.0).ceil() as usize).clamp(36, 128);
            let mut pts = Vec::with_capacity(segs + 1);
            for i in 0..=segs {
                let theta = (i as f32 / segs as f32) * TAU;
                pts.push(StrokePoint {
                    x: cx + radius * theta.cos(),
                    y: cy + radius * theta.sin(),
                    timestamp: tmpl.timestamp + i as f64 / 240.0,
                    estimation_id: 0,
                    ..tmpl
                });
            }
            pts
        }
        ShapeGeometry::Ellipse {
            cx,
            cy,
            rx,
            ry,
            angle,
        } => {
            let approx_circ = PI * (3.0 * (rx + ry) - ((3.0 * rx + ry) * (rx + 3.0 * ry)).sqrt());
            let segs = ((approx_circ / 4.0).ceil() as usize).clamp(40, 140);
            let ca = angle.cos();
            let sa = angle.sin();
            let mut pts = Vec::with_capacity(segs + 1);
            for i in 0..=segs {
                let theta = (i as f32 / segs as f32) * TAU;
                let lx = rx * theta.cos();
                let ly = ry * theta.sin();
                pts.push(StrokePoint {
                    x: cx + lx * ca - ly * sa,
                    y: cy + lx * sa + ly * ca,
                    timestamp: tmpl.timestamp + i as f64 / 240.0,
                    estimation_id: 0,
                    ..tmpl
                });
            }
            pts
        }
        ShapeGeometry::Rectangle { corners } => {
            let path = [corners[0], corners[1], corners[2], corners[3], corners[0]];
            sample_polyline(&path, tmpl, 4.0)
        }
        ShapeGeometry::Triangle { corners } => {
            let path = [corners[0], corners[1], corners[2], corners[0]];
            sample_polyline(&path, tmpl, 4.0)
        }
    }
}

/// Fits a crisp geometric primitive (`Line`, `Arrow`, `Circle`, `Ellipse`, `Rectangle`, `Triangle`)
/// against raw stroke points in <0.2ms.
pub fn fit_shape(points: &[StrokePoint]) -> Option<SnappedShape> {
    if points.len() < 4 {
        return None;
    }

    let xy: Vec<(f32, f32)> = points.iter().map(|p| (p.x, p.y)).collect();
    let total_len = polyline_length(&xy);
    if total_len < MIN_SNAP_LENGTH_PT {
        return None;
    }

    // Representative stroke template (average force & altitude for uniform snapped look).
    let avg_force = points.iter().map(|p| p.force).sum::<f32>() / points.len() as f32;
    let avg_alt = points.iter().map(|p| p.altitude).sum::<f32>() / points.len() as f32;
    let tmpl = StrokePoint {
        force: avg_force,
        altitude: avg_alt,
        ..points[0]
    };

    let start = xy[0];
    let end = *xy.last().unwrap();
    let end_gap = dist(start, end);

    let (mut min_x, mut min_y, mut max_x, mut max_y) = (start.0, start.1, start.0, start.1);
    for &(x, y) in &xy {
        min_x = min_x.min(x);
        min_y = min_y.min(y);
        max_x = max_x.max(x);
        max_y = max_y.max(y);
    }
    let bbox_diag = ((max_x - min_x).powi(2) + (max_y - min_y).powi(2)).sqrt();
    if bbox_diag < 12.0 {
        return None;
    }

    // 1. Check Arrow (open stroke: mostly straight shaft followed by 1 or 2 sharp barb segments near tip).
    if end_gap > bbox_diag * 0.45 {
        let simp = rdp_simplify(&xy, (bbox_diag * 0.045).clamp(3.0, 12.0));
        if simp.len() >= 3 && simp.len() <= 5 {
            // Find the longest segment; for an arrow drawn shaft -> wing(s), segment 0 is the shaft.
            let shaft_len = dist(simp[0], simp[1]);
            let rest_len: f32 = simp[1..].windows(2).map(|w| dist(w[0], w[1])).sum();
            if shaft_len > bbox_diag * 0.65 && rest_len > 8.0 && rest_len < shaft_len * 0.9 {
                let s_dx = simp[1].0 - simp[0].0;
                let s_dy = simp[1].1 - simp[0].1;
                let b_dx = simp[2].0 - simp[1].0;
                let b_dy = simp[2].1 - simp[1].1;
                let s_d = (s_dx * s_dx + s_dy * s_dy).sqrt().max(1e-4);
                let b_d = (b_dx * b_dx + b_dy * b_dy).sqrt().max(1e-4);
                let dot = (s_dx * b_dx + s_dy * b_dy) / (s_d * b_d);
                // Barb bends sharply back toward the shaft (dot < -0.35).
                if dot < -0.35 && b_d < shaft_len * 0.45 {
                    let geom = ShapeGeometry::Arrow {
                        start: simp[0],
                        end: simp[1],
                    };
                    let pts = generate_shape_points(&geom, tmpl);
                    return Some(SnappedShape {
                        kind: NotatorShapeKind::Arrow,
                        geometry: geom,
                        points: pts,
                        template_point: tmpl,
                    });
                }
            }
        }
    }

    // 2. Check Straight Line (open stroke where max perpendicular error is small).
    if end_gap > total_len * 0.88 {
        let max_dev = xy
            .iter()
            .map(|&p| point_segment_dist_sq(p.0, p.1, start.0, start.1, end.0, end.1).sqrt())
            .fold(0.0f32, f32::max);
        if max_dev <= (end_gap * 0.08).clamp(4.0, 18.0) {
            let geom = ShapeGeometry::Line { start, end };
            let pts = generate_shape_points(&geom, tmpl);
            return Some(SnappedShape {
                kind: NotatorShapeKind::Line,
                geometry: geom,
                points: pts,
                template_point: tmpl,
            });
        }
    }

    // Closed-shape threshold: endpoints must return reasonably close to start.
    let is_closed = end_gap <= (bbox_diag * 0.32).max(20.0);
    if !is_closed {
        return None;
    }

    // Compute centroid & 2x2 PCA covariance for Ellipse / Circle / Oriented Rectangle fitting.
    let n = xy.len() as f32;
    let cx = xy.iter().map(|p| p.0).sum::<f32>() / n;
    let cy = xy.iter().map(|p| p.1).sum::<f32>() / n;

    let mut cxx = 0.0f32;
    let mut cxy = 0.0f32;
    let mut cyy = 0.0f32;
    for &(x, y) in &xy {
        let dx = x - cx;
        let dy = y - cy;
        cxx += dx * dx;
        cxy += dx * dy;
        cyy += dy * dy;
    }
    cxx /= n;
    cxy /= n;
    cyy /= n;

    let angle = 0.5 * (2.0 * cxy).atan2(cxx - cyy);
    let ca = angle.cos();
    let sa = angle.sin();

    // Project onto principal axes to measure oriented bounding box and ellipse semi-axes.
    let (mut min_u, mut max_u) = (f32::INFINITY, f32::NEG_INFINITY);
    let (mut min_v, mut max_v) = (f32::INFINITY, f32::NEG_INFINITY);
    for &(x, y) in &xy {
        let dx = x - cx;
        let dy = y - cy;
        let u = dx * ca + dy * sa;
        let v = -dx * sa + dy * ca;
        min_u = min_u.min(u);
        max_u = max_u.max(u);
        min_v = min_v.min(v);
        max_v = max_v.max(v);
    }
    let rx = (0.5 * (max_u - min_u)).max(4.0);
    let ry = (0.5 * (max_v - min_v)).max(4.0);
    let obb_cx_local = 0.5 * (min_u + max_u);
    let obb_cy_local = 0.5 * (min_v + max_v);
    let fit_cx = cx + obb_cx_local * ca - obb_cy_local * sa;
    let fit_cy = cy + obb_cx_local * sa + obb_cy_local * ca;

    // Measure normalized radial fit error to ellipse.
    let ellipse_err: f32 = xy
        .iter()
        .map(|&(x, y)| {
            let dx = x - fit_cx;
            let dy = y - fit_cy;
            let u = (dx * ca + dy * sa) / rx;
            let v = (-dx * sa + dy * ca) / ry;
            ((u * u + v * v).sqrt() - 1.0).abs()
        })
        .sum::<f32>()
        / n;

    // Measure fit error to oriented rectangle (distance to nearest OBB side normalized by min(rx, ry)).
    let rect_err: f32 = xy
        .iter()
        .map(|&(x, y)| {
            let dx = x - fit_cx;
            let dy = y - fit_cy;
            let u = (dx * ca + dy * sa).abs();
            let v = (-dx * sa + dy * ca).abs();
            let du = (rx - u).abs() / rx;
            let dv = (ry - v).abs() / ry;
            du.min(dv)
        })
        .sum::<f32>()
        / n;

    // Polygon simplification on closed loop to distinguish Triangle / Rectangle from smooth curves.
    let mut closed_xy = xy.clone();
    closed_xy.push(start);
    let poly_eps = (bbox_diag * 0.065).clamp(5.0, 18.0);
    let mut poly = rdp_simplify(&closed_xy, poly_eps);
    // Remove closing duplicate vertex for corner counting.
    if poly.len() >= 2 && dist(*poly.first().unwrap(), *poly.last().unwrap()) < poly_eps * 1.5 {
        poly.pop();
    }
    // Merge very close consecutive corners (e.g., where the user closed a triangle slightly past start).
    let mut corners: Vec<(f32, f32)> = Vec::new();
    for p in poly {
        if corners.last().is_none_or(|&prev| dist(prev, p) > bbox_diag * 0.14) {
            corners.push(p);
        }
    }
    if corners.len() >= 2 && dist(corners[0], *corners.last().unwrap()) <= bbox_diag * 0.14 {
        corners.pop();
    }

    // 3. Triangle check (3 distinct corners with low edge residual).
    if corners.len() == 3 {
        let tri = [corners[0], corners[1], corners[2]];
        let tri_err: f32 = xy
            .iter()
            .map(|&p| {
                let d0 = point_segment_dist_sq(p.0, p.1, tri[0].0, tri[0].1, tri[1].0, tri[1].1);
                let d1 = point_segment_dist_sq(p.0, p.1, tri[1].0, tri[1].1, tri[2].0, tri[2].1);
                let d2 = point_segment_dist_sq(p.0, p.1, tri[2].0, tri[2].1, tri[0].0, tri[0].1);
                d0.min(d1).min(d2).sqrt()
            })
            .sum::<f32>()
            / n;
        if tri_err < bbox_diag * 0.075 {
            let geom = ShapeGeometry::Triangle { corners: tri };
            let pts = generate_shape_points(&geom, tmpl);
            return Some(SnappedShape {
                kind: NotatorShapeKind::Triangle,
                geometry: geom,
                points: pts,
                template_point: tmpl,
            });
        }
    }

    // 4. Rectangle check (beats ellipse when 4 corners or clearly lower box residual).
    if rect_err < 0.15 && (rect_err < ellipse_err * 0.92 || corners.len() == 4) {
        let to_world = |u: f32, v: f32| (fit_cx + u * ca - v * sa, fit_cy + u * sa + v * ca);
        // Snap near axis-aligned rectangles cleanly to 0 deg for tidy diagrams.
        let snapped_angle = if angle.abs() < 0.14
            || (angle.abs() - PI * 0.5).abs() < 0.14
            || (angle.abs() - PI).abs() < 0.14
        {
            0.0
        } else {
            angle
        };
        let corners_arr = if snapped_angle == 0.0 {
            [
                (min_x, min_y),
                (max_x, min_y),
                (max_x, max_y),
                (min_x, max_y),
            ]
        } else {
            [
                to_world(-rx, -ry),
                to_world(rx, -ry),
                to_world(rx, ry),
                to_world(-rx, ry),
            ]
        };
        let geom = ShapeGeometry::Rectangle {
            corners: corners_arr,
        };
        let pts = generate_shape_points(&geom, tmpl);
        return Some(SnappedShape {
            kind: NotatorShapeKind::Rectangle,
            geometry: geom,
            points: pts,
            template_point: tmpl,
        });
    }

    // 5. Circle vs Ellipse.
    if ellipse_err < 0.22 {
        let aspect = rx.min(ry) / rx.max(ry);
        if aspect >= 0.80 {
            let radius = 0.5 * (rx + ry);
            let geom = ShapeGeometry::Circle {
                cx: fit_cx,
                cy: fit_cy,
                radius,
            };
            let pts = generate_shape_points(&geom, tmpl);
            return Some(SnappedShape {
                kind: NotatorShapeKind::Circle,
                geometry: geom,
                points: pts,
                template_point: tmpl,
            });
        } else {
            let geom = ShapeGeometry::Ellipse {
                cx: fit_cx,
                cy: fit_cy,
                rx,
                ry,
                angle,
            };
            let pts = generate_shape_points(&geom, tmpl);
            return Some(SnappedShape {
                kind: NotatorShapeKind::Ellipse,
                geometry: geom,
                points: pts,
                template_point: tmpl,
            });
        }
    }

    None
}

/// Interactive post-snap drag adjustment: lets the user move the stylus after snapping
/// to rotate/scale the snapped primitive cleanly before lifting the Pencil.
pub fn adjust_snapped_shape(shape: &mut SnappedShape, drag_x: f32, drag_y: f32) {
    match &mut shape.geometry {
        ShapeGeometry::Line { end, .. } | ShapeGeometry::Arrow { end, .. } => {
            *end = (drag_x, drag_y);
        }
        ShapeGeometry::Circle { cx, cy, radius } => {
            *radius = dist((*cx, *cy), (drag_x, drag_y)).max(6.0);
        }
        ShapeGeometry::Ellipse {
            cx,
            cy,
            rx,
            ry,
            angle,
        } => {
            let dx = drag_x - *cx;
            let dy = drag_y - *cy;
            let new_r = (dx * dx + dy * dy).sqrt().max(8.0);
            let ratio = (*ry / rx.max(1.0)).clamp(0.2, 5.0);
            *rx = new_r;
            *ry = (new_r * ratio).max(4.0);
            *angle = dy.atan2(dx);
        }
        ShapeGeometry::Rectangle { corners } => {
            let anchor = corners[0];
            corners[1] = (drag_x, anchor.1);
            corners[2] = (drag_x, drag_y);
            corners[3] = (anchor.0, drag_y);
        }
        ShapeGeometry::Triangle { corners } => {
            let cx = (corners[0].0 + corners[1].0 + corners[2].0) / 3.0;
            let cy = (corners[0].1 + corners[1].1 + corners[2].1) / 3.0;
            let prev_r = dist((cx, cy), corners[2]).max(6.0);
            let new_r = dist((cx, cy), (drag_x, drag_y)).max(6.0);
            let scale = new_r / prev_r;
            let d_angle = (drag_y - cy).atan2(drag_x - cx)
                - (corners[2].1 - cy).atan2(corners[2].0 - cx);
            let ca = d_angle.cos();
            let sa = d_angle.sin();
            for c in corners.iter_mut() {
                let lx = (c.0 - cx) * scale;
                let ly = (c.1 - cy) * scale;
                *c = (cx + lx * ca - ly * sa, cy + lx * sa + ly * ca);
            }
        }
    }
    shape.points = generate_shape_points(&shape.geometry, shape.template_point);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::NotatorInputSample;

    fn pts_from_xy(coords: &[(f32, f32)]) -> Vec<StrokePoint> {
        coords
            .iter()
            .enumerate()
            .map(|(i, &(x, y))| {
                StrokePoint::from_input(NotatorInputSample {
                    x,
                    y,
                    timestamp: i as f64 / 240.0,
                    force: 0.6,
                    ..Default::default()
                })
            })
            .collect()
    }

    fn interp_path(vertices: &[(f32, f32)], per_seg: usize) -> Vec<StrokePoint> {
        let mut xy = Vec::new();
        for w in vertices.windows(2) {
            for s in 0..per_seg {
                let t = s as f32 / per_seg as f32;
                xy.push((w[0].0 + (w[1].0 - w[0].0) * t, w[0].1 + (w[1].1 - w[0].1) * t));
            }
        }
        xy.push(*vertices.last().unwrap());
        pts_from_xy(&xy)
    }

    #[test]
    fn recognizes_all_six_geometric_shapes() {
        // 1. Line
        let line = interp_path(&[(10.0, 20.0), (140.0, 45.0)], 20);
        assert_eq!(fit_shape(&line).unwrap().kind, NotatorShapeKind::Line);

        // 2. Arrow
        let arrow = interp_path(
            &[(20.0, 50.0), (160.0, 50.0), (138.0, 35.0), (160.0, 50.0), (138.0, 65.0)],
            12,
        );
        assert_eq!(fit_shape(&arrow).unwrap().kind, NotatorShapeKind::Arrow);

        // 3. Circle
        let circle_xy: Vec<(f32, f32)> = (0..=48)
            .map(|i| {
                let a = (i as f32 / 48.0) * TAU;
                (100.0 + 45.0 * a.cos(), 100.0 + 45.0 * a.sin())
            })
            .collect();
        assert_eq!(
            fit_shape(&pts_from_xy(&circle_xy)).unwrap().kind,
            NotatorShapeKind::Circle
        );

        // 4. Ellipse
        let ellipse_xy: Vec<(f32, f32)> = (0..=48)
            .map(|i| {
                let a = (i as f32 / 48.0) * TAU;
                (100.0 + 80.0 * a.cos(), 100.0 + 35.0 * a.sin())
            })
            .collect();
        assert_eq!(
            fit_shape(&pts_from_xy(&ellipse_xy)).unwrap().kind,
            NotatorShapeKind::Ellipse
        );

        // 5. Rectangle
        let rect = interp_path(
            &[
                (10.0, 10.0),
                (130.0, 10.0),
                (130.0, 90.0),
                (10.0, 90.0),
                (10.0, 10.0),
            ],
            12,
        );
        assert_eq!(fit_shape(&rect).unwrap().kind, NotatorShapeKind::Rectangle);

        // 6. Triangle
        let tri = interp_path(
            &[(60.0, 10.0), (120.0, 110.0), (10.0, 110.0), (60.0, 10.0)],
            12,
        );
        assert_eq!(fit_shape(&tri).unwrap().kind, NotatorShapeKind::Triangle);
    }

    #[test]
    fn snapped_line_supports_endpoint_drag() {
        let line = interp_path(&[(10.0, 20.0), (100.0, 20.0)], 10);
        let mut snapped = fit_shape(&line).unwrap();
        adjust_snapped_shape(&mut snapped, 180.0, 90.0);
        let last = snapped.points.last().unwrap();
        assert!((last.x - 180.0).abs() < 1e-2);
        assert!((last.y - 90.0).abs() < 1e-2);
    }
}
