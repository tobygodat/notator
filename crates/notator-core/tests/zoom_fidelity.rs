use notator_core::{document::NotatorEngine, types::*};
use serde_json::Value;

type XY = (f32, f32);
const RADICAL: &[XY] = &[(0., 19.), (5., 16.), (12., 30.), (23., 2.), (72., 2.)];
const SCRIPT_W: &[XY] = &[
    (0., 0.),
    (4., 13.),
    (8., 4.),
    (12., 13.),
    (16., 0.),
    (24., 3.),
];

// Write the same screen-space trace at 240 Hz, including coalesced updates.
// Read back the actual centerline passed to vector export in screen points.
fn replay(path: &[XY], step: f32, zoom: f32, smoothing: f32) -> Vec<XY> {
    let mut sim = NotatorEngine::new(":memory:").unwrap();
    let nb = sim
        .create_notebook(
            "Geometry",
            None,
            NotatorPaperSurface::WarmAlabaster,
            NotatorPaperTemplate::Blank,
        )
        .unwrap();
    assert!(sim.open_page(&nb.first_page_id).unwrap());
    sim.set_brush(NotatorBrushConfig {
        width_pt: 2.268,
        smoothing,
        ..Default::default()
    });
    let mut trace = vec![path[0]];
    for p in path.windows(2) {
        let (dx, dy) = (p[1].0 - p[0].0, p[1].1 - p[0].1);
        let n = (dx.hypot(dy) / step).round() as usize;
        for i in 1..=n {
            let t = i as f32 / n as f32;
            trace.push((p[0].0 + dx * t, p[0].1 + dy * t));
        }
    }
    let samples: Vec<_> = trace
        .iter()
        .enumerate()
        .map(|(i, &(x, y))| NotatorInputSample {
            x: 100. + x / zoom,
            y: 100. + y / zoom,
            timestamp: 1. + i as f64 / 240.,
            ..Default::default()
        })
        .collect();
    sim.stroke_begin_at_zoom(samples[0], zoom);
    for batch in samples[1..].chunks(2) {
        sim.stroke_append(batch);
    }
    assert_eq!(sim.stroke_end().committed_changed, 1);
    let data = sim.export_page_strokes_json(&nb.first_page_id).unwrap();
    let page: Value = serde_json::from_str(&data).unwrap();
    let strokes = page["strokes"].as_array().unwrap();
    assert_eq!(strokes.len(), 1);
    strokes[0]["points"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| {
            let coord = |k: &str| (p[k].as_f64().unwrap() as f32 - 100.) * zoom;
            (coord("x"), coord("y"))
        })
        .collect()
}

fn gap(line: &[XY], (x, y): XY) -> f32 {
    line.windows(2)
        .map(|w| {
            let (a, b) = w[0];
            let (dx, dy) = (w[1].0 - a, w[1].1 - b);
            let t = (((x - a) * dx + (y - b) * dy) / (dx * dx + dy * dy).max(f32::EPSILON))
                .clamp(0., 1.);
            (x - a - dx * t).hypot(y - b - dy * t)
        })
        .reduce(f32::min)
        .unwrap()
}

#[test]
fn radical_corner_stays_under_the_nib_across_zoom() {
    for step in [1., 0.5, 2.] {
        let ref_gap = gap(&replay(RADICAL, step, 1., 0.3), RADICAL[2]);
        for zoom in [2.6, 4., 4.5] {
            let miss = gap(&replay(RADICAL, step, zoom, 0.3), RADICAL[2]);
            println!("step {step} zoom {zoom} reference {ref_gap:.3} gap {miss:.3}");
            assert!(miss <= ref_gap + 0.20 && miss < 1.15);
        }
    }
}

#[test]
fn raw_mode_preserves_slow_pen_corners() {
    for zoom in [1., 2.6, 4., 4.5] {
        let miss = gap(&replay(RADICAL, 0.5, zoom, 0.), RADICAL[2]);
        assert!(miss < 0.01, "{zoom}x lost a captured corner by {miss}");
    }
}

#[test]
fn tiny_w_keeps_both_turns_and_middle_peak() {
    let base = replay(SCRIPT_W, 0.8, 1., 0.35);
    for zoom in [2.6, 4.] {
        let enlarged = replay(SCRIPT_W, 0.8, zoom, 0.35);
        for corner in &SCRIPT_W[1..4] {
            let difference = (gap(&enlarged, *corner) - gap(&base, *corner)).abs();
            assert!(difference < 0.2, "{zoom}x moved {corner:?} by {difference}");
        }
    }
}
