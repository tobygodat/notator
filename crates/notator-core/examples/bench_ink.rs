//! Deterministic Release microbenchmark for `notator-core` matching the `#44` audit workload:
//! - 200-stroke dense page (180 FountainPen + 20 Highlighter, 12,000 committed points)
//! - Active strokes of N = 50, 200, 600, 1500 samples (2-sample 240Hz batches)
//! - `stroke_append` (scribble ON/OFF), batched 2x `update_estimated_samples`, 1x `est_patch`,
//!   `stroke_set_predicted`, `query_rect_vertices` (1-tile & 4-tile), `page_thumbnail_vertices`,
//!   `stroke_end` (N=200), and real SQLite WAL `save_active_page`.
//!
//! Run in release mode:
//!   cargo run --release --example bench_ink

use std::hint::black_box;
use std::time::Instant;

use notator_core::document::NotatorEngine;
use notator_core::types::{
    NotatorBrushConfig, NotatorInkVertex, NotatorInputSample, NotatorPaperSurface,
    NotatorPaperTemplate, NotatorRect, NotatorRenderPass, NotatorToolKind,
};

const WARMUP_RUNS: usize = 1;
const MEASURED_RUNS: usize = 7;
const ACTIVE_LENGTHS: [usize; 4] = [50, 200, 600, 1500];

fn make_stroke_samples(
    seed: usize,
    count: usize,
    origin: (f32, f32),
    step_x: f32,
    amp_y: f32,
    t0: f64,
    est_base: u64,
) -> Vec<NotatorInputSample> {
    let (origin_x, origin_y) = origin;
    let phase = (seed as f32) * 0.73;
    // Continuous cursive trajectory that advances smoothly across an unbounded canvas
    // (no artificial clamping wall that turns long N=600/1500 strokes into vertical scribbles).
    (0..count)
        .map(|i| {
            let t = i as f32;
            let x = origin_x + t * step_x + (t * 0.17 + phase).sin() * 2.2;
            let y = origin_y + (t * 0.23 + phase).cos() * amp_y + (t * 0.06).sin() * 3.5;
            let force = (0.35 + 0.50 * (t * 0.11 + phase).sin().abs()).clamp(0.12, 1.0);
            let altitude = (0.78 + 0.22 * (t * 0.05 + phase).cos()).clamp(0.25, 1.5);
            let az = 0.4 + 0.25 * (t * 0.03 + phase).sin();
            NotatorInputSample {
                x,
                y,
                timestamp: t0 + (i as f64) / 240.0,
                force,
                altitude,
                azimuth_x: az.cos(),
                azimuth_y: az.sin(),
                roll_angle: 0.18 * (t * 0.04 + phase).sin(),
                estimation_id: est_base + i as u64,
                is_predicted: 0,
                _pad: [0; 7],
            }
        })
        .collect()
}

fn populate_dense_page(engine: &mut NotatorEngine) -> (String, u64) {
    let nb = engine
        .create_notebook(
            "Bench Dense Page",
            None,
            NotatorPaperSurface::WarmAlabaster,
            NotatorPaperTemplate::Dotted5mm,
        )
        .expect("create notebook");
    engine.open_page(&nb.first_page_id).expect("open page");

    let mut checksum = 0u64;
    // 200 strokes * 60 points = 12,000 committed points (180 FountainPen + 20 Highlighter).
    for s in 0..200usize {
        let is_hl = s % 10 == 9;
        let brush = if is_hl {
            NotatorBrushConfig {
                tool: NotatorToolKind::Highlighter,
                width_pt: 14.0,
                color_r: 0.96,
                color_g: 0.84,
                color_b: 0.35,
                color_a: 0.32,
                smoothing: 0.30,
                pressure_sensitivity: 0.2,
                tilt_sensitivity: 0.5,
                scribble_to_erase_enabled: 0,
                hold_to_snap_enabled: 0,
                eraser_highlighter_only: 0,
                _pad: 0,
            }
        } else {
            NotatorBrushConfig {
                tool: NotatorToolKind::FountainPen,
                width_pt: 2.4,
                color_r: 0.10,
                color_g: 0.10,
                color_b: 0.10,
                color_a: 1.0,
                smoothing: 0.30,
                pressure_sensitivity: 0.85,
                tilt_sensitivity: 0.65,
                scribble_to_erase_enabled: 0,
                hold_to_snap_enabled: 0,
                eraser_highlighter_only: 0,
                _pad: 0,
            }
        };
        engine.set_brush(brush);

        let col = (s % 4) as f32;
        let row = (s / 4) as f32;
        let ox = 24.0 + col * 135.0;
        let oy = 24.0 + (row % 25.0) * 29.0 + if row >= 25.0 { 14.0 } else { 0.0 };
        let pts = make_stroke_samples(s, 60, (ox, oy), 1.55, 5.5, (s as f64) * 0.5, (s as u64 + 1) * 1000);
        engine.stroke_begin(pts[0]);
        for chunk in pts[1..].chunks(2) {
            let r = engine.stroke_append(chunk);
            checksum = checksum.wrapping_add(r.active_vertex_count as u64);
        }
        let end = engine.stroke_end();
        checksum = checksum.wrapping_add(end.committed_changed as u64);
    }
    engine.save_active_page().expect("initial save");
    (nb.first_page_id, checksum)
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn median_and_range(values: &[f64]) -> (f64, f64, f64) {
    let mut s = values.to_vec();
    s.sort_by(|a, b| a.total_cmp(b));
    (s[s.len() / 2], s[0], s[s.len() - 1])
}

#[derive(Default, Clone)]
struct ActiveMetrics {
    active_verts: usize,
    append_on_p50: f64,
    append_on_p95: f64,
    append_on_p99: f64,
    append_off_p50: f64,
    est_1x_p50: f64,
    est_2x_p50: f64,
}

#[derive(Default, Clone)]
struct RunResult {
    active: [ActiveMetrics; 4],
    predicted_p50: f64,
    tile_1_us: f64,
    tile_1_verts: usize,
    tile_4_us: f64,
    tile_4_verts: usize,
    thumb_us: f64,
    thumb_cold_us: f64,
    thumb_verts: usize,
    thumb_cold_verts: usize,
    stroke_end_us: f64,
    save_page_us: f64,
    encoded_bytes: u64,
    checksum: u64,
    errors: usize,
}

fn run_once(db_path: &str) -> RunResult {
    let _ = std::fs::remove_file(db_path);
    let _ = std::fs::remove_file(format!("{db_path}-wal"));
    let _ = std::fs::remove_file(format!("{db_path}-shm"));

    let mut engine = NotatorEngine::new(db_path).expect("open engine");
    let (page_id, mut checksum) = populate_dense_page(&mut engine);
    let mut errors = 0usize;
    let mut res = RunResult::default();

    // 1. Active stroke benchmarks at N = 50, 200, 600, 1500
    let mut predicted_times = Vec::with_capacity(64);
    for (idx, &n) in ACTIVE_LENGTHS.iter().enumerate() {
        let samples = make_stroke_samples(
            900 + idx,
            n,
            (30.0, 180.0 + (idx as f32) * 40.0),
            2.95,
            14.0,
            1000.0 + (idx as f64) * 20.0,
            5_000_000 + (idx as u64) * 10_000,
        );

        // 1a. stroke_append with scribble=ON + active estimation patches + predicted tail
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            smoothing: 0.30,
            pressure_sensitivity: 0.85,
            tilt_sensitivity: 0.65,
            scribble_to_erase_enabled: 1,
            hold_to_snap_enabled: 1,
            ..Default::default()
        });
        engine.stroke_begin(samples[0]);

        let mut on_times = Vec::with_capacity(n / 2);
        for chunk in samples[1..].chunks(2) {
            let t0 = Instant::now();
            let r = engine.stroke_append(black_box(chunk));
            let us = t0.elapsed().as_secs_f64() * 1e6;
            on_times.push(us);
            checksum = checksum.wrapping_add(black_box(r.active_vertex_count as u64));
        }
        let active_verts = engine.active_vertices().len();
        res.active[idx].active_verts = active_verts;
        if active_verts == 0 || !active_verts.is_multiple_of(3) {
            errors += 1;
        }
        checksum = checksum.wrapping_add(active_verts as u64);

        // Measure 1x and batched 2x estimation patches on the active stroke's tail (32 iterations).
        let mut est1_times = Vec::with_capacity(32);
        let mut est2_times = Vec::with_capacity(32);
        let id_a = samples[n - 6].estimation_id;
        let id_b = samples[n - 4].estimation_id;
        for iter in 0..32u32 {
            let f1 = 0.55 + ((iter % 5) as f32) * 0.08;
            let f2 = 0.60 + (((iter + 2) % 5) as f32) * 0.08;
            let p1 = NotatorInputSample {
                force: f1,
                altitude: 0.72,
                estimation_id: id_a,
                ..Default::default()
            };
            let p2 = NotatorInputSample {
                force: f2,
                altitude: 0.68,
                estimation_id: id_b,
                ..Default::default()
            };

            let t1 = Instant::now();
            let r1 = engine.update_estimated_samples(black_box(&[p1]));
            est1_times.push(t1.elapsed().as_secs_f64() * 1e6);
            if r1.active_changed != 1 || r1.committed_changed != 0 {
                errors += 1;
            }
            checksum = checksum.wrapping_add(r1.active_changed as u64);

            let t2 = Instant::now();
            let r2 = engine.update_estimated_samples(black_box(&[p1, p2]));
            est2_times.push(t2.elapsed().as_secs_f64() * 1e6);
            if r2.active_changed != 1 || r2.committed_changed != 0 {
                errors += 1;
            }
            checksum = checksum.wrapping_add(r2.active_changed as u64);
        }

        // Measure stroke_set_predicted (2 tail samples) on N=200
        if n == 200 {
            let last = *samples.last().unwrap();
            let pred = [
                NotatorInputSample {
                    x: last.x + 3.0,
                    y: last.y + 0.5,
                    timestamp: last.timestamp + 1.0 / 240.0,
                    force: last.force,
                    altitude: last.altitude,
                    azimuth_x: last.azimuth_x,
                    azimuth_y: last.azimuth_y,
                    roll_angle: last.roll_angle,
                    is_predicted: 1,
                    ..Default::default()
                },
                NotatorInputSample {
                    x: last.x + 6.0,
                    y: last.y + 1.0,
                    timestamp: last.timestamp + 2.0 / 240.0,
                    force: last.force,
                    altitude: last.altitude,
                    azimuth_x: last.azimuth_x,
                    azimuth_y: last.azimuth_y,
                    roll_angle: last.roll_angle,
                    is_predicted: 1,
                    ..Default::default()
                },
            ];
            for _ in 0..32 {
                let tp = Instant::now();
                let rp = engine.stroke_set_predicted(black_box(&pred));
                predicted_times.push(tp.elapsed().as_secs_f64() * 1e6);
                if rp.predicted_vertex_count == 0 {
                    errors += 1;
                }
                checksum = checksum.wrapping_add(black_box(rp.predicted_vertex_count as u64));
            }
        }

        engine.stroke_cancel();

        // 1b. stroke_append with scribble=OFF
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            smoothing: 0.30,
            pressure_sensitivity: 0.85,
            tilt_sensitivity: 0.65,
            scribble_to_erase_enabled: 0,
            hold_to_snap_enabled: 1,
            ..Default::default()
        });
        engine.stroke_begin(samples[0]);
        let mut off_times = Vec::with_capacity(n / 2);
        for chunk in samples[1..].chunks(2) {
            let t0 = Instant::now();
            let r = engine.stroke_append(black_box(chunk));
            off_times.push(t0.elapsed().as_secs_f64() * 1e6);
            checksum = checksum.wrapping_add(black_box(r.active_vertex_count as u64));
        }

        // Measure stroke_end on N=200
        if n == 200 {
            let te = Instant::now();
            let end_res = engine.stroke_end();
            res.stroke_end_us = te.elapsed().as_secs_f64() * 1e6;
            if end_res.committed_changed != 1 {
                errors += 1;
            }
            checksum = checksum.wrapping_add(end_res.committed_changed as u64);

            // Measure real SQLite WAL save_active_page
            let ts = Instant::now();
            let ok = engine.save_active_page().unwrap_or(false);
            res.save_page_us = ts.elapsed().as_secs_f64() * 1e6;
            if !ok {
                errors += 1;
            }
            res.encoded_bytes = engine.page_encoded_byte_size();
            engine.undo();
        } else {
            engine.stroke_cancel();
        }

        on_times.sort_by(|a, b| a.total_cmp(b));
        off_times.sort_by(|a, b| a.total_cmp(b));
        est1_times.sort_by(|a, b| a.total_cmp(b));
        est2_times.sort_by(|a, b| a.total_cmp(b));

        res.active[idx].append_on_p50 = percentile(&on_times, 0.50);
        res.active[idx].append_on_p95 = percentile(&on_times, 0.95);
        res.active[idx].append_on_p99 = percentile(&on_times, 0.99);
        res.active[idx].append_off_p50 = percentile(&off_times, 0.50);
        res.active[idx].est_1x_p50 = percentile(&est1_times, 0.50);
        res.active[idx].est_2x_p50 = percentile(&est2_times, 0.50);
    }

    predicted_times.sort_by(|a, b| a.total_cmp(b));
    res.predicted_p50 = percentile(&predicted_times, 0.50);

    // 2. query_rect_vertices: warm scratch buffer (production steady state), then measure 1-tile & 4-tile.
    let tile_rects = [
        NotatorRect::new(0.0, 0.0, 512.0, 512.0),
        NotatorRect::new(100.0, 0.0, 612.0, 512.0),
        NotatorRect::new(0.0, 280.0, 512.0, 792.0),
        NotatorRect::new(100.0, 280.0, 612.0, 792.0),
    ];

    // Warm `query_scratch_vertices` once (as in production after frame 1).
    let _ = black_box(engine.query_rect_vertices(tile_rects[0], NotatorRenderPass::All).len());

    let mut q1_times = Vec::with_capacity(16);
    let mut v1 = 0usize;
    for _ in 0..16 {
        let t_q1 = Instant::now();
        let hl1 = engine
            .query_rect_vertices(black_box(tile_rects[0]), NotatorRenderPass::Highlighter)
            .len();
        let ink1 = engine
            .query_rect_vertices(black_box(tile_rects[0]), NotatorRenderPass::Ink)
            .len();
        q1_times.push(t_q1.elapsed().as_secs_f64() * 1e6);
        v1 = hl1 + ink1;
        checksum = checksum.wrapping_add(black_box(v1 as u64));
    }
    q1_times.sort_by(|a, b| a.total_cmp(b));
    res.tile_1_us = percentile(&q1_times, 0.50);
    res.tile_1_verts = v1;

    let mut q4_times = Vec::with_capacity(8);
    let mut v4 = 0usize;
    for _ in 0..8 {
        let t_q4 = Instant::now();
        let mut sum = 0usize;
        for &rect in &tile_rects {
            sum += engine
                .query_rect_vertices(black_box(rect), NotatorRenderPass::Highlighter)
                .len();
            sum += engine
                .query_rect_vertices(black_box(rect), NotatorRenderPass::Ink)
                .len();
        }
        q4_times.push(t_q4.elapsed().as_secs_f64() * 1e6);
        v4 = sum;
        checksum = checksum.wrapping_add(black_box(v4 as u64));
    }
    q4_times.sort_by(|a, b| a.total_cmp(b));
    res.tile_4_us = percentile(&q4_times, 0.50);
    res.tile_4_verts = v4;

    // 3a. page_thumbnail_vertices (open page, warm scratch buffer)
    let _ = black_box(engine.page_thumbnail_vertices(&page_id, NotatorRenderPass::All).len());
    let mut th_times = Vec::with_capacity(8);
    let mut thumb_len = 0usize;
    for _ in 0..8 {
        let t_thumb = Instant::now();
        thumb_len = engine
            .page_thumbnail_vertices(black_box(&page_id), NotatorRenderPass::All)
            .len();
        th_times.push(t_thumb.elapsed().as_secs_f64() * 1e6);
        checksum = checksum.wrapping_add(black_box(thumb_len as u64));
    }
    th_times.sort_by(|a, b| a.total_cmp(b));
    res.thumb_us = percentile(&th_times, 0.50);
    res.thumb_verts = thumb_len;

    // 3b. page_thumbnail_vertices (closed page: SQLite load + LZ4 decode + adaptive tessellate)
    let nb2 = engine
        .create_notebook(
            "Empty",
            None,
            NotatorPaperSurface::WarmAlabaster,
            NotatorPaperTemplate::Blank,
        )
        .expect("create empty nb");
    engine.open_page(&nb2.first_page_id).expect("switch page");
    let t_cold = Instant::now();
    let cold_len = engine
        .page_thumbnail_vertices(black_box(&page_id), NotatorRenderPass::All)
        .len();
    res.thumb_cold_us = t_cold.elapsed().as_secs_f64() * 1e6;
    res.thumb_cold_verts = cold_len;
    if cold_len == 0 || !cold_len.is_multiple_of(3) || cold_len.abs_diff(thumb_len) > thumb_len / 20
    {
        errors += 1;
    }
    checksum = checksum.wrapping_add(black_box(cold_len as u64));

    drop(engine);
    let _ = std::fs::remove_file(db_path);
    let _ = std::fs::remove_file(format!("{db_path}-wal"));
    let _ = std::fs::remove_file(format!("{db_path}-shm"));

    res.checksum = checksum;
    res.errors = errors;
    res
}

fn main() {
    let v_bytes = std::mem::size_of::<NotatorInkVertex>();
    let db_path = format!("/tmp/notator_bench_ink_{}.sqlite", std::process::id());

    for _ in 0..WARMUP_RUNS {
        let _ = black_box(run_once(&db_path));
    }

    let mut runs = Vec::with_capacity(MEASURED_RUNS);
    for _ in 0..MEASURED_RUNS {
        runs.push(run_once(&db_path));
    }

    let total_errors: usize = runs.iter().map(|r| r.errors).sum();
    let first_checksum = runs[0].checksum;
    let checksum_consistent = runs.iter().all(|r| r.checksum == first_checksum);

    println!("Notator Core Release Microbenchmark ({MEASURED_RUNS} runs + {WARMUP_RUNS} warmup)");
    println!(
        "Vertex stride: {v_bytes} B | Errors: {total_errors} | Checksum: {first_checksum} (consistent={checksum_consistent})"
    );
    println!();
    println!(
        "| {:>6} | {:>7} | {:>8} | {:>22} | {:>20} | {:>20} | {:>16} | {:>10} | {:>20} |",
        "Active",
        "Verts",
        "VB",
        "append ON p50 [range]",
        "p95 [range]",
        "p99 [range]",
        "append OFF p50",
        "est 1x p50",
        "est 2x batch [range]"
    );
    println!(
        "|{:-<8}|{:-<9}|{:-<10}|{:-<24}|{:-<22}|{:-<22}|{:-<18}|{:-<12}|{:-<22}|",
        "", "", "", "", "", "", "", "", ""
    );

    for (idx, &n) in ACTIVE_LENGTHS.iter().enumerate() {
        let verts = runs[0].active[idx].active_verts;
        let bytes = verts * v_bytes;
        let vb_str = if bytes >= 1024 * 1024 {
            format!("{:.2} MB", bytes as f64 / (1024.0 * 1024.0))
        } else {
            format!("{:.1} KB", bytes as f64 / 1024.0)
        };

        let on_p50: Vec<f64> = runs.iter().map(|r| r.active[idx].append_on_p50).collect();
        let on_p95: Vec<f64> = runs.iter().map(|r| r.active[idx].append_on_p95).collect();
        let on_p99: Vec<f64> = runs.iter().map(|r| r.active[idx].append_on_p99).collect();
        let off_p50: Vec<f64> = runs.iter().map(|r| r.active[idx].append_off_p50).collect();
        let est1: Vec<f64> = runs.iter().map(|r| r.active[idx].est_1x_p50).collect();
        let est2: Vec<f64> = runs.iter().map(|r| r.active[idx].est_2x_p50).collect();

        let (m_on50, lo_on50, hi_on50) = median_and_range(&on_p50);
        let (m_on95, lo_on95, hi_on95) = median_and_range(&on_p95);
        let (m_on99, lo_on99, hi_on99) = median_and_range(&on_p99);
        let (m_off50, _, _) = median_and_range(&off_p50);
        let (m_e1, _, _) = median_and_range(&est1);
        let (m_e2, lo_e2, hi_e2) = median_and_range(&est2);

        println!(
            "| {:>6} | {:>7} | {:>8} | {:>5.1} us [{:>4.1}..{:>4.1}] | {:>4.1} [{:>4.1}..{:>4.1}] | {:>4.1} [{:>4.1}..{:>4.1}] | {:>13.1} us | {:>7.1} us | {:>4.1} us [{:>4.1}..{:>4.1}] |",
            n,
            verts,
            vb_str,
            m_on50,
            lo_on50,
            hi_on50,
            m_on95,
            lo_on95,
            hi_on95,
            m_on99,
            lo_on99,
            hi_on99,
            m_off50,
            m_e1,
            m_e2,
            lo_e2,
            hi_e2,
        );
    }

    let (m_pred, lo_pred, hi_pred) =
        median_and_range(&runs.iter().map(|r| r.predicted_p50).collect::<Vec<_>>());
    let (m_t1, lo_t1, hi_t1) =
        median_and_range(&runs.iter().map(|r| r.tile_1_us).collect::<Vec<_>>());
    let (m_t4, lo_t4, hi_t4) =
        median_and_range(&runs.iter().map(|r| r.tile_4_us).collect::<Vec<_>>());
    let (m_th, lo_th, hi_th) =
        median_and_range(&runs.iter().map(|r| r.thumb_us).collect::<Vec<_>>());
    let (m_th_cold, lo_th_cold, hi_th_cold) =
        median_and_range(&runs.iter().map(|r| r.thumb_cold_us).collect::<Vec<_>>());
    let (m_end, lo_end, hi_end) =
        median_and_range(&runs.iter().map(|r| r.stroke_end_us).collect::<Vec<_>>());
    let (m_save, lo_save, hi_save) =
        median_and_range(&runs.iter().map(|r| r.save_page_us).collect::<Vec<_>>());

    println!();
    println!(
        "- stroke_set_predicted (2 tail samples): {:.2} us [{:.2}..{:.2}]",
        m_pred, lo_pred, hi_pred
    );
    println!(
        "- query_rect_vertices 1-tile ({} verts / {:.2} MB): {:.1} us [{:.1}..{:.1}]",
        runs[0].tile_1_verts,
        (runs[0].tile_1_verts * v_bytes) as f64 / (1024.0 * 1024.0),
        m_t1,
        lo_t1,
        hi_t1
    );
    println!(
        "- query_rect_vertices 4-tile ({} verts / {:.2} MB): {:.1} us [{:.1}..{:.1}]",
        runs[0].tile_4_verts,
        (runs[0].tile_4_verts * v_bytes) as f64 / (1024.0 * 1024.0),
        m_t4,
        lo_t4,
        hi_t4
    );
    println!(
        "- page_thumbnail_vertices 200-stroke open/warm ({} verts / {:.2} MB): {:.1} us [{:.1}..{:.1}]",
        runs[0].thumb_verts,
        (runs[0].thumb_verts * v_bytes) as f64 / (1024.0 * 1024.0),
        m_th,
        lo_th,
        hi_th
    );
    println!(
        "- page_thumbnail_vertices 200-stroke closed/SQLite+tessellate ({} verts / {:.2} MB): {:.2} ms [{:.2}..{:.2}]",
        runs[0].thumb_cold_verts,
        (runs[0].thumb_cold_verts * v_bytes) as f64 / (1024.0 * 1024.0),
        m_th_cold / 1000.0,
        lo_th_cold / 1000.0,
        hi_th_cold / 1000.0
    );
    println!(
        "- stroke_end (N=200): {:.1} us [{:.1}..{:.1}]",
        m_end, lo_end, hi_end
    );
    println!(
        "- save_active_page (201 strokes, {} B LZ4, SQLite WAL): {:.1} us [{:.1}..{:.1}]",
        runs[0].encoded_bytes, m_save, lo_save, hi_save
    );
}
