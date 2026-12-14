//! Bounded, coalescing, per-page serial background SQLite writer for Notator.
//!
//! Owns a dedicated worker thread with its own `SqliteDb` connection (WAL mode)
//! so encoding and SQLite I/O stay off the single-threaded ink capture actor.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::codec::{SnapshotStroke, encode_page_snapshot};
use crate::sqlite::SqliteDb;
#[cfg(test)]
use crate::storage::PageSaveOutcome;
use crate::storage::{now_unix_sec, save_page_blob_checked_on_db};

/// Maximum number of distinct dirty pages buffered simultaneously before applying backpressure.
/// Updates to an already-queued page coalesce in-place without consuming another slot.
pub const MAX_PENDING_PAGES: usize = 8;

const MAX_TRANSIENT_RETRIES: u32 = 5;

#[cfg(test)]
pub(crate) type TestWriteHook =
    Arc<dyn Fn(&str, u64, &[u8]) -> Option<Result<bool, String>> + Send + Sync>;

#[derive(Debug, Clone)]
pub struct PageSaveJob {
    pub page_id: String,
    pub generation: u64,
    pub strokes: Vec<SnapshotStroke>,
}

struct QueuedSave {
    job: PageSaveJob,
    attempts: u32,
    not_before: Option<Instant>,
}

struct InFlightSave {
    page_id: String,
    generation: u64,
}

#[derive(Debug, Clone, Copy)]
struct PersistedRecord {
    generation: u64,
    changed: bool,
}

#[derive(Debug, Clone)]
struct FailedSave {
    generation: u64,
    error: String,
}

struct WriterState {
    pending_by_page: HashMap<String, QueuedSave>,
    pending_order: VecDeque<String>,
    in_flight: Option<InFlightSave>,
    persisted: HashMap<String, PersistedRecord>,
    base_blob_hashes: HashMap<String, String>,
    conflict_redirects: HashMap<String, String>,
    cancelled_gen: HashMap<String, u64>,
    failed_by_page: HashMap<String, FailedSave>,
    latest_error: Option<(String, u64, String)>,
    urgent_flush_waiters: usize,
    shutdown: bool,
    worker_exited: bool,
    #[cfg(test)]
    test_write_hook: Option<TestWriteHook>,
}

impl WriterState {
    fn new() -> Self {
        Self {
            pending_by_page: HashMap::new(),
            pending_order: VecDeque::new(),
            in_flight: None,
            persisted: HashMap::new(),
            base_blob_hashes: HashMap::new(),
            conflict_redirects: HashMap::new(),
            cancelled_gen: HashMap::new(),
            failed_by_page: HashMap::new(),
            latest_error: None,
            urgent_flush_waiters: 0,
            shutdown: false,
            worker_exited: false,
            #[cfg(test)]
            test_write_hook: None,
        }
    }

    fn recompute_latest_error(&mut self) {
        self.latest_error = self
            .failed_by_page
            .iter()
            .max_by_key(|(_, f)| f.generation)
            .map(|(pid, f)| (pid.clone(), f.generation, f.error.clone()));
    }

    fn clear_failure_up_to(&mut self, page_id: &str, generation: u64) {
        if let Some(failed) = self.failed_by_page.get(page_id)
            && failed.generation <= generation
        {
            self.failed_by_page.remove(page_id);
            if self
                .latest_error
                .as_ref()
                .is_some_and(|(pid, _, _)| pid == page_id)
            {
                self.recompute_latest_error();
            }
        }
    }
}

struct SharedWriter {
    state: Mutex<WriterState>,
    cv_worker: Condvar,
    cv_caller: Condvar,
}

struct WorkerExitGuard {
    shared: Arc<SharedWriter>,
}

impl Drop for WorkerExitGuard {
    fn drop(&mut self) {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !st.shutdown
            && let Some(in_flight) = st.in_flight.take()
        {
            let err = "background save writer exited unexpectedly".to_string();
            st.failed_by_page.insert(
                in_flight.page_id.clone(),
                FailedSave {
                    generation: in_flight.generation,
                    error: err.clone(),
                },
            );
            st.latest_error = Some((in_flight.page_id, in_flight.generation, err));
        } else {
            st.in_flight = None;
        }
        st.worker_exited = true;
        self.shared.cv_caller.notify_all();
    }
}

fn is_retryable_sqlite_error(err: &str) -> bool {
    let lower = err.to_ascii_lowercase();
    lower.contains("locked") || lower.contains("busy")
}

fn retry_backoff(attempt: u32) -> Duration {
    match attempt {
        1 => Duration::from_millis(5),
        2 => Duration::from_millis(15),
        3 => Duration::from_millis(30),
        4 => Duration::from_millis(60),
        _ => Duration::from_millis(100),
    }
}

fn pop_ready_job(state: &mut WriterState, now: Instant) -> Option<QueuedSave> {
    let urgent = state.urgent_flush_waiters > 0 || state.shutdown;
    let pos = state.pending_order.iter().position(|pid| {
        state.pending_by_page.get(pid).is_some_and(|q| {
            urgent || q.not_before.is_none_or(|deadline| deadline <= now)
        })
    })?;
    let page_id = state.pending_order.remove(pos)?;
    state.pending_by_page.remove(&page_id)
}

fn earliest_retry_deadline(state: &WriterState) -> Option<Instant> {
    state
        .pending_by_page
        .values()
        .filter_map(|q| q.not_before)
        .min()
}

fn worker_loop(db: SqliteDb, shared: Arc<SharedWriter>) {
    let _exit_guard = WorkerExitGuard {
        shared: Arc::clone(&shared),
    };

    loop {
        let queued: QueuedSave;
        let target_page_id: String;
        let expected_hash: Option<String>;
        #[cfg(test)]
        let hook: Option<TestWriteHook>;

        {
            let mut st = shared
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            loop {
                let now = Instant::now();
                if let Some(next) = pop_ready_job(&mut st, now) {
                    let cancelled = st
                        .cancelled_gen
                        .get(&next.job.page_id)
                        .copied()
                        .unwrap_or(0);
                    if next.job.generation <= cancelled {
                        st.clear_failure_up_to(&next.job.page_id, next.job.generation);
                        shared.cv_caller.notify_all();
                        continue;
                    }
                    let persisted = st
                        .persisted
                        .get(&next.job.page_id)
                        .map_or(0, |r| r.generation);
                    if next.job.generation <= persisted {
                        shared.cv_caller.notify_all();
                        continue;
                    }

                    target_page_id = st
                        .conflict_redirects
                        .get(&next.job.page_id)
                        .cloned()
                        .unwrap_or_else(|| next.job.page_id.clone());
                    expected_hash = st.base_blob_hashes.get(&target_page_id).cloned();
                    st.in_flight = Some(InFlightSave {
                        page_id: next.job.page_id.clone(),
                        generation: next.job.generation,
                    });
                    #[cfg(test)]
                    {
                        hook = st.test_write_hook.clone();
                    }
                    shared.cv_caller.notify_all();
                    queued = next;
                    break;
                }

                if !st.pending_by_page.is_empty() {
                    let wait_dur = earliest_retry_deadline(&st)
                        .map(|d| d.saturating_duration_since(now))
                        .unwrap_or_else(|| Duration::from_millis(5));
                    let (guard, _) = shared
                        .cv_worker
                        .wait_timeout(st, wait_dur.max(Duration::from_millis(1)))
                        .unwrap_or_else(|poisoned| poisoned.into_inner());
                    st = guard;
                    continue;
                }

                if st.shutdown {
                    return;
                }

                st = shared
                    .cv_worker
                    .wait(st)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
        }

        // Encode & write completely off the caller thread and without holding `state`.
        let blob = encode_page_snapshot(&queued.job.strokes);
        #[cfg(test)]
        let write_res: Result<PageSaveOutcome, String> = match hook {
            Some(ref f) => match f(&target_page_id, queued.job.generation, &blob) {
                Some(Ok(changed)) => Ok(PageSaveOutcome {
                    changed,
                    new_blob_hash: Some(crate::sync::sha256_hex(&blob)),
                    conflict_copy_page_id: None,
                }),
                Some(Err(e)) => Err(e),
                None => save_page_blob_checked_on_db(
                    &db,
                    &target_page_id,
                    &blob,
                    now_unix_sec(),
                    expected_hash.as_deref(),
                ),
            },
            None => save_page_blob_checked_on_db(
                &db,
                &target_page_id,
                &blob,
                now_unix_sec(),
                expected_hash.as_deref(),
            ),
        };
        #[cfg(not(test))]
        let write_res = save_page_blob_checked_on_db(
            &db,
            &target_page_id,
            &blob,
            now_unix_sec(),
            expected_hash.as_deref(),
        );

        let mut st = shared
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        st.in_flight = None;

        let page_id = &queued.job.page_id;
        let generation = queued.job.generation;
        let cancelled = st.cancelled_gen.get(page_id).copied().unwrap_or(0);
        if generation <= cancelled {
            st.clear_failure_up_to(page_id, generation);
            shared.cv_caller.notify_all();
            continue;
        }

        match write_res {
            Ok(outcome) => {
                if let Some(conflict_id) = outcome.conflict_copy_page_id {
                    // Redirect subsequent saves from this stale window to the same conflict copy
                    // page so ordinary follow-up strokes never multiply conflict copies.
                    st.conflict_redirects
                        .insert(page_id.clone(), conflict_id.clone());
                    if let Some(hash) = outcome.new_blob_hash {
                        st.base_blob_hashes.insert(conflict_id, hash);
                    }
                } else if let Some(hash) = outcome.new_blob_hash {
                    st.base_blob_hashes.insert(target_page_id, hash);
                }
                let should_update = st
                    .persisted
                    .get(page_id)
                    .is_none_or(|prev| generation >= prev.generation);
                if should_update {
                    st.persisted.insert(
                        page_id.clone(),
                        PersistedRecord {
                            generation,
                            changed: outcome.changed,
                        },
                    );
                }
                st.clear_failure_up_to(page_id, generation);
            }
            Err(err) => {
                // If a newer snapshot for this page is already queued, drop this stale failure
                // without retrying or polluting error state.
                let superseded = st
                    .pending_by_page
                    .get(page_id)
                    .is_some_and(|newer| newer.job.generation > generation);
                if !superseded {
                    let next_attempt = queued.attempts + 1;
                    if is_retryable_sqlite_error(&err) && next_attempt <= MAX_TRANSIENT_RETRIES {
                        let deadline = Instant::now() + retry_backoff(next_attempt);
                        let pid = queued.job.page_id.clone();
                        let already_queued = st.pending_by_page.contains_key(&pid);
                        st.pending_by_page.insert(
                            pid.clone(),
                            QueuedSave {
                                job: queued.job,
                                attempts: next_attempt,
                                not_before: Some(deadline),
                            },
                        );
                        if !already_queued {
                            st.pending_order.push_back(pid);
                        }
                        shared.cv_worker.notify_one();
                    } else {
                        st.failed_by_page.insert(
                            page_id.clone(),
                            FailedSave {
                                generation,
                                error: err.clone(),
                            },
                        );
                        st.latest_error = Some((page_id.clone(), generation, err));
                    }
                }
            }
        }

        shared.cv_caller.notify_all();
    }
}

pub struct BackgroundPageWriter {
    shared: Arc<SharedWriter>,
    thread: Option<JoinHandle<()>>,
}

impl BackgroundPageWriter {
    pub fn spawn(db_path: &str) -> Result<Self, String> {
        let shared = Arc::new(SharedWriter {
            state: Mutex::new(WriterState::new()),
            cv_worker: Condvar::new(),
            cv_caller: Condvar::new(),
        });

        let startup = Arc::new((Mutex::new(None::<Result<(), String>>), Condvar::new()));
        let startup_worker = Arc::clone(&startup);
        let shared_worker = Arc::clone(&shared);
        let path_owned = db_path.to_string();

        let handle = thread::Builder::new()
            .name("notator-autosave".to_string())
            .spawn(move || {
                let open_res = SqliteDb::open(&path_owned).and_then(|db| {
                    db.exec("PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")?;
                    Ok(db)
                });
                match open_res {
                    Ok(db) => {
                        {
                            let mut ready = startup_worker
                                .0
                                .lock()
                                .unwrap_or_else(|p| p.into_inner());
                            *ready = Some(Ok(()));
                            startup_worker.1.notify_one();
                        }
                        worker_loop(db, shared_worker);
                    }
                    Err(err) => {
                        {
                            let mut st = shared_worker
                                .state
                                .lock()
                                .unwrap_or_else(|p| p.into_inner());
                            st.worker_exited = true;
                            shared_worker.cv_caller.notify_all();
                        }
                        let mut ready = startup_worker
                            .0
                            .lock()
                            .unwrap_or_else(|p| p.into_inner());
                        *ready = Some(Err(err));
                        startup_worker.1.notify_one();
                    }
                }
            })
            .map_err(|e| format!("failed to spawn autosave thread: {e}"))?;

        let mut ready = startup.0.lock().unwrap_or_else(|p| p.into_inner());
        while ready.is_none() {
            ready = startup
                .1
                .wait(ready)
                .unwrap_or_else(|p| p.into_inner());
        }
        match ready.take().unwrap() {
            Ok(()) => Ok(Self {
                shared,
                thread: Some(handle),
            }),
            Err(err) => {
                let _ = handle.join();
                Err(err)
            }
        }
    }

    /// Records the SHA-256 hash of `strokes_blob` observed when the owning engine loaded `page_id`
    /// freshly from SQLite, resetting any prior conflict redirect for `page_id`.
    pub fn set_base_blob_hash(&self, page_id: &str, blob_hash: String) {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        st.base_blob_hashes.insert(page_id.to_string(), blob_hash);
        st.conflict_redirects.remove(page_id);
    }

    /// Initializes the writer's base blob hash for `page_id` ONLY if the writer does not already
    /// track a newer committed hash (or conflict redirect) for `page_id`. Used when promoting a
    /// page from `neighbor_pages` so navigating away and back never downgrades the writer's hash
    /// or drops an active conflict redirect.
    pub fn set_base_blob_hash_if_absent(&self, page_id: &str, blob_hash: String) {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !st.base_blob_hashes.contains_key(page_id) && !st.conflict_redirects.contains_key(page_id)
        {
            st.base_blob_hashes.insert(page_id.to_string(), blob_hash);
        }
    }

    /// Enqueues an immutable page snapshot. Updates to an already-queued page coalesce
    /// in-place without blocking; distinct dirty pages beyond `MAX_PENDING_PAGES` apply
    /// bounded backpressure until the writer drains a slot.
    pub fn enqueue(&self, job: PageSaveJob) -> Result<(), String> {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());

        if st.worker_exited || st.shutdown {
            return Err("background save writer is shut down".into());
        }

        let cancelled = st.cancelled_gen.get(&job.page_id).copied().unwrap_or(0);
        if job.generation <= cancelled {
            return Ok(());
        }
        if st
            .in_flight
            .as_ref()
            .is_some_and(|f| f.page_id == job.page_id && job.generation <= f.generation)
            || st
                .persisted
                .get(&job.page_id)
                .is_some_and(|p| job.generation <= p.generation)
        {
            return Ok(());
        }

        if let Some(existing) = st.pending_by_page.get_mut(&job.page_id) {
            if job.generation > existing.job.generation {
                existing.job = job;
                existing.attempts = 0;
                existing.not_before = None;
                self.shared.cv_worker.notify_one();
            }
            return Ok(());
        }

        if st.pending_by_page.len() >= MAX_PENDING_PAGES && !st.worker_exited && !st.shutdown {
            st.urgent_flush_waiters += 1;
            self.shared.cv_worker.notify_one();
            while st.pending_by_page.len() >= MAX_PENDING_PAGES
                && !st.worker_exited
                && !st.shutdown
            {
                st = self
                    .shared
                    .cv_caller
                    .wait(st)
                    .unwrap_or_else(|p| p.into_inner());
            }
            st.urgent_flush_waiters = st.urgent_flush_waiters.saturating_sub(1);
        }

        if st.worker_exited || st.shutdown {
            return Err("background save writer exited while waiting for queue slot".into());
        }

        let page_id = job.page_id.clone();
        if let Some(existing) = st.pending_by_page.get_mut(&page_id) {
            if job.generation > existing.job.generation {
                existing.job = job;
                existing.attempts = 0;
                existing.not_before = None;
            }
        } else {
            st.pending_by_page.insert(
                page_id.clone(),
                QueuedSave {
                    job,
                    attempts: 0,
                    not_before: None,
                },
            );
            st.pending_order.push_back(page_id);
        }
        self.shared.cv_worker.notify_one();
        Ok(())
    }

    /// Flush barrier for a single page: returns immediately if nothing is pending/in-flight
    /// for `page_id`, otherwise waits until its latest enqueued generation finishes writing.
    pub fn flush_page(&self, page_id: &str) -> Result<Option<bool>, String> {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());

        let is_active = |s: &WriterState| {
            s.pending_by_page.contains_key(page_id)
                || s.in_flight.as_ref().is_some_and(|f| f.page_id == page_id)
        };

        if is_active(&st) {
            st.urgent_flush_waiters += 1;
            self.shared.cv_worker.notify_one();
            while is_active(&st) {
                if st.worker_exited {
                    st.urgent_flush_waiters = st.urgent_flush_waiters.saturating_sub(1);
                    return Err("background save writer exited unexpectedly".into());
                }
                st = self
                    .shared
                    .cv_caller
                    .wait(st)
                    .unwrap_or_else(|p| p.into_inner());
            }
            st.urgent_flush_waiters = st.urgent_flush_waiters.saturating_sub(1);
        }

        if let Some(failed) = st.failed_by_page.get(page_id) {
            return Err(failed.error.clone());
        }
        Ok(st.persisted.get(page_id).map(|r| r.changed))
    }

    /// Global flush barrier: waits until all queued and in-flight writes have completed
    /// and propagates any unrecovered write error.
    pub fn flush_all(&self) -> Result<(), String> {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());

        if !st.pending_by_page.is_empty() || st.in_flight.is_some() {
            st.urgent_flush_waiters += 1;
            self.shared.cv_worker.notify_one();
            while !st.pending_by_page.is_empty() || st.in_flight.is_some() {
                if st.worker_exited {
                    st.urgent_flush_waiters = st.urgent_flush_waiters.saturating_sub(1);
                    return Err("background save writer exited unexpectedly".into());
                }
                st = self
                    .shared
                    .cv_caller
                    .wait(st)
                    .unwrap_or_else(|p| p.into_inner());
            }
            st.urgent_flush_waiters = st.urgent_flush_waiters.saturating_sub(1);
        }

        if let Some((_, _, ref err)) = st.latest_error {
            return Err(err.clone());
        }
        Ok(())
    }

    /// Cancels queued writes for `page_id` up to `up_to_generation` and waits if a write
    /// for `page_id` is currently in flight so destructive SQLite operations never race.
    pub fn cancel_page(&self, page_id: &str, up_to_generation: u64) {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());

        let entry = st.cancelled_gen.entry(page_id.to_string()).or_insert(0);
        if up_to_generation > *entry {
            *entry = up_to_generation;
        }

        if st
            .pending_by_page
            .get(page_id)
            .is_some_and(|q| q.job.generation <= up_to_generation)
        {
            st.pending_by_page.remove(page_id);
            st.pending_order.retain(|pid| pid != page_id);
            self.shared.cv_caller.notify_all();
        }
        st.clear_failure_up_to(page_id, up_to_generation);

        while st
            .in_flight
            .as_ref()
            .is_some_and(|f| f.page_id == page_id && f.generation <= up_to_generation)
            && !st.worker_exited
        {
            st = self
                .shared
                .cv_caller
                .wait(st)
                .unwrap_or_else(|p| p.into_inner());
        }
    }

    pub fn has_pending(&self) -> bool {
        let st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        !st.pending_by_page.is_empty() || st.in_flight.is_some()
    }

    pub fn is_page_pending_or_in_flight(&self, page_id: &str) -> bool {
        let st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        st.pending_by_page.contains_key(page_id)
            || st.in_flight.as_ref().is_some_and(|f| f.page_id == page_id)
    }

    pub fn has_failed_generation(&self, page_id: &str, generation: u64) -> bool {
        let st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        st.failed_by_page
            .get(page_id)
            .is_some_and(|f| f.generation >= generation)
    }

    pub fn last_error(&self) -> Option<String> {
        let st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        st.latest_error.as_ref().map(|(_, _, e)| e.clone())
    }

    pub fn shutdown_and_join(&mut self) -> Result<(), String> {
        {
            let mut st = self
                .shared
                .state
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            st.shutdown = true;
            self.shared.cv_worker.notify_all();
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
        let st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if let Some((_, _, ref err)) = st.latest_error {
            return Err(err.clone());
        }
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn set_test_write_hook(&self, hook: Option<TestWriteHook>) {
        let mut st = self
            .shared
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        st.test_write_hook = hook;
    }
}

impl Drop for BackgroundPageWriter {
    fn drop(&mut self) {
        let _ = self.shutdown_and_join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;

    use crate::codec::decode_page_strokes;
    use crate::storage::Storage;
    use crate::types::{
        NotatorInputSample, NotatorPaperSurface, NotatorPaperTemplate, NotatorToolKind,
        StrokePoint, StrokeStyle,
    };

    fn make_temp_db(name: &str) -> (std::path::PathBuf, String) {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!(
            "notator_autosave_{name}_{}_{nanos}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("test.sqlite");
        let db_str = db_path.to_str().unwrap().to_string();
        (dir, db_str)
    }

    fn make_snapshot_stroke(id: u64, x_offset: f32) -> SnapshotStroke {
        SnapshotStroke {
            id,
            style: StrokeStyle {
                density: 0,
                pen_v2: false,
                tool: NotatorToolKind::FountainPen,
                width_pt: 2.0,
                color: [0.1, 0.1, 0.1, 1.0],
                pressure_sensitivity: 0.7,
                tilt_sensitivity: 0.5,
            },
            points: Arc::new(vec![
                StrokePoint::from_input(NotatorInputSample {
                    x: 10.0 + x_offset,
                    y: 20.0,
                    timestamp: 0.0,
                    force: 0.5,
                    ..Default::default()
                }),
                StrokePoint::from_input(NotatorInputSample {
                    x: 80.0 + x_offset,
                    y: 25.0,
                    timestamp: 0.01,
                    force: 0.6,
                    ..Default::default()
                }),
            ]),
        }
    }

    #[test]
    fn coalesces_rapid_updates_in_strict_order_and_drops_stale_failures() {
        let (dir, db_str) = make_temp_db("coalesce_stale");
        let storage = Storage::open(&db_str).unwrap();
        let nb = storage
            .create_notebook(
                "Coalesce",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        let page_id = nb.first_page_id.clone();

        let writer = BackgroundPageWriter::spawn(&db_str).unwrap();

        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        let seen_gens = Arc::new(Mutex::new(Vec::<u64>::new()));
        let seen_clone = Arc::clone(&seen_gens);

        writer.set_test_write_hook(Some(Arc::new(move |_pid, generation, _blob| {
            seen_clone.lock().unwrap().push(generation);
            if generation == 1 {
                let _ = entered_tx.send(());
                let _ = release_rx.lock().unwrap().recv();
                // Simulate a stale write failure on gen 1 after newer gens were queued.
                return Some(Err("database is locked".into()));
            }
            None
        })));

        // Enqueue gen 1 and wait until the worker holds it in-flight.
        writer
            .enqueue(PageSaveJob {
                page_id: page_id.clone(),
                generation: 1,
                strokes: vec![make_snapshot_stroke(1, 0.0)],
            })
            .unwrap();
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // Rapidly enqueue gen 2, 3, 4 while gen 1 is blocked -> must coalesce to gen 4 only.
        for generation in 2..=4u64 {
            let strokes: Vec<SnapshotStroke> = (1..=generation)
                .map(|i| make_snapshot_stroke(i, i as f32 * 5.0))
                .collect();
            writer
                .enqueue(PageSaveJob {
                    page_id: page_id.clone(),
                    generation,
                    strokes,
                })
                .unwrap();
        }
        // Also verify an out-of-order older generation (gen 2 again) is ignored.
        writer
            .enqueue(PageSaveJob {
                page_id: page_id.clone(),
                generation: 2,
                strokes: vec![make_snapshot_stroke(999, 0.0)],
            })
            .unwrap();

        // Release gen 1 (which fails as stale); worker should skip retrying gen 1 and write gen 4!
        release_tx.send(()).unwrap();
        writer.flush_all().unwrap();

        assert_eq!(writer.last_error(), None);
        assert_eq!(*seen_gens.lock().unwrap(), vec![1, 4]);

        let blob = storage.load_page_blob(&page_id).unwrap();
        let decoded = decode_page_strokes(&blob).unwrap();
        assert_eq!(decoded.len(), 4);
        assert_eq!(decoded.last().unwrap().id, 4);

        drop(writer);
        drop(storage);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn retries_transient_busy_errors_and_propagates_persistent_errors() {
        let (dir, db_str) = make_temp_db("retries_errors");
        let storage = Storage::open(&db_str).unwrap();
        let nb = storage
            .create_notebook(
                "Retry",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let page_id = nb.first_page_id.clone();

        let writer = BackgroundPageWriter::spawn(&db_str).unwrap();

        // 1. Transient busy error twice, then succeeds on 3rd attempt.
        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_clone = Arc::clone(&attempts);
        writer.set_test_write_hook(Some(Arc::new(move |_pid, _gen, _blob| {
            let n = attempts_clone.fetch_add(1, Ordering::SeqCst) + 1;
            if n <= 2 {
                Some(Err("database is locked".into()))
            } else {
                None
            }
        })));

        writer
            .enqueue(PageSaveJob {
                page_id: page_id.clone(),
                generation: 1,
                strokes: vec![make_snapshot_stroke(1, 0.0)],
            })
            .unwrap();
        writer.flush_all().unwrap();
        assert_eq!(attempts.load(Ordering::SeqCst), 3);
        assert_eq!(writer.last_error(), None);

        // 2. Non-retryable error propagates via flush_all and last_error.
        writer.set_test_write_hook(Some(Arc::new(|_pid, _gen, _blob| {
            Some(Err("attempt to write a readonly database".into()))
        })));
        writer
            .enqueue(PageSaveJob {
                page_id: page_id.clone(),
                generation: 2,
                strokes: vec![make_snapshot_stroke(1, 0.0), make_snapshot_stroke(2, 10.0)],
            })
            .unwrap();
        let err = writer.flush_all().unwrap_err();
        assert!(err.contains("readonly"));
        assert!(writer.last_error().unwrap().contains("readonly"));
        assert!(writer.has_failed_generation(&page_id, 2));

        // 3. Clearing the fault and writing generation 3 recovers and clears the error.
        writer.set_test_write_hook(None);
        writer
            .enqueue(PageSaveJob {
                page_id: page_id.clone(),
                generation: 3,
                strokes: vec![make_snapshot_stroke(1, 0.0), make_snapshot_stroke(2, 10.0)],
            })
            .unwrap();
        writer.flush_all().unwrap();
        assert_eq!(writer.last_error(), None);
        assert!(!writer.has_failed_generation(&page_id, 2));

        let decoded = decode_page_strokes(&storage.load_page_blob(&page_id).unwrap()).unwrap();
        assert_eq!(decoded.len(), 2);

        drop(writer);
        drop(storage);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cancel_page_drops_queued_write_and_drains_in_flight() {
        let (dir, db_str) = make_temp_db("cancel");
        let storage = Storage::open(&db_str).unwrap();
        let nb = storage
            .create_notebook(
                "Cancel",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let p0 = nb.first_page_id.clone();
        let p1 = storage
            .add_page(
                &nb.id,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
            )
            .unwrap()
            .id;

        let writer = BackgroundPageWriter::spawn(&db_str).unwrap();
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        let p1_written = Arc::new(AtomicUsize::new(0));
        let p1_written_clone = Arc::clone(&p1_written);
        let p0_match = p0.clone();
        let p1_match = p1.clone();

        writer.set_test_write_hook(Some(Arc::new(move |pid, _gen, _blob| {
            if pid == p0_match {
                let _ = entered_tx.send(());
                let _ = release_rx.lock().unwrap().recv();
            } else if pid == p1_match {
                p1_written_clone.fetch_add(1, Ordering::SeqCst);
            }
            None
        })));

        // Block worker on p0 while queuing p1.
        writer
            .enqueue(PageSaveJob {
                page_id: p0.clone(),
                generation: 1,
                strokes: vec![make_snapshot_stroke(1, 0.0)],
            })
            .unwrap();
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        writer
            .enqueue(PageSaveJob {
                page_id: p1.clone(),
                generation: 2,
                strokes: vec![make_snapshot_stroke(2, 5.0)],
            })
            .unwrap();

        // Cancel p1 while p0 is in-flight -> must remove p1 immediately without blocking on p0.
        writer.cancel_page(&p1, 2);
        release_tx.send(()).unwrap();
        writer.flush_all().unwrap();

        assert_eq!(p1_written.load(Ordering::SeqCst), 0);
        assert!(storage.load_page_blob(&p1).unwrap().is_empty());

        drop(writer);
        drop(storage);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn enforces_bounded_distinct_page_queue_while_coalescing_in_place() {
        let (dir, db_str) = make_temp_db("bounded_queue");
        let storage = Storage::open(&db_str).unwrap();
        let nb = storage
            .create_notebook(
                "Bounded",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let mut page_ids = vec![nb.first_page_id.clone()];
        for _ in 0..(MAX_PENDING_PAGES + 1) {
            let p = storage
                .add_page(
                    &nb.id,
                    NotatorPaperSurface::PurePaper,
                    NotatorPaperTemplate::Blank,
                    612.0,
                    792.0,
                )
                .unwrap();
            page_ids.push(p.id);
        }

        let writer = Arc::new(BackgroundPageWriter::spawn(&db_str).unwrap());
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        let blocker_id = page_ids[0].clone();

        writer.set_test_write_hook(Some(Arc::new(move |pid, _gen, _blob| {
            if pid == blocker_id {
                let _ = entered_tx.send(());
                let _ = release_rx.lock().unwrap().recv();
            }
            None
        })));

        // Block worker on page 0.
        writer
            .enqueue(PageSaveJob {
                page_id: page_ids[0].clone(),
                generation: 1,
                strokes: vec![make_snapshot_stroke(1, 0.0)],
            })
            .unwrap();
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // Fill all MAX_PENDING_PAGES distinct queue slots (pages 1..=MAX_PENDING_PAGES).
        for (i, pid) in page_ids[1..=MAX_PENDING_PAGES].iter().enumerate() {
            writer
                .enqueue(PageSaveJob {
                    page_id: pid.clone(),
                    generation: (i + 2) as u64,
                    strokes: vec![make_snapshot_stroke((i + 2) as u64, 0.0)],
                })
                .unwrap();
        }

        // Updating an already-queued page must coalesce in-place WITHOUT blocking!
        writer
            .enqueue(PageSaveJob {
                page_id: page_ids[1].clone(),
                generation: 100,
                strokes: vec![make_snapshot_stroke(1, 0.0), make_snapshot_stroke(2, 5.0)],
            })
            .unwrap();

        // Enqueuing a (MAX_PENDING_PAGES + 1)-th distinct page must block until a slot drains.
        let writer_bg = Arc::clone(&writer);
        let extra_pid = page_ids[MAX_PENDING_PAGES + 1].clone();
        let (done_tx, done_rx) = mpsc::channel();
        let bg_enqueuer = thread::spawn(move || {
            writer_bg
                .enqueue(PageSaveJob {
                    page_id: extra_pid,
                    generation: 101,
                    strokes: vec![make_snapshot_stroke(101, 0.0)],
                })
                .unwrap();
            let _ = done_tx.send(());
        });

        assert!(
            done_rx.recv_timeout(Duration::from_millis(60)).is_err(),
            "enqueue beyond MAX_PENDING_PAGES distinct pages should apply backpressure"
        );

        // Release worker -> backpressured enqueue completes and all pages persist.
        release_tx.send(()).unwrap();
        done_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        bg_enqueuer.join().unwrap();
        writer.flush_all().unwrap();

        // Verify page 1 got its coalesced gen-100 snapshot (2 strokes) and extra page persisted (1 stroke).
        assert_eq!(
            decode_page_strokes(&storage.load_page_blob(&page_ids[1]).unwrap())
                .unwrap()
                .len(),
            2
        );
        assert_eq!(
            decode_page_strokes(
                &storage
                    .load_page_blob(&page_ids[MAX_PENDING_PAGES + 1])
                    .unwrap()
            )
            .unwrap()
            .len(),
            1
        );

        drop(writer);
        drop(storage);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
