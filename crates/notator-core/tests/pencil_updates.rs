use notator_core::document::NotatorEngine;
use notator_core::types::{NotatorInputSample, NotatorPaperSurface, NotatorPaperTemplate};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

struct CountingAllocator;
thread_local! { static BYTES: Cell<usize> = const { Cell::new(0) }; }

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        BYTES.with(|count| count.set(count.get() + layout.size()));
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}

fn sample(id: u64, x: f32) -> NotatorInputSample {
    NotatorInputSample {
        x,
        y: 45.0,
        estimation_id: id,
        timestamp: id as f64 / 240.0,
        force: 0.4,
        ..Default::default()
    }
}

fn notebook() -> NotatorEngine {
    let mut engine = NotatorEngine::new(":memory:").unwrap();
    let note = engine
        .create_notebook(
            "Writing",
            None,
            NotatorPaperSurface::WarmAlabaster,
            NotatorPaperTemplate::Blank,
        )
        .unwrap();
    engine.open_page(&note.first_page_id).unwrap();
    for stroke in 0..8 {
        let start = 1 + stroke * 128;
        engine.stroke_begin(sample(start, 10.0));
        for point in 1..128 {
            engine.stroke_append(&[sample(start + point, 10.0 + point as f32)]);
        }
        engine.stroke_end();
    }
    assert_eq!(engine.page_stroke_count(), 8);
    engine
}

#[test]
fn unmatched_pencil_packet_allocates_no_stroke_storage() {
    let mut engine = notebook();
    let before = BYTES.with(Cell::get);
    let update = engine.update_estimated_samples(&[sample(2000, 10.0)]);
    let allocated = BYTES.with(Cell::get) - before;
    assert_eq!(update.committed_changed, 0);
    assert_eq!(
        allocated, 0,
        "bytes allocated while searching eight committed strokes"
    );
}

#[test]
fn duplicate_pressure_packet_keeps_committed_ink_clean() {
    let mut engine = notebook();
    let mut packet = sample(900, 20.0);
    packet.force = 1.2;
    let changed = engine.update_estimated_samples(&[packet]);
    assert_eq!(changed.committed_changed, 1);
    assert!(!changed.dirty_rect.is_empty());
    let duplicate = engine.update_estimated_samples(&[packet]);
    assert_eq!(duplicate.committed_changed, 0);
    assert!(duplicate.dirty_rect.is_empty());
}
