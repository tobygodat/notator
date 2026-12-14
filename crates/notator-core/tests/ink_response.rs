//! Measure the live mesh before UIKit prediction. Work in screen points, so zoom
//! and the sampling cadence cannot hide a delay or exaggerate a small wobble.
use NotatorToolKind::{FountainPen, Pencil};
use notator_core::{document::NotatorEngine, types::*};

fn tip(mesh: &[NotatorInkVertex], tool: NotatorToolKind) -> (f32, f32, f32) {
    if tool == Pencil {
        let end = &mesh[mesh.len() - 6..];
        let (a, b, c) = (end[0], end[1], end[2]);
        // Reconstruct the center at the far end of the elliptical graphite sweep.
        let t = (a.edge_dist - 1.) / (c.u - b.u);
        (
            (a.x + c.x) * 0.5 + t * (c.x - b.x),
            (a.y + c.y) * 0.5 + t * (c.y - b.y),
            a.a,
        )
    } else {
        let a = mesh[mesh.len() - 3];
        let b = mesh[mesh.len() - 1];
        if a.u == 0. && a.v == 0. {
            // A tap is a disc fan with its own center vertex.
            return (a.x, a.y, a.edge_dist);
        }
        ((a.x + b.x) * 0.5, (a.y + b.y) * 0.5, b.edge_dist)
    }
}

fn motion(kind: usize, t: f32) -> (f32, f32) {
    match kind {
        0 => (220. * t, 0.),
        1 => (610. * t.min(0.42), 0.),
        2 => (96. * t + 6. * (34. * t).sin(), 12. * (34. * t).cos()),
        3 => (154. * t, 16. * (t * 13. - (t * 13.).round()).abs()),
        4 => (32. * t, 0.),
        5 => (0., 0.),
        _ => unreachable!(),
    }
}

#[test]
fn ink_response() {
    let mut sim = NotatorEngine::new(":memory:").unwrap();
    let nb = sim
        .create_notebook(
            "Response",
            None,
            NotatorPaperSurface::WarmAlabaster,
            NotatorPaperTemplate::Blank,
        )
        .unwrap();
    assert!(sim.open_page(&nb.first_page_id).unwrap());
    let mut score = 0.;
    let mut cases = 0;
    let mut measured = 0;
    for tool in [FountainPen, Pencil] {
        let pencil = tool == Pencil;
        sim.set_brush(NotatorBrushConfig {
            tool,
            smoothing: if pencil { 0.16 } else { 0.30 },
            width_pt: if pencil { 3.4 } else { 2.268 },
            pressure_sensitivity: if pencil { 0.55 } else { 0.72 },
            tilt_sensitivity: if pencil { 1. } else { 0.55 },
            scribble_to_erase_enabled: 0,
            ..Default::default()
        });
        let mut error = [0f64; 6];
        let mut cross = [0f64; 6];
        let mut tone = 0.;
        let mut ripple = 0.;
        for zoom in [1., 3.5] {
            for rate in [120, 240] {
                for kind in 0..6 {
                    let mut levels = vec![];
                    let n = rate / 2;
                    for i in 0..=n {
                        let t = i as f32 / rate as f32;
                        let (x, y) = motion(kind, t);
                        let phase = (kind + rate) as f32;
                        let noise = |offset: f32| {
                            0.15 * (59. * t + phase + offset).sin()
                                + 0.08 * (313. * t + offset).cos()
                                + 0.07 * (561. * t + phase + offset).sin()
                        };
                        let sample = NotatorInputSample {
                            x: 80. + (x + noise(0.) * (t * 36.).min(1.)) / zoom,
                            y: 80. + (y + noise(1.3) * (t * 36.).min(1.)) / zoom,
                            timestamp: 2. + t as f64,
                            force: (if (n / 3..2 * n / 3).contains(&i) {
                                0.84
                            } else {
                                0.19
                            }) + 0.025 * (415. * t).sin(),
                            altitude: if kind == 3 { 0.43 } else { 1.12 },
                            ..Default::default()
                        };
                        if i == 0 {
                            sim.stroke_begin_at_zoom(sample, zoom);
                            continue;
                        }
                        sim.stroke_append(&[sample]);
                        let (tx, ty, load) = tip(sim.active_vertices(), tool);
                        let dx = (tx - 80.) * zoom - x;
                        let dy = (ty - 80.) * zoom - y;
                        let weight = 1. / (4. * n as f64);
                        error[kind] += weight * f64::from(dx * dx + dy * dy);
                        cross[kind] += weight * f64::from(dy * dy);
                        levels.push(load);
                        measured += 1;
                    }
                    if kind == 0 {
                        // Compare a pressure change with the settled tone or nib width
                        // of this very brush. Guard its dynamic range and plateau noise.
                        let mean = |end: usize| levels[end - 6..end].iter().sum::<f32>() / 6.;
                        let lo = mean(n / 3 - 1);
                        let hi = mean(2 * n / 3 - 1);
                        assert!(hi - lo > 0.22, "{tool:?} lost pressure variation");
                        for i in [n / 3, 2 * n / 3] {
                            let goal = if i == n / 3 { hi } else { lo };
                            for j in 0..n / 3 {
                                let diff = (levels[i + j - 1] - goal) / (hi - lo);
                                tone += f64::from(diff * diff) / (8. * (n / 3) as f64);
                                if j >= n / 3 - 5 {
                                    ripple += f64::from(diff * diff) / 40.;
                                }
                            }
                        }
                    }
                    sim.stroke_cancel();
                    cases += 1;
                }
            }
        }
        let rms = error.map(f64::sqrt);
        let jitter = cross.map(f64::sqrt);
        println!(
            "{tool:?} tracking (regular, sprint, loops, turns, slow, still) {rms:.4?} cross {jitter:.4?} load {:.4} ripple {:.4}",
            tone.sqrt(),
            ripple.sqrt()
        );
        assert!(jitter[4] < 0.102 && rms[5] < 0.08 && jitter[0] < 0.118 && jitter[1] < 0.12);
        assert!(rms[4] < 0.52 && ripple.sqrt() < 0.014);
        assert!(
            rms[..4]
                .iter()
                .all(|&e| e < if pencil { 0.75 } else { 0.55 })
        );
        // Equal weight for the four movement families. Scale load error by the
        // width of a typical stroke so a missed pressure change matters too.
        score += rms[..4].iter().sum::<f64>() + 2.27 * tone.sqrt();
    }
    assert_eq!((cases, measured), (48, 4320));
    println!("completed {cases} traces, {measured} mesh samples");
    println!("response_score={score:.6}");
}
