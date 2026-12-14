use std::f32::consts::{FRAC_PI_2, FRAC_PI_4, PI, TAU};

use crate::spatial::point_segment_dist_sq;
use crate::types::{NotatorShapeKind, StrokePoint};

/// Minimum stroke arc length required before attempting Hold-to-Snap.
const MIN_SNAP_LENGTH_PT: f32 = 24.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ShapeSnapOptions {
    pub snap_angles: bool,
    pub snap_to_grid: bool,
    pub grid_spacing_pt: f32,
}

impl Default for ShapeSnapOptions {
    fn default() -> Self {
        Self {
            snap_angles: true,
            snap_to_grid: false,
            grid_spacing_pt: 0.0,
        }
    }
}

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
    pub options: ShapeSnapOptions,
    origin_geometry: ShapeGeometry,
    origin_drag_point: (f32, f32),
}

fn snap_angle_45(angle: f32, tolerance_deg: f32) -> (f32, bool) {
    let nearest = (angle / FRAC_PI_4).round() * FRAC_PI_4;
    if (angle - nearest).abs() <= tolerance_deg.to_radians() {
        (nearest, true)
    } else {
        (angle, false)
    }
}

fn is_axis_aligned_angle(angle: f32) -> bool {
    let nearest_90 = (angle / FRAC_PI_2).round() * FRAC_PI_2;
    (angle - nearest_90).abs() < 1e-4
}

fn has_grid(opts: ShapeSnapOptions) -> bool {
    opts.snap_to_grid && opts.grid_spacing_pt.is_finite() && opts.grid_spacing_pt > 1.0
}

fn snap_scalar_to_grid(v: f32, opts: ShapeSnapOptions) -> f32 {
    if !has_grid(opts) {
        return v;
    }
    let spacing = opts.grid_spacing_pt;
    let nearest = (v / spacing).round() * spacing;
    if (v - nearest).abs() <= 0.38 * spacing {
        nearest
    } else {
        v
    }
}

fn snap_point_to_grid(p: (f32, f32), opts: ShapeSnapOptions) -> (f32, f32) {
    (
        snap_scalar_to_grid(p.0, opts),
        snap_scalar_to_grid(p.1, opts),
    )
}

fn snap_radius_to_grid(r: f32, opts: ShapeSnapOptions, min_r: f32) -> f32 {
    let clamped = r.max(min_r);
    let snapped = snap_scalar_to_grid(clamped, opts);
    if snapped >= min_r { snapped } else { clamped }
}

fn snap_segment_endpoint(
    start: (f32, f32),
    raw_end: (f32, f32),
    opts: ShapeSnapOptions,
) -> (f32, f32) {
    let dx = raw_end.0 - start.0;
    let dy = raw_end.1 - start.1;
    let len = (dx * dx + dy * dy).sqrt();
    if len < 1e-3 {
        return snap_point_to_grid(raw_end, opts);
    }
    if opts.snap_angles {
        let angle = dy.atan2(dx);
        let (snapped, did_snap) = snap_angle_45(angle, 6.5);
        if did_snap {
            let c = snapped.cos();
            let s = snapped.sin();
            let mut end = (start.0 + len * c, start.1 + len * s);
            if has_grid(opts) {
                if s.abs() < 1e-4 {
                    end.0 = snap_scalar_to_grid(end.0, opts);
                    end.1 = start.1;
                } else if c.abs() < 1e-4 {
                    end.0 = start.0;
                    end.1 = snap_scalar_to_grid(end.1, opts);
                } else {
                    let gx = snap_scalar_to_grid(end.0, opts);
                    if (gx - start.0) * c > 1e-3 {
                        let d_proj = (gx - start.0).abs();
                        end = (gx, start.1 + d_proj * s.signum());
                    }
                }
            }
            return end;
        }
    }
    snap_point_to_grid(raw_end, opts)
}

fn triangle_area2(c: [(f32, f32); 3]) -> f32 {
    ((c[1].0 - c[0].0) * (c[2].1 - c[0].1) - (c[1].1 - c[0].1) * (c[2].0 - c[0].0)).abs()
}

fn build_snapped(
    kind: NotatorShapeKind,
    geometry: ShapeGeometry,
    tmpl: StrokePoint,
    opts: ShapeSnapOptions,
    origin_drag_point: (f32, f32),
) -> SnappedShape {
    let points = generate_shape_points(&geometry, tmpl);
    let origin_geometry = geometry.clone();
    SnappedShape {
        kind,
        geometry,
        points,
        template_point: tmpl,
        options: opts,
        origin_geometry,
        origin_drag_point,
    }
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
/// against raw stroke points in <0.2ms using default snapping options.
pub fn fit_shape(points: &[StrokePoint]) -> Option<SnappedShape> {
    fit_shape_with_options(points, ShapeSnapOptions::default())
}

/// Fits a crisp geometric primitive with explicit angle-snapping and grid-snapping options.
pub fn fit_shape_with_options(
    points: &[StrokePoint],
    opts: ShapeSnapOptions,
) -> Option<SnappedShape> {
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
                    let s0 = snap_point_to_grid(simp[0], opts);
                    let s1 = snap_segment_endpoint(s0, simp[1], opts);
                    let geom = ShapeGeometry::Arrow { start: s0, end: s1 };
                    return Some(build_snapped(NotatorShapeKind::Arrow, geom, tmpl, opts, s1));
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
            let s0 = snap_point_to_grid(start, opts);
            let s1 = snap_segment_endpoint(s0, end, opts);
            let geom = ShapeGeometry::Line { start: s0, end: s1 };
            return Some(build_snapped(NotatorShapeKind::Line, geom, tmpl, opts, s1));
        }
    }

    // A fixed gap allowance closes even an entire missing side on small marks.
    let is_closed = end_gap <= bbox_diag * 0.32;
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
            let snapped_tri = [
                snap_point_to_grid(tri[0], opts),
                snap_point_to_grid(tri[1], opts),
                snap_point_to_grid(tri[2], opts),
            ];
            let final_tri = if triangle_area2(snapped_tri) > 1.0 {
                snapped_tri
            } else {
                tri
            };
            let geom = ShapeGeometry::Triangle { corners: final_tri };
            return Some(build_snapped(
                NotatorShapeKind::Triangle,
                geom,
                tmpl,
                opts,
                end,
            ));
        }
    }

    // 4. Rectangle check (beats ellipse when 4 corners or clearly lower box residual).
    if rect_err < 0.15 && (rect_err < ellipse_err * 0.92 || corners.len() == 4) {
        let snapped_angle = if opts.snap_angles {
            snap_angle_45(angle, 7.0).0
        } else {
            angle
        };
        let corners_arr = if opts.snap_angles && is_axis_aligned_angle(snapped_angle) {
            let sx0 = snap_scalar_to_grid(min_x, opts);
            let sx1 = snap_scalar_to_grid(max_x, opts);
            let sy0 = snap_scalar_to_grid(min_y, opts);
            let sy1 = snap_scalar_to_grid(max_y, opts);
            let (x0, x1) = if sx1 - sx0 >= 8.0 {
                (sx0, sx1)
            } else {
                (min_x, max_x)
            };
            let (y0, y1) = if sy1 - sy0 >= 8.0 {
                (sy0, sy1)
            } else {
                (min_y, max_y)
            };
            [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        } else {
            let ca2 = snapped_angle.cos();
            let sa2 = snapped_angle.sin();
            let (mut mu, mut xu) = (f32::INFINITY, f32::NEG_INFINITY);
            let (mut mv, mut xv) = (f32::INFINITY, f32::NEG_INFINITY);
            for &(x, y) in &xy {
                let dx = x - cx;
                let dy = y - cy;
                let u = dx * ca2 + dy * sa2;
                let v = -dx * sa2 + dy * ca2;
                mu = mu.min(u);
                xu = xu.max(u);
                mv = mv.min(v);
                xv = xv.max(v);
            }
            let rrx = snap_radius_to_grid(0.5 * (xu - mu), opts, 4.0);
            let rry = snap_radius_to_grid(0.5 * (xv - mv), opts, 4.0);
            let lcx = 0.5 * (mu + xu);
            let lcy = 0.5 * (mv + xv);
            let (rcx, rcy) = snap_point_to_grid(
                (cx + lcx * ca2 - lcy * sa2, cy + lcx * sa2 + lcy * ca2),
                opts,
            );
            let to_world = |u: f32, v: f32| (rcx + u * ca2 - v * sa2, rcy + u * sa2 + v * ca2);
            [
                to_world(-rrx, -rry),
                to_world(rrx, -rry),
                to_world(rrx, rry),
                to_world(-rrx, rry),
            ]
        };
        let geom = ShapeGeometry::Rectangle {
            corners: corners_arr,
        };
        return Some(build_snapped(
            NotatorShapeKind::Rectangle,
            geom,
            tmpl,
            opts,
            end,
        ));
    }

    // 5. Circle vs Ellipse.
    if ellipse_err < 0.22 {
        let aspect = rx.min(ry) / rx.max(ry);
        let (scx, scy) = snap_point_to_grid((fit_cx, fit_cy), opts);
        if aspect >= 0.80 {
            let radius = snap_radius_to_grid(0.5 * (rx + ry), opts, 6.0);
            let geom = ShapeGeometry::Circle {
                cx: scx,
                cy: scy,
                radius,
            };
            return Some(build_snapped(
                NotatorShapeKind::Circle,
                geom,
                tmpl,
                opts,
                end,
            ));
        } else {
            let final_angle = if opts.snap_angles {
                snap_angle_45(angle, 7.0).0
            } else {
                angle
            };
            let srx = snap_radius_to_grid(rx, opts, 4.0);
            let sry = snap_radius_to_grid(ry, opts, 4.0);
            let geom = ShapeGeometry::Ellipse {
                cx: scx,
                cy: scy,
                rx: srx,
                ry: sry,
                angle: final_angle,
            };
            return Some(build_snapped(
                NotatorShapeKind::Ellipse,
                geom,
                tmpl,
                opts,
                end,
            ));
        }
    }

    None
}

/// Interactive post-snap drag adjustment using the shape's stored `ShapeSnapOptions`.
pub fn adjust_snapped_shape(shape: &mut SnappedShape, drag_x: f32, drag_y: f32) {
    let opts = shape.options;
    adjust_snapped_shape_with_options(shape, drag_x, drag_y, opts);
}

/// Interactive post-snap drag adjustment for all 6 shapes using explicit `ShapeSnapOptions`.
/// Always transforms cleanly from `origin_geometry` so live 240Hz dragging has zero drift.
pub fn adjust_snapped_shape_with_options(
    shape: &mut SnappedShape,
    drag_x: f32,
    drag_y: f32,
    opts: ShapeSnapOptions,
) {
    shape.options = opts;
    match shape.origin_geometry {
        ShapeGeometry::Line { start, .. } => {
            let end = snap_segment_endpoint(start, (drag_x, drag_y), opts);
            shape.geometry = ShapeGeometry::Line { start, end };
        }
        ShapeGeometry::Arrow { start, .. } => {
            let end = snap_segment_endpoint(start, (drag_x, drag_y), opts);
            shape.geometry = ShapeGeometry::Arrow { start, end };
        }
        ShapeGeometry::Circle { cx, cy, .. } => {
            let radius = snap_radius_to_grid(dist((cx, cy), (drag_x, drag_y)), opts, 6.0);
            shape.geometry = ShapeGeometry::Circle { cx, cy, radius };
        }
        ShapeGeometry::Ellipse {
            cx, cy, rx, ry, ..
        } => {
            let dx = drag_x - cx;
            let dy = drag_y - cy;
            let ratio = (ry / rx.max(1.0)).clamp(0.2, 5.0);
            let new_rx = snap_radius_to_grid((dx * dx + dy * dy).sqrt(), opts, 8.0);
            let new_ry = snap_radius_to_grid(new_rx * ratio, opts, 4.0);
            let raw_angle = dy.atan2(dx);
            let new_angle = if opts.snap_angles {
                snap_angle_45(raw_angle, 7.0).0
            } else {
                raw_angle
            };
            shape.geometry = ShapeGeometry::Ellipse {
                cx,
                cy,
                rx: new_rx,
                ry: new_ry,
                angle: new_angle,
            };
        }
        ShapeGeometry::Rectangle { corners: orig } => {
            let cx = 0.25 * (orig[0].0 + orig[1].0 + orig[2].0 + orig[3].0);
            let cy = 0.25 * (orig[0].1 + orig[1].1 + orig[2].1 + orig[3].1);
            let ref_pt = if dist((cx, cy), shape.origin_drag_point) >= 6.0 {
                shape.origin_drag_point
            } else {
                orig[2]
            };
            let prev_r = dist((cx, cy), ref_pt).max(6.0);
            let new_r = dist((cx, cy), (drag_x, drag_y)).max(6.0);
            let scale = (new_r / prev_r).clamp(0.15, 8.0);
            let orig_edge_angle = (orig[1].1 - orig[0].1).atan2(orig[1].0 - orig[0].0);
            let raw_d_angle =
                (drag_y - cy).atan2(drag_x - cx) - (ref_pt.1 - cy).atan2(ref_pt.0 - cx);
            let target_angle = orig_edge_angle + raw_d_angle;
            let final_angle = if opts.snap_angles {
                snap_angle_45(target_angle, 7.0).0
            } else {
                target_angle
            };
            let eff_d_angle = final_angle - orig_edge_angle;
            let ca = eff_d_angle.cos();
            let sa = eff_d_angle.sin();
            let mut next = [(0.0, 0.0); 4];
            for (i, c) in orig.iter().enumerate() {
                let lx = (c.0 - cx) * scale;
                let ly = (c.1 - cy) * scale;
                next[i] = (cx + lx * ca - ly * sa, cy + lx * sa + ly * ca);
            }
            if has_grid(opts) {
                if opts.snap_angles && is_axis_aligned_angle(final_angle) {
                    let min_x = next.iter().map(|p| p.0).fold(f32::INFINITY, f32::min);
                    let max_x = next.iter().map(|p| p.0).fold(f32::NEG_INFINITY, f32::max);
                    let min_y = next.iter().map(|p| p.1).fold(f32::INFINITY, f32::min);
                    let max_y = next.iter().map(|p| p.1).fold(f32::NEG_INFINITY, f32::max);
                    let sx0 = snap_scalar_to_grid(min_x, opts);
                    let sx1 = snap_scalar_to_grid(max_x, opts);
                    let sy0 = snap_scalar_to_grid(min_y, opts);
                    let sy1 = snap_scalar_to_grid(max_y, opts);
                    let (x0, x1) = if sx1 - sx0 >= 8.0 {
                        (sx0, sx1)
                    } else {
                        (min_x, max_x)
                    };
                    let (y0, y1) = if sy1 - sy0 >= 8.0 {
                        (sy0, sy1)
                    } else {
                        (min_y, max_y)
                    };
                    next = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)];
                } else {
                    let rx = snap_radius_to_grid(0.5 * dist(orig[0], orig[1]) * scale, opts, 4.0);
                    let ry = snap_radius_to_grid(0.5 * dist(orig[1], orig[2]) * scale, opts, 4.0);
                    let fa_c = final_angle.cos();
                    let fa_s = final_angle.sin();
                    let to_world = |u: f32, v: f32| (cx + u * fa_c - v * fa_s, cy + u * fa_s + v * fa_c);
                    next = [
                        to_world(-rx, -ry),
                        to_world(rx, -ry),
                        to_world(rx, ry),
                        to_world(-rx, ry),
                    ];
                }
            }
            shape.geometry = ShapeGeometry::Rectangle { corners: next };
        }
        ShapeGeometry::Triangle { corners: orig } => {
            let cx = (orig[0].0 + orig[1].0 + orig[2].0) / 3.0;
            let cy = (orig[0].1 + orig[1].1 + orig[2].1) / 3.0;
            let ref_pt = if dist((cx, cy), shape.origin_drag_point) >= 6.0 {
                shape.origin_drag_point
            } else {
                orig[2]
            };
            let prev_r = dist((cx, cy), ref_pt).max(6.0);
            let new_r = dist((cx, cy), (drag_x, drag_y)).max(6.0);
            let scale = (new_r / prev_r).clamp(0.15, 8.0);
            let orig_edge_angle = (orig[1].1 - orig[0].1).atan2(orig[1].0 - orig[0].0);
            let raw_d_angle =
                (drag_y - cy).atan2(drag_x - cx) - (ref_pt.1 - cy).atan2(ref_pt.0 - cx);
            let target_angle = orig_edge_angle + raw_d_angle;
            let final_angle = if opts.snap_angles {
                snap_angle_45(target_angle, 7.0).0
            } else {
                target_angle
            };
            let eff_d_angle = final_angle - orig_edge_angle;
            let ca = eff_d_angle.cos();
            let sa = eff_d_angle.sin();
            let mut next = [(0.0, 0.0); 3];
            for (i, c) in orig.iter().enumerate() {
                let lx = (c.0 - cx) * scale;
                let ly = (c.1 - cy) * scale;
                next[i] = (cx + lx * ca - ly * sa, cy + lx * sa + ly * ca);
            }
            if has_grid(opts) {
                let snapped = [
                    snap_point_to_grid(next[0], opts),
                    snap_point_to_grid(next[1], opts),
                    snap_point_to_grid(next[2], opts),
                ];
                if triangle_area2(snapped) > 1.0 {
                    next = snapped;
                }
            }
            shape.geometry = ShapeGeometry::Triangle { corners: next };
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
    fn a_small_open_corner_is_not_a_closed_triangle() {
        let open = interp_path(&[(0., 0.), (14., 0.), (14., 14.)], 8);
        assert!(fit_shape(&open).is_none());
        let closed = interp_path(&[(0., 0.), (20., 0.), (20., 20.), (0., 0.)], 8);
        assert_eq!(fit_shape(&closed).unwrap().kind, NotatorShapeKind::Triangle);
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

    #[test]
    fn angle_and_grid_snapping_respect_tolerances_and_options() {
        // Line at +4 deg snaps cleanly to 0 deg when snap_angles = true.
        let near_horiz = interp_path(&[(22.0, 41.0), (161.0, 50.0)], 20);
        let snapped = fit_shape_with_options(
            &near_horiz,
            ShapeSnapOptions {
                snap_angles: true,
                snap_to_grid: true,
                grid_spacing_pt: 20.0,
            },
        )
        .unwrap();
        match snapped.geometry {
            ShapeGeometry::Line { start, end } => {
                assert!((start.0 - 20.0).abs() < 1e-3);
                assert!((start.1 - 40.0).abs() < 1e-3);
                assert!((end.0 - 160.0).abs() < 1e-3);
                assert!((end.1 - 40.0).abs() < 1e-3);
            }
            other => panic!("expected Line, got {other:?}"),
        }

        // Same line with snap_angles = false, snap_to_grid = false preserves slant.
        let free = fit_shape_with_options(
            &near_horiz,
            ShapeSnapOptions {
                snap_angles: false,
                snap_to_grid: false,
                grid_spacing_pt: 0.0,
            },
        )
        .unwrap();
        match free.geometry {
            ShapeGeometry::Line { start, end } => {
                assert!((end.1 - start.1 - 9.0).abs() < 1e-3);
            }
            other => panic!("expected Line, got {other:?}"),
        }

        // Line at ~43 deg snaps cleanly to 45 deg.
        let near_45 = interp_path(&[(20.0, 20.0), (120.0, 113.0)], 20);
        let snapped_45 = fit_shape_with_options(
            &near_45,
            ShapeSnapOptions {
                snap_angles: true,
                snap_to_grid: false,
                grid_spacing_pt: 0.0,
            },
        )
        .unwrap();
        match snapped_45.geometry {
            ShapeGeometry::Line { start, end } => {
                let dx = end.0 - start.0;
                let dy = end.1 - start.1;
                assert!((dx - dy).abs() < 1e-2, "expected 45 deg snap: dx={dx}, dy={dy}");
            }
            other => panic!("expected Line, got {other:?}"),
        }

        // Ellipse rotated by 42 deg snaps principal angle to 45 deg when snap_angles = true.
        let theta0 = 42.0_f32.to_radians();
        let ellipse_xy: Vec<(f32, f32)> = (0..=48)
            .map(|i| {
                let a = (i as f32 / 48.0) * TAU;
                let lx = 80.0 * a.cos();
                let ly = 32.0 * a.sin();
                (
                    102.0 + lx * theta0.cos() - ly * theta0.sin(),
                    101.0 + lx * theta0.sin() + ly * theta0.cos(),
                )
            })
            .collect();
        let snapped_ell = fit_shape_with_options(
            &pts_from_xy(&ellipse_xy),
            ShapeSnapOptions {
                snap_angles: true,
                snap_to_grid: true,
                grid_spacing_pt: 20.0,
            },
        )
        .unwrap();
        match snapped_ell.geometry {
            ShapeGeometry::Ellipse {
                cx,
                cy,
                rx,
                ry,
                angle,
            } => {
                assert!((cx - 100.0).abs() < 1e-3);
                assert!((cy - 100.0).abs() < 1e-3);
                assert!((rx - 80.0).abs() < 1e-3);
                assert!((ry - 32.0).abs() < 1e-2); // 32 is 8pt from 40 (0.4 * 20 > 0.38 * 20) -> NOT grid-snapped!
                assert!((angle - FRAC_PI_4).abs() < 1e-3);
            }
            other => panic!("expected Ellipse, got {other:?}"),
        }
    }

    #[test]
    fn live_post_snap_drag_supports_all_six_shapes_with_options() {
        let opts = ShapeSnapOptions {
            snap_angles: true,
            snap_to_grid: true,
            grid_spacing_pt: 20.0,
        };

        // 1. Line drag -> snaps angle to 90 deg and endpoint to grid
        let line = interp_path(&[(20.0, 20.0), (100.0, 20.0)], 12);
        let mut s_line = fit_shape_with_options(&line, opts).unwrap();
        adjust_snapped_shape(&mut s_line, 24.0, 142.0);
        match s_line.geometry {
            ShapeGeometry::Line { start, end } => {
                assert!((start.0 - 20.0).abs() < 1e-3);
                assert!((end.0 - 20.0).abs() < 1e-3);
                assert!((end.1 - 140.0).abs() < 1e-3);
            }
            other => panic!("expected Line, got {other:?}"),
        }

        // 2. Arrow drag -> snaps angle to 0 deg and endpoint to grid
        let arrow = interp_path(
            &[(20.0, 60.0), (140.0, 60.0), (120.0, 46.0), (140.0, 60.0), (120.0, 74.0)],
            10,
        );
        let mut s_arrow = fit_shape_with_options(&arrow, opts).unwrap();
        adjust_snapped_shape(&mut s_arrow, 203.0, 65.0);
        match s_arrow.geometry {
            ShapeGeometry::Arrow { start, end } => {
                assert!((start.1 - 60.0).abs() < 1e-3);
                assert!((end.0 - 200.0).abs() < 1e-3);
                assert!((end.1 - 60.0).abs() < 1e-3);
            }
            other => panic!("expected Arrow, got {other:?}"),
        }

        // 3. Circle radius drag -> snaps radius to grid
        let circle_xy: Vec<(f32, f32)> = (0..=48)
            .map(|i| {
                let a = (i as f32 / 48.0) * TAU;
                (100.0 + 40.0 * a.cos(), 100.0 + 40.0 * a.sin())
            })
            .collect();
        let mut s_circle = fit_shape_with_options(&pts_from_xy(&circle_xy), opts).unwrap();
        adjust_snapped_shape(&mut s_circle, 182.0, 100.0);
        match s_circle.geometry {
            ShapeGeometry::Circle { cx, cy, radius } => {
                assert!((cx - 100.0).abs() < 1e-3);
                assert!((cy - 100.0).abs() < 1e-3);
                assert!((radius - 80.0).abs() < 1e-3);
            }
            other => panic!("expected Circle, got {other:?}"),
        }

        // 4. Ellipse radius + angle drag -> snaps angle to 45 deg and rx to grid
        let ellipse_xy: Vec<(f32, f32)> = (0..=48)
            .map(|i| {
                let a = (i as f32 / 48.0) * TAU;
                (100.0 + 60.0 * a.cos(), 100.0 + 30.0 * a.sin())
            })
            .collect();
        let mut s_ell = fit_shape_with_options(&pts_from_xy(&ellipse_xy), opts).unwrap();
        adjust_snapped_shape(&mut s_ell, 171.0, 169.0); // dist ~99 -> snaps to 100, angle ~44.2 -> 45 deg
        match s_ell.geometry {
            ShapeGeometry::Ellipse { rx, angle, .. } => {
                assert!((rx - 100.0).abs() < 1e-3);
                assert!((angle - FRAC_PI_4).abs() < 1e-3);
            }
            other => panic!("expected Ellipse, got {other:?}"),
        }

        // 5. Rectangle uniform scale/rotate drag around centroid (zero drift on repeated calls)
        let rect = interp_path(
            &[(40.0, 40.0), (160.0, 40.0), (160.0, 120.0), (40.0, 120.0), (40.0, 40.0)],
            12,
        );
        let mut s_rect = fit_shape_with_options(&rect, opts).unwrap();
        // Drag radially outward 2x from centroid (100, 80) through start corner (40, 40) -> (-20, 0)
        adjust_snapped_shape(&mut s_rect, 100.0 - 120.0, 80.0 - 80.0);
        let first_corners = match s_rect.geometry {
            ShapeGeometry::Rectangle { corners } => corners,
            other => panic!("expected Rectangle, got {other:?}"),
        };
        // Repeating the same drag must be bit-identical (zero incremental drift).
        adjust_snapped_shape(&mut s_rect, 100.0 - 120.0, 80.0 - 80.0);
        let second_corners = match s_rect.geometry {
            ShapeGeometry::Rectangle { corners } => corners,
            other => panic!("expected Rectangle, got {other:?}"),
        };
        assert_eq!(first_corners, second_corners);
        assert!(dist(first_corners[0], first_corners[1]) > 200.0);

        // 6. Triangle uniform scale/rotate drag around centroid
        let tri = interp_path(
            &[(100.0, 20.0), (180.0, 140.0), (20.0, 140.0), (100.0, 20.0)],
            12,
        );
        let mut s_tri = fit_shape_with_options(&tri, opts).unwrap();
        let orig_tri_side = match s_tri.geometry {
            ShapeGeometry::Triangle { corners } => dist(corners[0], corners[1]),
            other => panic!("expected Triangle, got {other:?}"),
        };
        // Drag farther out along centroid -> (100, 20) ray -> scales up cleanly
        adjust_snapped_shape(&mut s_tri, 100.0, -60.0);
        let new_tri_side = match s_tri.geometry {
            ShapeGeometry::Triangle { corners } => dist(corners[0], corners[1]),
            other => panic!("expected Triangle, got {other:?}"),
        };
        assert!(new_tri_side > orig_tri_side * 1.5);
    }
}
