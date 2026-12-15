use std::collections::{HashMap, HashSet};
use std::ops::{Deref, DerefMut};
use std::sync::Arc;

use serde::Serialize;

use crate::autosave::{BackgroundPageWriter, PageSaveJob};
use crate::codec::{SnapshotStroke, StoredStroke, decode_page_strokes, encode_page_snapshot};
use crate::filter::{
    StrokeFilter, catch_up_at_zoom, corrected_dynamics, smooth_window_at_zoom, trim_hooks_at_zoom,
};
use crate::scribble::ScribblePath;
use crate::shape::{
    ShapeSnapOptions, SnappedShape, adjust_snapped_shape_with_options, fit_shape_with_options,
};
use crate::spatial::{
    EraserSweep, SpatialIndex, point_in_polygon, polyline_hits_circle,
};
use crate::storage::{
    FolderInfo, NotebookDetail, NotebookSummary, PageInfo, Storage, TagInfo, is_in_memory_db_path,
};
use crate::tessellate::{
    IncrementalTessellator, PredictedTailScratch, TessellatedStroke, pdf_stroke,
    tessellate_predicted_tail_into, tessellate_stroke,
};
use crate::types::{
    NotatorBrushConfig, NotatorEstimationUpdateResult, NotatorInkVertex, NotatorInputSample,
    NotatorPaperSurface, NotatorPaperTemplate, NotatorPoint2D, NotatorRect, NotatorRenderPass,
    NotatorShapeKind, NotatorStrokeUpdateResult, NotatorToolKind, StrokePoint, StrokeStyle,
};

/// Copy-on-write point buffer shared between committed strokes and immutable background save snapshots.
#[derive(Debug, Clone, PartialEq)]
pub struct SharedPoints(Arc<Vec<StrokePoint>>);

impl SharedPoints {
    pub fn new(points: Vec<StrokePoint>) -> Self {
        Self(Arc::new(points))
    }

    pub fn as_arc(&self) -> Arc<Vec<StrokePoint>> {
        Arc::clone(&self.0)
    }
}

impl From<Vec<StrokePoint>> for SharedPoints {
    fn from(points: Vec<StrokePoint>) -> Self {
        Self::new(points)
    }
}

impl Deref for SharedPoints {
    type Target = Vec<StrokePoint>;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl DerefMut for SharedPoints {
    fn deref_mut(&mut self) -> &mut Self::Target {
        Arc::make_mut(&mut self.0)
    }
}

impl<'a> IntoIterator for &'a SharedPoints {
    type Item = &'a StrokePoint;
    type IntoIter = std::slice::Iter<'a, StrokePoint>;

    fn into_iter(self) -> Self::IntoIter {
        self.0.iter()
    }
}

impl<'a> IntoIterator for &'a mut SharedPoints {
    type Item = &'a mut StrokePoint;
    type IntoIter = std::slice::IterMut<'a, StrokePoint>;

    fn into_iter(self) -> Self::IntoIter {
        Arc::make_mut(&mut self.0).iter_mut()
    }
}

#[derive(Debug, Clone)]
pub struct CommittedStroke {
    pub id: u64,
    pub style: StrokeStyle,
    pub points: SharedPoints,
    pub bounds: NotatorRect,
    pub vertices: Arc<Vec<NotatorInkVertex>>,
}

impl CommittedStroke {
    pub fn new(id: u64, style: StrokeStyle, points: Vec<StrokePoint>) -> Self {
        let tess = tessellate_stroke(&points, style, true);
        Self::from_tessellated(id, style, points, tess)
    }

    pub fn from_tessellated(
        id: u64,
        style: StrokeStyle,
        points: Vec<StrokePoint>,
        tess: TessellatedStroke,
    ) -> Self {
        Self {
            id,
            style,
            points: SharedPoints::new(points),
            bounds: tess.bounds,
            vertices: Arc::new(tess.vertices),
        }
    }

    pub fn retessellate(&mut self) {
        let tess = tessellate_stroke(&self.points, self.style, true);
        self.bounds = tess.bounds;
        self.vertices = Arc::new(tess.vertices);
    }

    pub fn translate(&mut self, dx: f32, dy: f32) {
        for p in &mut self.points {
            p.x += dx;
            p.y += dy;
        }
        for v in Arc::make_mut(&mut self.vertices) {
            v.x += dx;
            v.y += dy;
        }
        self.bounds = self.bounds.translate(dx, dy);
    }

    pub fn to_stored(&self) -> StoredStroke {
        StoredStroke {
            id: self.id,
            style: self.style,
            points: (*self.points).clone(),
        }
    }

    pub fn to_snapshot(&self) -> SnapshotStroke {
        SnapshotStroke {
            id: self.id,
            style: self.style,
            points: self.points.as_arc(),
        }
    }
}

#[derive(Debug, Clone)]
enum UndoCommand {
    AddStroke(CommittedStroke),
    AddStrokes(Vec<CommittedStroke>),
    EraseStrokes(Vec<(usize, CommittedStroke)>),
    SplitStrokes {
        removed: Vec<(usize, CommittedStroke)>,
        added: Vec<(usize, CommittedStroke)>,
    },
    ReplaceStrokes {
        before: Vec<CommittedStroke>,
        after: Vec<CommittedStroke>,
    },
    TransformStrokes {
        ids: Vec<u64>,
        dx: f32,
        dy: f32,
    },
    ClearPage(Vec<CommittedStroke>),
}

const RAW_TAIL_CAP: usize = 16;

/// Zero-allocation inline ring buffer storing the trailing raw `(x, y)` coordinates of an active
/// stroke so `stroke_end` can catch up causal One-Euro lag on clean fast lifts.
#[derive(Debug, Clone, Copy)]
struct RawTailXY {
    buf: [(f32, f32); RAW_TAIL_CAP],
    len: usize,
    next: usize,
}

impl RawTailXY {
    fn new(first: (f32, f32)) -> Self {
        let mut buf = [(0.0, 0.0); RAW_TAIL_CAP];
        buf[0] = first;
        Self {
            buf,
            len: 1,
            next: 1,
        }
    }

    #[inline]
    fn latest(&self) -> (f32, f32) {
        self.buf[(self.next + RAW_TAIL_CAP - 1) % RAW_TAIL_CAP]
    }

    #[inline]
    fn push(&mut self, xy: (f32, f32)) {
        self.buf[self.next] = xy;
        self.next = (self.next + 1) % RAW_TAIL_CAP;
        if self.len < RAW_TAIL_CAP {
            self.len += 1;
        }
    }

    /// Confirm two straight legs on either side of a turn. An isolated spike
    /// or a slowly curving loop should keep its normal stabilization.
    #[inline]
    fn confirmed_corner(&self, zoom: f32) -> Option<(f32, f32)> {
        if self.len < 5 {
            return None;
        }
        let xy = |age| self.buf[(self.next + RAW_TAIL_CAP - 1 - age) % RAW_TAIL_CAP];
        let delta = |a: (f32, f32), b: (f32, f32)| (a.0 - b.0, a.1 - b.1);
        let dot = |a: (f32, f32), b: (f32, f32)| a.0 * b.0 + a.1 * b.1;
        let corner = xy(2);
        let into = delta(corner, xy(3));
        let out = delta(xy(1), corner);
        let in_sq = dot(into, into);
        let out_sq = dot(out, out);
        if dot(into, out) > 0.25 * (in_sq * out_sq).sqrt()
            || in_sq.min(out_sq) * zoom * zoom < 0.16
        {
            return None;
        }
        let aligned = |a, b| {
            let d = dot(a, b);
            d > 0.0 && d * d > 0.85 * dot(a, a) * dot(b, b)
        };
        (aligned(into, delta(xy(3), xy(4))) && aligned(out, delta(xy(0), xy(1))))
            .then_some(corner)
    }

    fn copy_chronological(&self, out: &mut [(f32, f32); RAW_TAIL_CAP]) -> usize {
        if self.len == 0 {
            return 0;
        }
        let start = if self.len == RAW_TAIL_CAP {
            self.next
        } else {
            0
        };
        for (i, slot) in out.iter_mut().take(self.len).enumerate() {
            *slot = self.buf[(start + i) % RAW_TAIL_CAP];
        }
        self.len
    }
}

struct ActiveInkStroke {
    style: StrokeStyle,
    smoothing: f32,
    filter: StrokeFilter,
    points: Vec<StrokePoint>,
    raw_tail: RawTailXY,
    raw_points: Vec<StrokePoint>,
    live_smoothed: bool,
    tess: IncrementalTessellator,
    snapped: Option<SnappedShape>,
    snap_options: ShapeSnapOptions,
}

impl ActiveInkStroke {
    // Judge the last few contacts together so one transient tilt estimate
    // cannot turn side-of-lead hatching into an erase or snap gesture.
    fn is_shading(&self) -> bool {
        if self.style.tool != NotatorToolKind::Pencil || self.style.tilt_sensitivity == 0.0 {
            return false;
        }
        let tail = &self.points[self.points.len().saturating_sub(12)..];
        tail.iter().filter(|p| p.altitude < 0.61).count() * 2 > tail.len()
    }
}

struct ActiveEraserGesture {
    last_center: (f32, f32),
    removed: Vec<(usize, CommittedStroke)>,
    fragment_origins: HashMap<u64, usize>,
    original_index_by_id: Option<HashMap<u64, usize>>,
    dirty_rect: NotatorRect,
    saved_next_stroke_id: u64,
}

impl ActiveEraserGesture {
    fn original_index(&self, id: u64, index: usize) -> Option<usize> {
        match &self.original_index_by_id {
            None => Some(index),
            Some(order) => order.get(&id).copied(),
        }
    }
}

#[derive(Clone, Copy)]
struct LayerHit {
    start: f32,
    end: f32,
    ink: bool,
    origin: usize,
}

impl LayerHit {
    // Ink is composited above highlights. Within each pass, page order wins.
    fn order(self) -> (bool, usize) {
        (self.ink, self.origin)
    }

    fn next_visible(hits: &[Self], cursor: f32) -> Option<Self> {
        let start = hits.iter()
            .filter(|h| h.end > cursor)
            .map(|h| h.start.max(cursor))
            .min_by(f32::total_cmp)?;
        let top = hits.iter()
            .filter(|h| h.start <= start && start < h.end)
            .max_by_key(|h| h.order())?;
        let end = hits.iter()
            .filter(|h| h.order() > top.order() && h.start > start)
            .fold(top.end, |end, h| end.min(h.start));
        Some(Self { start, end, ..*top })
    }
}

#[derive(Default)]
struct LassoState {
    outline: Vec<NotatorPoint2D>,
    selected_ids: Vec<u64>,
    pending_dx: f32,
    pending_dy: f32,
    transform_origin: Option<Vec<CommittedStroke>>,
    outline_origin: Option<Vec<NotatorPoint2D>>,
}

const MAX_NEIGHBOR_CACHE_PAGES: usize = 4;

pub struct PageDocument {
    pub page_id: String,
    pub strokes: Vec<CommittedStroke>,
    pub stroke_index_by_id: HashMap<u64, usize>,
    pub spatial: SpatialIndex,
    undo_stack: Vec<UndoCommand>,
    redo_stack: Vec<UndoCommand>,
    pub dirty: bool,
    last_enqueued_gen: u64,
    base_blob_hash: Option<String>,
    conflict_redirect_page_id: Option<String>,
    next_stroke_id: u64,
}

impl PageDocument {
    fn from_stored(page_id: String, stored: Vec<StoredStroke>, base_blob_hash: Option<String>) -> Self {
        let mut strokes = Vec::with_capacity(stored.len());
        let mut stroke_index_by_id = HashMap::with_capacity(stored.len());
        let mut spatial = SpatialIndex::new();
        let mut max_id = 0u64;
        for s in stored {
            max_id = max_id.max(s.id);
            let committed = CommittedStroke::new(s.id, s.style, s.points);
            spatial.insert(committed.id, committed.bounds);
            let idx = strokes.len();
            stroke_index_by_id.insert(committed.id, idx);
            strokes.push(committed);
        }
        Self {
            page_id,
            strokes,
            stroke_index_by_id,
            spatial,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
            dirty: false,
            last_enqueued_gen: 0,
            base_blob_hash,
            conflict_redirect_page_id: None,
            next_stroke_id: max_id + 1,
        }
    }

    fn alloc_id(&mut self) -> u64 {
        let id = self.next_stroke_id;
        self.next_stroke_id += 1;
        id
    }

    fn push_stroke(&mut self, committed: CommittedStroke) {
        let idx = self.strokes.len();
        self.spatial.insert(committed.id, committed.bounds);
        self.stroke_index_by_id.insert(committed.id, idx);
        self.strokes.push(committed);
    }

    fn translate_strokes(&mut self, ids: &[u64], dx: f32, dy: f32) -> NotatorRect {
        let mut dirty = NotatorRect::EMPTY;
        for id in ids {
            if let Some(&idx) = self.stroke_index_by_id.get(id)
                && let Some(st) = self.strokes.get_mut(idx)
            {
                dirty = dirty.union(st.bounds);
                st.translate(dx, dy);
                dirty = dirty.union(st.bounds);
                self.spatial.insert(st.id, st.bounds);
            }
        }
        dirty
    }

    fn rebuild_stroke_index(&mut self) {
        self.stroke_index_by_id.clear();
        self.stroke_index_by_id.reserve(self.strokes.len());
        for (idx, st) in self.strokes.iter().enumerate() {
            self.stroke_index_by_id.insert(st.id, idx);
        }
    }

    fn rebuild_spatial(&mut self) {
        self.spatial.clear();
        for s in &self.strokes {
            self.spatial.insert(s.id, s.bounds);
        }
    }

    fn snapshot_strokes(&self, eraser: Option<&ActiveEraserGesture>) -> Vec<SnapshotStroke> {
        // A save can land between touches. Reassemble the committed page from the same
        // originals used for cancellation, without cloning points or changing the preview.
        if let Some(gesture) = eraser
            && let Some(order) = &gesture.original_index_by_id
        {
            let mut strokes = Vec::with_capacity(order.len());
            strokes.extend(
                self.strokes
                    .iter()
                    .filter(|s| order.contains_key(&s.id))
                    .chain(gesture.removed.iter().map(|(_, s)| s))
                    .map(CommittedStroke::to_snapshot),
            );
            strokes.sort_unstable_by_key(|s| order[&s.id]);
            return strokes;
        }
        self.strokes.iter().map(CommittedStroke::to_snapshot).collect()
    }

    fn encode_blob(&self) -> Vec<u8> {
        encode_page_snapshot(&self.snapshot_strokes(None))
    }

    const MAX_UNDO_DEPTH: usize = 100;

    fn push_undo(&mut self, cmd: UndoCommand) {
        if self.undo_stack.len() >= Self::MAX_UNDO_DEPTH {
            self.undo_stack.remove(0);
        }
        self.undo_stack.push(cmd);
        self.redo_stack.clear();
        self.dirty = true;
    }

    fn stroke_bounds_for_window(points: &[StrokePoint], idx: usize, width_pt: f32) -> NotatorRect {
        let start = idx.saturating_sub(2);
        let end = (idx + 6).min(points.len().saturating_sub(1));
        let mut r = NotatorRect::EMPTY;
        for p in &points[start..=end] {
            r.include_point(p.x, p.y);
        }
        r.expand(width_pt.max(2.0) * 2.2 + 4.0)
    }
}

#[derive(Serialize)]
struct ExportPoint {
    x: f32,
    y: f32,
    w: f32,
}

#[derive(Serialize)]
struct ExportStroke {
    tool: u32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    width_pt: f32,
    is_highlighter: bool,
    points: Vec<ExportPoint>,
}

#[derive(Serialize)]
struct ExportPage {
    page_id: String,
    width_pt: f32,
    height_pt: f32,
    surface: u32,
    template: u32,
    pdf_asset_id: Option<String>,
    pdf_page_index: Option<i32>,
    right_margin_pt: f32,
    strokes: Vec<ExportStroke>,
}

fn query_doc_rect_vertices(
    page: &PageDocument,
    rect: NotatorRect,
    pass: NotatorRenderPass,
    spatial_scratch_ids: &mut Vec<u64>,
    z_order_scratch_indices: &mut Vec<usize>,
    out_vertices: &mut Vec<NotatorInkVertex>,
) {
    page.spatial.query_rect_into(rect, spatial_scratch_ids);
    if spatial_scratch_ids.is_empty() {
        return;
    }
    z_order_scratch_indices.clear();
    for id in spatial_scratch_ids.iter() {
        if let Some(&idx) = page.stroke_index_by_id.get(id) {
            z_order_scratch_indices.push(idx);
        }
    }
    z_order_scratch_indices.sort_unstable();
    for &idx in z_order_scratch_indices.iter() {
        let st = &page.strokes[idx];
        if !st.bounds.intersects(rect) {
            continue;
        }
        let include = match pass {
            NotatorRenderPass::Highlighter => st.style.tool.is_highlighter(),
            NotatorRenderPass::Ink => !st.style.tool.is_highlighter(),
            NotatorRenderPass::All => true,
        };
        if include {
            out_vertices.extend_from_slice(&st.vertices);
        }
    }
}

pub struct NotatorEngine {
    storage: Storage,
    writer: Option<BackgroundPageWriter>,
    next_save_gen: u64,
    brush: NotatorBrushConfig,
    page: Option<PageDocument>,
    neighbor_pages: Vec<PageDocument>,
    active_ink: Option<ActiveInkStroke>,
    active_eraser: Option<ActiveEraserGesture>,
    lasso: LassoState,
    lasso_clipboard: Vec<CommittedStroke>,
    predicted_vertices: Vec<NotatorInkVertex>,
    predicted_bounds: NotatorRect,
    pred_points_scratch: Vec<StrokePoint>,
    pred_tail_scratch: PredictedTailScratch,
    scribble_targets: HashSet<u64>,
    scribble_highlight_vertices: Vec<NotatorInkVertex>,
    query_scratch_vertices: Vec<NotatorInkVertex>,
    hover_scratch_vertices: Vec<NotatorInkVertex>,
    thumb_scratch_vertices: Vec<NotatorInkVertex>,
    spatial_scratch_ids: Vec<u64>,
    layer_hits: Vec<LayerHit>,
    z_order_scratch_indices: Vec<usize>,
    last_error: Option<String>,
}

impl NotatorEngine {
    pub fn new(db_path: &str) -> Result<Self, String> {
        let storage = Storage::open(db_path)?;
        let writer = if is_in_memory_db_path(db_path) {
            None
        } else {
            Some(BackgroundPageWriter::spawn(db_path)?)
        };
        Ok(Self {
            storage,
            writer,
            next_save_gen: 0,
            brush: NotatorBrushConfig::default(),
            page: None,
            neighbor_pages: Vec::with_capacity(MAX_NEIGHBOR_CACHE_PAGES),
            active_ink: None,
            active_eraser: None,
            lasso: LassoState::default(),
            lasso_clipboard: Vec::new(),
            predicted_vertices: Vec::with_capacity(128),
            predicted_bounds: NotatorRect::EMPTY,
            pred_points_scratch: Vec::with_capacity(8),
            pred_tail_scratch: PredictedTailScratch::new(),
            scribble_targets: HashSet::with_capacity(64),
            scribble_highlight_vertices: Vec::with_capacity(512),
            query_scratch_vertices: Vec::new(),
            hover_scratch_vertices: Vec::new(),
            thumb_scratch_vertices: Vec::new(),
            spatial_scratch_ids: Vec::with_capacity(64),
            layer_hits: Vec::with_capacity(64),
            z_order_scratch_indices: Vec::with_capacity(64),
            last_error: None,
        })
    }

    pub fn set_error(&mut self, err: impl Into<String>) {
        self.last_error = Some(err.into());
    }

    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    fn clear_error(&mut self) {
        self.last_error = None;
    }

    // ---- Library CRUD ----

    pub fn create_folder(&mut self, name: &str) -> Result<FolderInfo, String> {
        self.clear_error();
        self.storage.create_folder(name)
    }

    pub fn rename_folder(&mut self, id: &str, name: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.rename_folder(id, name)
    }

    pub fn delete_folder(&mut self, id: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.delete_folder(id)
    }

    pub fn list_folders(&mut self) -> Result<Vec<FolderInfo>, String> {
        self.clear_error();
        self.storage.list_folders()
    }

    pub fn create_tag(&mut self, name: &str) -> Result<TagInfo, String> {
        self.clear_error();
        self.storage.create_tag(name)
    }

    pub fn delete_tag(&mut self, id: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.delete_tag(id)
    }

    pub fn list_tags(&mut self) -> Result<Vec<TagInfo>, String> {
        self.clear_error();
        self.storage.list_tags()
    }

    pub fn add_notebook_tag(&mut self, nb_id: &str, tag_id: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.add_notebook_tag(nb_id, tag_id)
    }

    pub fn remove_notebook_tag(&mut self, nb_id: &str, tag_id: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.remove_notebook_tag(nb_id, tag_id)
    }

    pub fn create_notebook(
        &mut self,
        title: &str,
        folder_id: Option<&str>,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<NotebookSummary, String> {
        self.clear_error();
        self.storage
            .create_notebook(title, folder_id, surface, template)
    }

    pub fn create_notebook_with_size(
        &mut self,
        title: &str,
        folder_id: Option<&str>,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
    ) -> Result<NotebookSummary, String> {
        self.clear_error();
        self.storage.create_notebook_with_size(
            title,
            folder_id,
            surface,
            template,
            width_pt,
            height_pt,
        )
    }

    pub fn list_notebooks(
        &mut self,
        folder_id: Option<&str>,
        tag_id: Option<&str>,
        pinned_only: bool,
        search: Option<&str>,
    ) -> Result<Vec<NotebookSummary>, String> {
        self.clear_error();
        self.storage
            .list_notebooks(folder_id, tag_id, pinned_only, search)
    }

    pub fn get_notebook(&mut self, id: &str) -> Result<Option<NotebookDetail>, String> {
        self.clear_error();
        self.storage.get_notebook(id)
    }

    pub fn rename_notebook(&mut self, id: &str, title: &str) -> Result<bool, String> {
        self.clear_error();
        self.storage.rename_notebook(id, title)
    }

    pub fn set_notebook_pinned(&mut self, id: &str, pinned: bool) -> Result<bool, String> {
        self.clear_error();
        self.storage.set_notebook_pinned(id, pinned)
    }

    pub fn move_notebook_folder(&mut self, id: &str, folder_id: Option<&str>) -> Result<bool, String> {
        self.clear_error();
        self.storage.move_notebook_folder(id, folder_id)
    }

    pub fn duplicate_notebook(&mut self, id: &str) -> Result<NotebookSummary, String> {
        self.clear_error();
        self.flush_saves()?;
        self.storage.duplicate_notebook(id)
    }

    pub fn delete_notebook(&mut self, id: &str) -> Result<bool, String> {
        self.clear_error();
        if let Ok(pages) = self.storage.list_pages(id) {
            let nb_page_ids: HashSet<String> = pages.into_iter().map(|p| p.id).collect();
            self.neighbor_pages
                .retain(|p| !nb_page_ids.contains(&p.page_id));
            if self
                .page
                .as_ref()
                .is_some_and(|p| nb_page_ids.contains(&p.page_id))
            {
                self.page = None;
                self.reset_ephemeral_state();
            }
            for pid in &nb_page_ids {
                self.cancel_page_saves(pid);
            }
        } else if let Some(ref page) = self.page
            && let Ok(Some(info)) = self.storage.get_page_info(&page.page_id)
            && info.notebook_id == id
        {
            let pid = page.page_id.clone();
            self.page = None;
            self.reset_ephemeral_state();
            self.cancel_page_saves(&pid);
        }
        self.storage.delete_notebook(id)
    }

    pub fn add_page(
        &mut self,
        notebook_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
    ) -> Result<PageInfo, String> {
        self.clear_error();
        self.storage
            .add_page(notebook_id, surface, template, width_pt, height_pt)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_page_with_pdf(
        &mut self,
        notebook_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
        pdf_asset_id: Option<&str>,
        pdf_page_index: Option<i32>,
    ) -> Result<PageInfo, String> {
        self.clear_error();
        self.storage.add_page_with_pdf(
            notebook_id,
            surface,
            template,
            width_pt,
            height_pt,
            pdf_asset_id,
            pdf_page_index,
        )
    }

    pub fn delete_page(&mut self, page_id: &str) -> Result<bool, String> {
        self.clear_error();
        self.neighbor_pages.retain(|p| p.page_id != page_id);
        if self.page.as_ref().is_some_and(|p| p.page_id == page_id) {
            self.page = None;
            self.reset_ephemeral_state();
        }
        self.cancel_page_saves(page_id);
        self.storage.delete_page(page_id)
    }

    pub fn extend_right_margin(&mut self, page_id: &str, margin_pt: f32) -> Result<bool, String> {
        self.clear_error();
        self.storage.extend_right_margin(page_id, margin_pt)
    }

    pub fn set_notebook_appearance(
        &mut self,
        notebook_id: &str,
        surface: Option<NotatorPaperSurface>,
        template: Option<NotatorPaperTemplate>,
    ) -> Result<bool, String> {
        self.flush_saves()?;
        self.storage.set_notebook_appearance(notebook_id, surface, template)
    }

    pub fn set_page_appearance(
        &mut self,
        page_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<bool, String> {
        self.clear_error();
        self.flush_page_for_barrier(page_id)?;
        self.neighbor_pages.retain(|p| p.page_id != page_id);
        self.storage.set_page_appearance(page_id, surface, template)
    }

    pub fn set_page_pdf_background(
        &mut self,
        page_id: &str,
        pdf_asset_id: Option<&str>,
        pdf_page_index: Option<i32>,
    ) -> Result<bool, String> {
        self.clear_error();
        self.flush_page_for_barrier(page_id)?;
        self.neighbor_pages.retain(|p| p.page_id != page_id);
        self.storage
            .set_page_pdf_background(page_id, pdf_asset_id, pdf_page_index)
    }

    pub fn get_page_info(&mut self, page_id: &str) -> Result<Option<PageInfo>, String> {
        self.clear_error();
        self.storage.get_page_info(page_id)
    }

    fn alloc_save_generation(&mut self) -> u64 {
        self.next_save_gen = self.next_save_gen.wrapping_add(1).max(1);
        self.next_save_gen
    }

    fn cancel_page_saves(&mut self, page_id: &str) {
        let cancel_gen = self.alloc_save_generation();
        if let Some(ref writer) = self.writer {
            writer.cancel_page(page_id, cancel_gen);
        }
    }

    fn enqueue_page_doc(
        storage: &Storage,
        writer: Option<&BackgroundPageWriter>,
        next_save_gen: &mut u64,
        page: &mut PageDocument,
        eraser: Option<&ActiveEraserGesture>,
    ) -> Result<bool, String> {
        let needs_retry = page.last_enqueued_gen > 0
            && writer.is_some_and(|w| w.has_failed_generation(&page.page_id, page.last_enqueued_gen));

        if !page.dirty && !needs_retry {
            return Ok(true);
        }

        let strokes = page.snapshot_strokes(eraser);
        if let Some(writer) = writer {
            *next_save_gen = next_save_gen.wrapping_add(1).max(1);
            let generation = *next_save_gen;
            let job = PageSaveJob {
                page_id: page.page_id.clone(),
                generation,
                strokes,
            };
            writer.enqueue(job)?;
            page.dirty = false;
            page.last_enqueued_gen = generation;
            Ok(true)
        } else {
            let blob = encode_page_snapshot(&strokes);
            let target_id = page
                .conflict_redirect_page_id
                .as_deref()
                .unwrap_or(&page.page_id);
            let outcome =
                storage.save_page_blob_checked(target_id, &blob, page.base_blob_hash.as_deref())?;
            if outcome.changed {
                page.dirty = false;
                if let Some(conflict_id) = outcome.conflict_copy_page_id {
                    page.conflict_redirect_page_id = Some(conflict_id);
                }
                if let Some(hash) = outcome.new_blob_hash {
                    page.base_blob_hash = Some(hash);
                }
            }
            Ok(outcome.changed)
        }
    }

    fn enqueue_all_dirty_pages(&mut self) -> Result<(), String> {
        if let Some(ref mut page) = self.page {
            Self::enqueue_page_doc(
                &self.storage,
                self.writer.as_ref(),
                &mut self.next_save_gen,
                page,
                self.active_eraser.as_ref(),
            )?;
        }
        for neighbor in &mut self.neighbor_pages {
            Self::enqueue_page_doc(
                &self.storage,
                self.writer.as_ref(),
                &mut self.next_save_gen,
                neighbor,
                None,
            )?;
        }
        Ok(())
    }

    fn flush_page_if_pending(&mut self, page_id: &str) -> Result<Option<bool>, String> {
        if let Some(ref writer) = self.writer
            && writer.is_page_pending_or_in_flight(page_id)
        {
            return writer.flush_page(page_id);
        }
        Ok(None)
    }

    fn flush_page_for_barrier(&mut self, page_id: &str) -> Result<Option<bool>, String> {
        if let Some(ref mut page) = self.page
            && page.page_id == page_id
        {
            Self::enqueue_page_doc(
                &self.storage,
                self.writer.as_ref(),
                &mut self.next_save_gen,
                page,
                self.active_eraser.as_ref(),
            )?;
        }
        for neighbor in &mut self.neighbor_pages {
            if neighbor.page_id == page_id {
                Self::enqueue_page_doc(
                    &self.storage,
                    self.writer.as_ref(),
                    &mut self.next_save_gen,
                    neighbor,
                    None,
                )?;
            }
        }
        if let Some(ref writer) = self.writer {
            return writer.flush_page(page_id);
        }
        Ok(Some(true))
    }

    fn page_has_failed_save(&self, page: &PageDocument) -> bool {
        page.last_enqueued_gen > 0
            && self
                .writer
                .as_ref()
                .is_some_and(|w| w.has_failed_generation(&page.page_id, page.last_enqueued_gen))
    }

    fn insert_neighbor_page(&mut self, doc: PageDocument) {
        self.neighbor_pages.retain(|p| p.page_id != doc.page_id);
        self.neighbor_pages.push(doc);
        while self.neighbor_pages.len() > MAX_NEIGHBOR_CACHE_PAGES {
            // Prefer keeping pages with unrecovered save failures in RAM so a later flush can retry them.
            let evict_idx = self
                .neighbor_pages
                .iter()
                .position(|p| !self.page_has_failed_save(p))
                .unwrap_or(0);
            let mut evicted = self.neighbor_pages.remove(evict_idx);
            let _ = Self::enqueue_page_doc(
                &self.storage,
                self.writer.as_ref(),
                &mut self.next_save_gen,
                &mut evicted,
                None,
            );
        }
    }

    pub fn open_page(&mut self, page_id: &str) -> Result<bool, String> {
        self.clear_error();
        if self.page.as_ref().is_some_and(|p| p.page_id == page_id) {
            if self.query_scratch_vertices.capacity() > 16_384 {
                self.query_scratch_vertices.clear();
                self.query_scratch_vertices.shrink_to(16_384);
            }
            return Ok(true);
        }
        let _ = self.enqueue_active_page_save()?;

        let next_page = if let Some(pos) = self
            .neighbor_pages
            .iter()
            .position(|p| p.page_id == page_id)
        {
            let doc = self.neighbor_pages.remove(pos);
            if let Some(ref writer) = self.writer
                && let Some(ref hash) = doc.base_blob_hash
            {
                writer.set_base_blob_hash_if_absent(page_id, hash.clone());
            }
            doc
        } else {
            // Wait for any pending/in-flight background write for this page before reading from SQLite,
            // without permanently locking out reopening an already-evicted page whose earlier write failed.
            self.flush_page_if_pending(page_id)?;
            let blob = self.storage.load_page_blob(page_id)?;
            let blob_hash = crate::sync::sha256_hex(&blob);
            let stored = decode_page_strokes(&blob)?;
            if let Some(ref writer) = self.writer {
                writer.set_base_blob_hash(page_id, blob_hash.clone());
            }
            PageDocument::from_stored(page_id.to_string(), stored, Some(blob_hash))
        };

        self.reset_ephemeral_state();
        if let Some(prev_page) = self.page.replace(next_page) {
            self.insert_neighbor_page(prev_page);
        }
        Ok(true)
    }

    /// Captures a cheap immutable snapshot of the active page and hands it to the
    /// background serial SQLite writer without blocking on encoding or disk I/O
    /// (preserves synchronous writes for `:memory:` databases).
    pub fn enqueue_active_page_save(&mut self) -> Result<bool, String> {
        self.clear_error();
        let Some(ref mut page) = self.page else {
            return Ok(false);
        };
        Self::enqueue_page_doc(
            &self.storage,
            self.writer.as_ref(),
            &mut self.next_save_gen,
            page,
            self.active_eraser.as_ref(),
        )
    }

    /// Durably saves the active page (blocking barrier until committed to SQLite).
    pub fn save_active_page(&mut self) -> Result<bool, String> {
        self.clear_error();
        let Some(ref mut page) = self.page else {
            return Ok(false);
        };
        let page_id = page.page_id.clone();
        let enqueued_ok = Self::enqueue_page_doc(
            &self.storage,
            self.writer.as_ref(),
            &mut self.next_save_gen,
            page,
            self.active_eraser.as_ref(),
        )?;
        if let Some(ref writer) = self.writer {
            let changed = writer.flush_page(&page_id)?;
            Ok(changed.unwrap_or(enqueued_ok))
        } else {
            Ok(enqueued_ok)
        }
    }

    /// Global flush barrier: enqueues any dirty pages and waits until all queued
    /// and in-flight background SQLite writes complete, propagating any write error.
    pub fn flush_saves(&mut self) -> Result<(), String> {
        self.clear_error();
        self.enqueue_all_dirty_pages()?;
        if let Some(ref writer) = self.writer {
            writer.flush_all()?;
        }
        Ok(())
    }

    pub fn has_pending_saves(&self) -> bool {
        if self
            .page
            .as_ref()
            .is_some_and(|p| p.dirty || self.page_has_failed_save(p))
        {
            return true;
        }
        if self
            .neighbor_pages
            .iter()
            .any(|p| p.dirty || self.page_has_failed_save(p))
        {
            return true;
        }
        self.writer.as_ref().is_some_and(BackgroundPageWriter::has_pending)
    }

    pub fn last_save_error(&self) -> Option<String> {
        self.writer
            .as_ref()
            .and_then(BackgroundPageWriter::last_error)
    }

    /// Flushes all dirty/queued page writes and checkpoints the SQLite WAL cleanly.
    pub fn checkpoint_storage(&mut self) -> Result<(), String> {
        self.flush_saves()?;
        self.storage.checkpoint_wal()
    }

    /// Returns all distinct non-empty `pdf_asset_id` values currently referenced by any page.
    pub fn referenced_pdf_asset_ids(&mut self) -> Result<Vec<String>, String> {
        self.clear_error();
        self.storage.referenced_pdf_asset_ids()
    }

    /// Evicts `page_id` from the neighbor cache and, if it is the currently open page with no
    /// active ink/eraser gesture AND no unsaved local edits, reloads its strokes from SQLite
    /// so sibling windows stay in sync without discarding unsaved local strokes.
    pub fn reload_cached_page(&mut self, page_id: &str) -> Result<bool, String> {
        self.clear_error();
        let writer = self.writer.as_ref();
        self.neighbor_pages.retain(|p| {
            p.page_id != page_id
                || p.dirty
                || (p.last_enqueued_gen > 0
                    && writer.is_some_and(|w| w.has_failed_generation(&p.page_id, p.last_enqueued_gen)))
        });
        let Some(ref open_page) = self.page else {
            return Ok(false);
        };
        if open_page.page_id != page_id
            || self.active_ink.is_some()
            || self.active_eraser.is_some()
            || open_page.dirty
            || self.page_has_failed_save(open_page)
        {
            return Ok(false);
        }
        self.flush_page_if_pending(page_id)?;
        let blob = self.storage.load_page_blob(page_id)?;
        let blob_hash = crate::sync::sha256_hex(&blob);
        let stored = decode_page_strokes(&blob)?;
        if let Some(ref writer) = self.writer {
            writer.set_base_blob_hash(page_id, blob_hash.clone());
        }
        self.reset_ephemeral_state();
        self.page = Some(PageDocument::from_stored(page_id.to_string(), stored, Some(blob_hash)));
        Ok(true)
    }

    // ---- CloudKit Sync Engine Facade ----

    pub fn set_notebook_auto_blank(&mut self, notebook_id: &str, is_auto_blank: bool) -> Result<bool, String> {
        self.clear_error();
        self.storage.set_notebook_auto_blank(notebook_id, is_auto_blank)
    }

    pub fn upsert_pdf_asset(
        &mut self,
        asset_id: &str,
        sha256: &str,
        byte_size: i64,
        page_count: i32,
        local_state: i32,
    ) -> Result<(), String> {
        self.clear_error();
        self.storage
            .upsert_pdf_asset(asset_id, sha256, byte_size, page_count, local_state)
    }

    pub fn set_pdf_asset_local_state(&mut self, asset_id: &str, local_state: i32) -> Result<bool, String> {
        self.clear_error();
        self.storage.set_pdf_asset_local_state(asset_id, local_state)
    }

    pub fn list_pdf_assets(&mut self) -> Result<Vec<crate::sync::PdfAssetRecord>, String> {
        self.clear_error();
        self.storage.list_pdf_assets()
    }

    pub fn upsert_scratch_sheet(
        &mut self,
        notebook_id: &str,
        width_pt: f32,
        height_pt: f32,
        strokes_blob: &[u8],
    ) -> Result<(), String> {
        self.clear_error();
        self.storage
            .upsert_scratch_sheet(notebook_id, width_pt, height_pt, strokes_blob)
    }

    pub fn get_scratch_sheet_blob(&mut self, notebook_id: &str) -> Result<Option<Vec<u8>>, String> {
        self.clear_error();
        self.storage.get_scratch_sheet_blob(notebook_id)
    }

    pub fn sync_set_state(&mut self, key: &str, value: &[u8]) -> Result<(), String> {
        self.clear_error();
        self.storage.sync_set_state(key, value)
    }

    pub fn sync_get_state(&mut self, key: &str) -> Result<Option<Vec<u8>>, String> {
        self.clear_error();
        self.storage.sync_get_state(key)
    }

    pub fn sync_pending_changes(&mut self, limit: u32) -> Result<Vec<crate::sync::PendingSyncChange>, String> {
        self.clear_error();
        self.flush_saves()?;
        self.storage.sync_pending_changes(limit)
    }

    pub fn sync_read_record_blob(
        &mut self,
        record_type: &str,
        record_id: &str,
    ) -> Result<Option<Vec<u8>>, String> {
        self.clear_error();
        if record_type == "Page" {
            self.flush_page_if_pending(record_id)?;
        }
        self.storage.sync_read_record_blob(record_type, record_id)
    }

    pub fn sync_read_system_fields(
        &mut self,
        record_type: &str,
        record_id: &str,
    ) -> Result<Option<Vec<u8>>, String> {
        self.clear_error();
        self.storage.sync_read_system_fields(record_type, record_id)
    }

    pub fn sync_mark_pushed(
        &mut self,
        record_type: &str,
        record_id: &str,
        pushed_local_revision: u64,
        pushed_blob_hash: Option<&str>,
        system_fields: Option<&[u8]>,
    ) -> Result<bool, String> {
        self.clear_error();
        self.storage.sync_mark_pushed(
            record_type,
            record_id,
            pushed_local_revision,
            pushed_blob_hash,
            system_fields,
        )
    }

    pub fn sync_apply_remote_batch(
        &mut self,
        changes: &[crate::sync::RemoteSyncChange],
        blobs: &[&[u8]],
    ) -> Result<crate::sync::SyncApplySummary, String> {
        self.clear_error();
        self.flush_saves()?;
        let summary = self.storage.sync_apply_remote_batch(changes, blobs)?;
        for page_id in &summary.affected_page_ids {
            let writer = self.writer.as_ref();
            self.neighbor_pages.retain(|p| {
                p.page_id != *page_id
                    || p.dirty
                    || (p.last_enqueued_gen > 0
                        && writer.is_some_and(|w| w.has_failed_generation(&p.page_id, p.last_enqueued_gen)))
            });
            if self
                .page
                .as_ref()
                .is_some_and(|p| p.page_id == *page_id && !p.dirty && !self.page_has_failed_save(p))
                && self.active_ink.is_none()
                && self.active_eraser.is_none()
            {
                if let Ok(blob) = self.storage.load_page_blob(page_id)
                    && let Ok(stored) = decode_page_strokes(&blob)
                {
                    let blob_hash = crate::sync::sha256_hex(&blob);
                    if let Some(ref writer) = self.writer {
                        writer.set_base_blob_hash(page_id, blob_hash.clone());
                    }
                    self.reset_ephemeral_state();
                    self.page = Some(PageDocument::from_stored(page_id.clone(), stored, Some(blob_hash)));
                } else {
                    self.page = None;
                    self.reset_ephemeral_state();
                }
            }
        }
        Ok(summary)
    }

    pub fn sync_reset_cloud_metadata(&mut self, mark_all_dirty: bool) -> Result<(), String> {
        self.clear_error();
        self.flush_saves()?;
        self.storage.sync_reset_cloud_metadata(mark_all_dirty)
    }

    fn reset_ephemeral_state(&mut self) {
        self.active_ink = None;
        self.rollback_active_eraser();
        self.lasso = LassoState::default();
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_targets.clear();
        self.scribble_highlight_vertices.clear();
        // Shrink oversized scratch buffers on page switch / close so dense pages
        // never pin multi-MB transient buffers forever.
        self.query_scratch_vertices.clear();
        if self.query_scratch_vertices.capacity() > 16_384 {
            self.query_scratch_vertices.shrink_to(16_384);
        }
        self.thumb_scratch_vertices.clear();
        if self.thumb_scratch_vertices.capacity() > 4_096 {
            self.thumb_scratch_vertices.shrink_to(4_096);
        }
        self.hover_scratch_vertices.clear();
        if self.hover_scratch_vertices.capacity() > 4_096 {
            self.hover_scratch_vertices.shrink_to(4_096);
        }
        if self.scribble_highlight_vertices.capacity() > 4_096 {
            self.scribble_highlight_vertices.shrink_to(4_096);
        }
        if self.predicted_vertices.capacity() > 1_024 {
            self.predicted_vertices.shrink_to(1_024);
        }
        self.layer_hits.clear();
        self.layer_hits.shrink_to(256);
        self.pred_tail_scratch.shrink_if_oversized();
    }

    // ---- Brush & 240Hz Ink Pipeline ----

    pub fn set_brush(&mut self, brush: NotatorBrushConfig) {
        self.brush = brush;
        if brush.tool != NotatorToolKind::Lasso {
            self.lasso.outline.clear();
        }
    }

    pub fn stroke_begin(&mut self, sample: NotatorInputSample) -> NotatorStrokeUpdateResult {
        self.stroke_begin_at_zoom(sample, 1.0)
    }

    pub fn stroke_begin_at_zoom(&mut self, sample: NotatorInputSample, zoom: f32) -> NotatorStrokeUpdateResult {
        let rollback_dirty = self.rollback_active_eraser();
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_targets.clear();
        self.scribble_highlight_vertices.clear();

        let mut result = match self.brush.tool {
            NotatorToolKind::EraserStroke | NotatorToolKind::EraserPrecision | NotatorToolKind::EraserLayer => {
                self.active_ink = None;
                let saved_next_stroke_id = self.page.as_ref().map_or(1, |p| p.next_stroke_id);
                self.active_eraser = Some(ActiveEraserGesture {
                    last_center: (sample.x, sample.y),
                    removed: Vec::new(),
                    fragment_origins: HashMap::new(),
                    original_index_by_id: None,
                    dirty_rect: NotatorRect::EMPTY,
                    saved_next_stroke_id,
                });
                let dirty = self.apply_eraser_at(sample.x, sample.y);
                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    committed_changed: u8::from(!dirty.is_empty()),
                    ..Default::default()
                }
            }
            NotatorToolKind::Lasso => {
                self.active_ink = None;
                self.lasso.outline.clear();
                self.lasso.selected_ids.clear();
                self.lasso.pending_dx = 0.0;
                self.lasso.pending_dy = 0.0;
                self.lasso.transform_origin = None;
                self.lasso.outline_origin = None;
                self.lasso.outline.push(NotatorPoint2D::new(sample.x, sample.y));
                NotatorStrokeUpdateResult {
                    dirty_rect: NotatorRect::from_point(sample.x, sample.y, 4.0),
                    ..Default::default()
                }
            }
            _ => {
                let mut style = StrokeStyle::from(self.brush);
                let zoom = if zoom.is_finite() { zoom.clamp(0.1, 8.75) } else { 1.0 };
                style.density = ((zoom - 1.0) * 4.0).round() as u8;
                let smoothing = self.brush.smoothing.clamp(0.0, 1.0);
                let mut filter = StrokeFilter::new(smoothing);
                filter.zoom = zoom;
                if style.pen_v2
                    || matches!(style.tool, NotatorToolKind::Monoline | NotatorToolKind::Pencil)
                {
                    filter.enable_pen_response();
                }
                let pt = filter.filter_sample(sample);
                let mut points = Vec::with_capacity(64);
                points.push(pt);
                let mut raw_points = Vec::with_capacity(64);
                raw_points.push(pt);
                let tess = IncrementalTessellator::new(style, pt);
                let active_count = tess.vertices().len() as u32;
                let dirty = tess.bounds();
                self.active_ink = Some(ActiveInkStroke {
                    style,
                    smoothing,
                    filter,
                    points,
                    raw_tail: RawTailXY::new((sample.x, sample.y)),
                    raw_points,
                    live_smoothed: false,
                    tess,
                    snapped: None,
                    snap_options: ShapeSnapOptions::default(),
                });
                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    active_vertex_count: active_count,
                    ..Default::default()
                }
            }
        };
        if !rollback_dirty.is_empty() {
            result.dirty_rect = result.dirty_rect.union(rollback_dirty);
            result.committed_changed = 1;
        }
        result
    }

    pub fn stroke_append(&mut self, samples: &[NotatorInputSample]) -> NotatorStrokeUpdateResult {
        if samples.is_empty() {
            return NotatorStrokeUpdateResult::default();
        }
        // Clear old predicted tail since real samples have arrived.
        let prev_pred_bounds = self.predicted_bounds;
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;

        match self.brush.tool {
            NotatorToolKind::EraserStroke | NotatorToolKind::EraserPrecision | NotatorToolKind::EraserLayer => {
                let mut erase_dirty = NotatorRect::EMPTY;
                for s in samples {
                    erase_dirty = erase_dirty.union(self.apply_eraser_at(s.x, s.y));
                }
                NotatorStrokeUpdateResult {
                    dirty_rect: prev_pred_bounds.union(erase_dirty),
                    committed_changed: u8::from(!erase_dirty.is_empty()),
                    ..Default::default()
                }
            }
            NotatorToolKind::Lasso => {
                let mut dirty = NotatorRect::EMPTY;
                for s in samples {
                    let pt = NotatorPoint2D::new(s.x, s.y);
                    if self.lasso.outline.last().is_none_or(|prev| {
                        let dx = prev.x - pt.x;
                        let dy = prev.y - pt.y;
                        dx * dx + dy * dy >= 4.0
                    }) {
                        self.lasso.outline.push(pt);
                        dirty.include_point(pt.x, pt.y);
                    }
                }
                NotatorStrokeUpdateResult {
                    dirty_rect: dirty.expand(4.0),
                    ..Default::default()
                }
            }
            _ => {
                let Some(active) = self.active_ink.as_mut() else {
                    return NotatorStrokeUpdateResult::default();
                };
                let old_bounds = active.tess.bounds();

                // If the stroke already snapped via Hold-to-Snap, dragging adjusts the shape live!
                if let Some(ref mut snapped) = active.snapped {
                    let last = *samples.last().unwrap();
                    adjust_snapped_shape_with_options(snapped, last.x, last.y, active.snap_options);
                    active.points = snapped.points.clone();
                    active.raw_points = active.points.clone();
                    active.live_smoothed = false;
                    active.tess.reset_and_rebuild(&active.points);
                    return NotatorStrokeUpdateResult {
                        dirty_rect: old_bounds
                            .union(active.tess.bounds())
                            .union(prev_pred_bounds),
                        active_vertex_count: active.tess.vertices().len() as u32,
                        snapped_shape: snapped.kind,
                        ..Default::default()
                    };
                }

                let mut segment_dirty = prev_pred_bounds;
                let style = active.style;
                let old_raw_len = active.points.len();
                let previous_contact = active.raw_tail.latest();
                let stabilize = active.smoothing > 1e-3 && style.tool.is_ink_tool() && !style.tool.is_highlighter();
                let mut rebuild_from = old_raw_len;
                for &s in samples {
                    active.raw_tail.push((s.x, s.y));
                    let pt = active.filter.filter_sample(s);
                    segment_dirty.include_point(pt.x, pt.y);
                    active.points.push(pt);
                    active.raw_points.push(pt);
                    if stabilize && let Some((x, y)) = active.raw_tail.confirmed_corner(active.filter.zoom) {
                        let idx = active.points.len() - 3;
                        let anchor = &mut active.raw_points[idx];
                        anchor.x += (x - anchor.x) * 0.85;
                        anchor.y += (y - anchor.y) * 0.85;
                        active.points[idx].x = anchor.x;
                        active.points[idx].y = anchor.y;
                        segment_dirty.include_point(anchor.x, anchor.y);
                        rebuild_from = rebuild_from.min(idx);
                    }
                }

                // Smooth before tessellating so we never build a tail just to replace it.
                if stabilize && active.points.len() >= 7
                    && let Some(first_changed) = smooth_window_at_zoom(
                        &mut active.points,
                        &active.raw_points,
                        active.smoothing,
                        active.filter.zoom,
                        false,
                    )
                {
                    active.live_smoothed = true;
                    for p in &active.points[first_changed..] {
                        segment_dirty.include_point(p.x, p.y);
                    }
                    // A large batch can start before the smoothing window.
                    rebuild_from = rebuild_from.min(first_changed);
                }
                let tail_dirty = if rebuild_from < old_raw_len {
                    active.tess.rebuild_from_raw_index(&active.points, rebuild_from)
                } else {
                    active.tess.append_points(&active.points, old_raw_len)
                };
                let active_count = active.tess.vertices().len() as u32;
                let active_bounds = active.tess.bounds();
                let pad = style.width_pt.max(2.0) * 1.8 + 4.0;
                let mut dirty = segment_dirty.expand(pad).union(tail_dirty);
                if dirty.is_empty() {
                    dirty = active_bounds;
                }

                if self.brush.scribble_to_erase_enabled != 0
                    && style.tool.is_ink_tool()
                    && let Some(ref page) = self.page
                    && !active.is_shading()
                    && let Some(path) = ScribblePath::for_update(
                        &active.points,
                        previous_contact,
                        samples,
                        !self.scribble_targets.is_empty(),
                    )
                {
                    let hit_tol = 1.0 / active.filter.zoom.max(1.0);
                    let area = path.bounds().expand(hit_tol);
                    page.spatial.query_rect_into(area, &mut self.spatial_scratch_ids);
                    for &id in &self.spatial_scratch_ids {
                        if self.scribble_targets.contains(&id) {
                            continue;
                        }
                        if let Some(&idx) = page.stroke_index_by_id.get(&id)
                            && let Some(st) = page.strokes.get(idx)
                            && area.intersects(st.bounds)
                            && path.hits(&st.points, hit_tol)
                        {
                            self.scribble_targets.insert(id);
                            self.scribble_highlight_vertices.extend_from_slice(&st.vertices);
                            dirty = dirty.union(st.bounds);
                        }
                    }
                }

                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    active_vertex_count: active_count,
                    scribble_target_count: self.scribble_targets.len() as u32,
                    scribble_active: u8::from(!self.scribble_targets.is_empty()),
                    ..Default::default()
                }
            }
        }
    }

    pub fn stroke_set_predicted(
        &mut self,
        samples: &[NotatorInputSample],
    ) -> NotatorStrokeUpdateResult {
        let prev_bounds = self.predicted_bounds;
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;

        let Some(ref active) = self.active_ink else {
            return NotatorStrokeUpdateResult {
                dirty_rect: prev_bounds,
                ..Default::default()
            };
        };
        if samples.is_empty() || active.snapped.is_some() {
            return NotatorStrokeUpdateResult {
                dirty_rect: prev_bounds,
                active_vertex_count: active.tess.vertices().len() as u32,
                scribble_target_count: self.scribble_targets.len() as u32,
                scribble_active: u8::from(!self.scribble_targets.is_empty()),
                ..Default::default()
            };
        }

        // Bridge any One-Euro causal lag smoothly from the active filtered tip toward the
        // physical nib + UIKit predicted trajectory while keeping dynamics continuous.
        if let Some(anchor) = active.tess.tail_anchor() {
            self.pred_points_scratch.clear();
            let mut pred_filter = active.filter.clone();
            let mut prev_pos = (anchor.last_sample.x, anchor.last_sample.y);
            let mut tip_tan = if anchor.single_point_active {
                None
            } else {
                Some((anchor.last_sample.tangent_x, anchor.last_sample.tangent_y))
            };
            let tip_speed = anchor.last_sample.speed_pt_per_sec;
            for &s in samples {
                let pt = pred_filter.filter_predicted_sample(s, prev_pos, tip_tan, tip_speed);
                let dx = pt.x - prev_pos.0;
                let dy = pt.y - prev_pos.1;
                let d = (dx * dx + dy * dy).sqrt();
                if d * active.filter.zoom > 0.3 {
                    tip_tan = Some((dx / d, dy / d));
                }
                prev_pos = (pt.x, pt.y);
                self.pred_points_scratch.push(pt);
            }

            self.predicted_bounds = tessellate_predicted_tail_into(
                anchor,
                &self.pred_points_scratch,
                active.style,
                &mut self.pred_tail_scratch,
                &mut self.predicted_vertices,
            );
        }

        NotatorStrokeUpdateResult {
            dirty_rect: prev_bounds.union(self.predicted_bounds),
            active_vertex_count: active.tess.vertices().len() as u32,
            predicted_vertex_count: self.predicted_vertices.len() as u32,
            scribble_target_count: self.scribble_targets.len() as u32,
            scribble_active: u8::from(!self.scribble_targets.is_empty()),
            snapped_shape: active
                .snapped
                .as_ref()
                .map_or(NotatorShapeKind::None, |s| s.kind),
            ..Default::default()
        }
    }

    /// Batched late Apple Pencil estimation patch (`estimation_id`) — patches all matching samples
    /// first and re-tessellates each affected stroke at most once at the end of the batch.
    /// Sets `committed_changed = 1` ONLY when an already-committed stroke was patched so the
    /// renderer never invalidates `TileCache` mid-stroke!
    pub fn update_estimated_samples(
        &mut self,
        samples: &[NotatorInputSample],
    ) -> NotatorEstimationUpdateResult {
        if samples.is_empty() {
            return NotatorEstimationUpdateResult::default();
        }

        let mut dirty = NotatorRect::EMPTY;
        let mut min_active_patched_idx: Option<usize> = None;
        let mut patched_last_active = false;
        let mut committed_patched_mask = 0u8;

        let committed_window_start = self
            .page
            .as_ref()
            .map_or(0, |p| p.strokes.len().saturating_sub(8));

        for &sample in samples {
            if sample.estimation_id == 0 {
                continue;
            }
            // 1. Check active in-progress stroke first.
            if let Some(ref mut active) = self.active_ink
                && let Some(idx) = active
                    .points
                    .iter()
                    .rposition(|p| p.estimation_id == sample.estimation_id)
            {
                let point = active.points[idx];
                let corrected = corrected_dynamics(point, sample);
                if corrected == point {
                    continue;
                }
                active.points[idx] = corrected;
                // Smoothing moves displayed positions but keeps both buffers in sample order.
                let raw = &mut active.raw_points[idx];
                debug_assert_eq!(raw.estimation_id, point.estimation_id);
                *raw = StrokePoint {
                    x: raw.x,
                    y: raw.y,
                    ..corrected
                };
                if idx + 1 == active.points.len() {
                    patched_last_active = true;
                }
                min_active_patched_idx = Some(match min_active_patched_idx {
                    Some(prev) => prev.min(idx),
                    None => idx,
                });
                dirty = dirty.union(PageDocument::stroke_bounds_for_window(
                    &active.points,
                    idx,
                    active.style.width_pt,
                ));
                continue;
            }

            // 2. Check recent committed strokes (delayed Bluetooth force packets arriving post-lift).
            if let Some(ref mut page) = self.page {
                for (offset, st) in page.strokes[committed_window_start..]
                    .iter_mut()
                    .enumerate()
                    .rev()
                {
                    if let Some(idx) = st.points.iter().rposition(|p| p.estimation_id == sample.estimation_id) {
                        let point = st.points[idx];
                        let corrected = corrected_dynamics(point, sample);
                        if corrected == point {
                            break;
                        }
                        st.points[idx] = corrected;
                        committed_patched_mask |= 1u8 << offset;
                        dirty = dirty.union(PageDocument::stroke_bounds_for_window(
                            &st.points,
                            idx,
                            st.style.width_pt,
                        ));
                        break;
                    }
                }
            }
        }

        // Re-tessellate active stroke ONCE from the earliest patched sample forward.
        if let Some(min_idx) = min_active_patched_idx
            && let Some(ref mut active) = self.active_ink
        {
            if patched_last_active
                && let Some(&last) = active.points.last()
            {
                active.filter.sync_dynamics(last.force, last.altitude);
            }
            let rebuilt_dirty = active.tess.rebuild_from_raw_index(&active.points, min_idx);
            if active.tess.is_single_point() {
                dirty = dirty.union(rebuilt_dirty);
            }
        }

        // Re-tessellate any patched committed strokes ONCE each and sync matching undo entries.
        if committed_patched_mask != 0
            && let Some(ref mut page) = self.page
        {
            let window_len = page.strokes.len().saturating_sub(committed_window_start);
            let undo_scan_start = page.undo_stack.len().saturating_sub(8);
            for offset in 0..window_len {
                if (committed_patched_mask & (1u8 << offset)) == 0 {
                    continue;
                }
                let st = &mut page.strokes[committed_window_start + offset];
                let old_bounds = st.bounds;
                st.retessellate();
                let new_bounds = st.bounds;
                let stroke_id = st.id;
                let updated_snapshot = st.clone();
                page.spatial.insert(stroke_id, new_bounds);
                dirty = dirty.union(old_bounds).union(new_bounds);
                for cmd in page.undo_stack[undo_scan_start..].iter_mut().rev() {
                    if let UndoCommand::AddStroke(undo_st) = cmd
                        && undo_st.id == stroke_id
                    {
                        *undo_st = updated_snapshot;
                        break;
                    }
                }
            }
            page.dirty = true;
        }

        NotatorEstimationUpdateResult {
            dirty_rect: dirty,
            committed_changed: u8::from(committed_patched_mask != 0),
            active_changed: u8::from(min_active_patched_idx.is_some()),
            _pad: [0; 6],
        }
    }

    /// Late Apple Pencil estimation patch (`estimation_id`) — single-sample compatibility wrapper.
    pub fn update_estimated_sample(&mut self, sample: NotatorInputSample) -> NotatorRect {
        self.update_estimated_samples(&[sample]).dirty_rect
    }

    pub fn stroke_hold_snap(&mut self) -> NotatorStrokeUpdateResult {
        self.stroke_hold_snap_ex(ShapeSnapOptions::default())
    }

    pub fn stroke_hold_snap_ex(&mut self, options: ShapeSnapOptions) -> NotatorStrokeUpdateResult {
        if self.brush.hold_to_snap_enabled == 0 {
            return NotatorStrokeUpdateResult::default();
        }
        let Some(ref mut active) = self.active_ink else {
            return NotatorStrokeUpdateResult::default();
        };
        if !self.scribble_targets.is_empty() {
            return NotatorStrokeUpdateResult {
                active_vertex_count: active.tess.vertices().len() as u32,
                scribble_target_count: self.scribble_targets.len() as u32,
                scribble_active: 1,
                ..Default::default()
            };
        }
        if let Some(ref snapped) = active.snapped {
            active.snap_options = options;
            return NotatorStrokeUpdateResult {
                active_vertex_count: active.tess.vertices().len() as u32,
                snapped_shape: snapped.kind,
                ..Default::default()
            };
        }

        if active.is_shading() {
            return NotatorStrokeUpdateResult {
                active_vertex_count: active.tess.vertices().len() as u32,
                ..Default::default()
            };
        }
        let Some(snapped) = fit_shape_with_options(&active.points, options) else {
            return NotatorStrokeUpdateResult {
                active_vertex_count: active.tess.vertices().len() as u32,
                ..Default::default()
            };
        };

        let old_bounds = active.tess.bounds();
        let kind = snapped.kind;
        active.points = snapped.points.clone();
        active.raw_points = active.points.clone();
        active.live_smoothed = false;
        active.snap_options = options;
        active.snapped = Some(snapped);
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;

        active.tess.reset_and_rebuild(&active.points);

        NotatorStrokeUpdateResult {
            dirty_rect: old_bounds.union(active.tess.bounds()),
            active_vertex_count: active.tess.vertices().len() as u32,
            snapped_shape: kind,
            ..Default::default()
        }
    }

    pub fn stroke_end(&mut self) -> NotatorStrokeUpdateResult {
        let pred_dirty = self.predicted_bounds;
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_highlight_vertices.clear();

        // 1. Finalize Eraser gesture as ONE atomic undo command.
        if let Some(eraser) = self.active_eraser.take() {
            let mut dirty = pred_dirty.union(eraser.dirty_rect);
            let mut committed_changed = 0u8;
            if let Some(ref mut page) = self.page
                && !eraser.removed.is_empty()
            {
                let mut added: Vec<(usize, CommittedStroke)> = Vec::new();
                for (_, st) in &eraser.removed {
                    dirty = dirty.union(st.bounds);
                }
                for (idx, st) in page.strokes.iter().enumerate() {
                    if eraser.fragment_origins.contains_key(&st.id) {
                        dirty = dirty.union(st.bounds);
                        added.push((idx, st.clone()));
                    }
                }
                if added.is_empty() {
                    page.push_undo(UndoCommand::EraseStrokes(eraser.removed));
                } else {
                    page.push_undo(UndoCommand::SplitStrokes {
                        removed: eraser.removed,
                        added,
                    });
                }
                committed_changed = 1;
            }
            return NotatorStrokeUpdateResult {
                dirty_rect: dirty,
                committed_changed,
                ..Default::default()
            };
        }

        // 2. Finalize Lasso selection.
        if self.brush.tool == NotatorToolKind::Lasso {
            self.lasso.selected_ids.clear();
            self.lasso.transform_origin = None;
            self.lasso.outline_origin = None;
            let mut dirty = NotatorRect::EMPTY;
            if self.lasso.outline.len() >= 3
                && let Some(ref page) = self.page
            {
                let mut lasso_bounds = NotatorRect::EMPTY;
                for p in &self.lasso.outline {
                    lasso_bounds.include_point(p.x, p.y);
                }
                page.spatial
                    .query_rect_into(lasso_bounds, &mut self.spatial_scratch_ids);
                self.z_order_scratch_indices.clear();
                for id in &self.spatial_scratch_ids {
                    if let Some(&idx) = page.stroke_index_by_id.get(id) {
                        self.z_order_scratch_indices.push(idx);
                    }
                }
                self.z_order_scratch_indices.sort_unstable();
                for &idx in &self.z_order_scratch_indices {
                    let st = &page.strokes[idx];
                    let hits = st
                        .points
                        .iter()
                        .any(|p| point_in_polygon(p.x, p.y, &self.lasso.outline));
                    if hits {
                        self.lasso.selected_ids.push(st.id);
                        dirty = dirty.union(st.bounds);
                    }
                }
            }
            return NotatorStrokeUpdateResult {
                dirty_rect: dirty,
                ..Default::default()
            };
        }

        // 3. Finalize Active Ink Stroke (or atomic Scribble-to-Erase!).
        let Some(mut active) = self.active_ink.take() else {
            return NotatorStrokeUpdateResult {
                dirty_rect: pred_dirty,
                ..Default::default()
            };
        };

        let active_bounds = active.tess.bounds();
        let Some(ref mut page) = self.page else {
            return NotatorStrokeUpdateResult {
                dirty_rect: active_bounds.union(pred_dirty),
                ..Default::default()
            };
        };

        // Scribble-to-Erase: atomically remove targeted strokes WITHOUT committing scribble!
        if !self.scribble_targets.is_empty() && !active.is_shading() {
            let mut removed = Vec::new();
            let mut dirty = active_bounds.union(pred_dirty);
            let mut kept = Vec::with_capacity(page.strokes.len());
            let old_strokes = std::mem::take(&mut page.strokes);
            for (idx, st) in old_strokes.into_iter().enumerate() {
                if self.scribble_targets.contains(&st.id) {
                    dirty = dirty.union(st.bounds);
                    page.spatial.remove(st.id);
                    removed.push((idx, st));
                } else {
                    kept.push(st);
                }
            }
            self.scribble_targets.clear();
            page.strokes = kept;
            page.rebuild_stroke_index();
            let erased_count = removed.len() as u32;
            if !removed.is_empty() {
                page.push_undo(UndoCommand::EraseStrokes(removed));
            }
            return NotatorStrokeUpdateResult {
                dirty_rect: dirty,
                scribble_target_count: erased_count,
                committed_changed: u8::from(erased_count > 0),
                erased_by_scribble: u8::from(erased_count > 0),
                ..Default::default()
            };
        }

        // Only correct the endpoints at lift. Re-polishing the settled body here
        // moved letters after the nib left the screen and allocated six full-stroke buffers.
        let id = page.alloc_id();
        let snapped_kind = active
            .snapped
            .as_ref()
            .map_or(NotatorShapeKind::None, |s| s.kind);
        let mut points = active.points;
        let zoom = active.filter.zoom;
        if snapped_kind == NotatorShapeKind::None && active.style.tool.is_ink_tool() {
            let is_highlighter = active.style.tool.is_highlighter();
            let trim = if !is_highlighter {
                trim_hooks_at_zoom(&mut points, zoom)
            } else {
                Default::default()
            };
            // A head trim changes the entire spline. Ordinary lifts only affect
            // the final controls, including the phantom endpoint after a tail cut.
            let mut first_changed = if trim.head {
                Some(0)
            } else if trim.tail {
                Some(points.len().saturating_sub(1))
            } else if active.live_smoothed {
                smooth_window_at_zoom(&mut points, &active.raw_points, active.smoothing, zoom, true)
            } else {
                None
            };
            if !trim.tail && active.smoothing > 1e-3 && points.len() >= 2 {
                let mut raw_buf = [(0.0f32, 0.0f32); RAW_TAIL_CAP];
                let raw_len = active.raw_tail.copy_chronological(&mut raw_buf);
                if let Some(start) = catch_up_at_zoom(&mut points, &raw_buf[..raw_len], !is_highlighter, zoom) {
                    first_changed = Some(first_changed.map_or(start, |i| i.min(start)));
                }
            }
            if let Some(start) = first_changed {
                active.tess.rebuild_from_raw_index(&points, start);
            }
        }
        let finalized = active.tess.finalize_into_committed();
        points.shrink_to_fit();
        let committed = CommittedStroke::from_tessellated(id, active.style, points, finalized);
        let dirty = active_bounds.union(committed.bounds).union(pred_dirty);
        page.push_stroke(committed.clone());
        page.push_undo(UndoCommand::AddStroke(committed));

        NotatorStrokeUpdateResult {
            dirty_rect: dirty,
            snapped_shape: snapped_kind,
            committed_changed: 1,
            ..Default::default()
        }
    }

    fn rollback_active_eraser(&mut self) -> NotatorRect {
        let mut dirty = NotatorRect::EMPTY;
        if let Some(mut eraser) = self.active_eraser.take()
            && let Some(ref mut page) = self.page
        {
            if !eraser.removed.is_empty() {
                dirty = dirty.union(eraser.dirty_rect);
                if !eraser.fragment_origins.is_empty() {
                    for st in &page.strokes {
                        if eraser.fragment_origins.contains_key(&st.id) {
                            dirty = dirty.union(st.bounds);
                            page.spatial.remove(st.id);
                        }
                    }
                    page.strokes.retain(|s| !eraser.fragment_origins.contains_key(&s.id));
                }
                eraser.removed.sort_by_key(|(idx, _)| *idx);
                for (idx, st) in eraser.removed {
                    dirty = dirty.union(st.bounds);
                    let pos = idx.min(page.strokes.len());
                    page.spatial.insert(st.id, st.bounds);
                    page.strokes.insert(pos, st);
                }
                page.rebuild_stroke_index();
            }
            page.next_stroke_id = eraser.saved_next_stroke_id;
        }
        dirty
    }

    pub fn stroke_cancel(&mut self) -> NotatorRect {
        let mut dirty = self.predicted_bounds;
        if let Some(active) = self.active_ink.take() {
            dirty = dirty.union(active.tess.bounds());
        }
        dirty = dirty.union(self.rollback_active_eraser());
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_targets.clear();
        self.scribble_highlight_vertices.clear();
        self.lasso.outline.clear();
        dirty
    }

    fn apply_eraser_at(&mut self, x: f32, y: f32) -> NotatorRect {
        let (Some(gesture), Some(page)) = (&mut self.active_eraser, &mut self.page) else {
            return NotatorRect::EMPTY;
        };
        let sweep = EraserSweep {
            start: std::mem::replace(&mut gesture.last_center, (x, y)),
            end: (x, y),
        };
        let whole = self.brush.tool == NotatorToolKind::EraserStroke;
        let radius = (self.brush.width_pt * 0.5).max(if whole { 4.0 } else { 0.1 });
        if self.brush.tool != NotatorToolKind::EraserLayer {
            return self.erase_sweep(sweep, radius, None);
        }

        // Resolve depth against the page at contact, so a second pass without lifting
        // cannot erase ink revealed by the first. A sparse sweep can cross several marks.
        let bounds = sweep.bounds(radius + 4.0);
        page.spatial.query_rect_into(bounds, &mut self.spatial_scratch_ids);
        let highlighter_only = self.brush.eraser_highlighter_only != 0;
        let hits = &mut self.layer_hits;
        hits.clear();
        let mut collect = |index, st: &CommittedStroke| {
            let highlight = st.style.tool.is_highlighter();
            if (highlighter_only && !highlight) || !st.bounds.intersects(bounds) {
                return;
            }
            // Test depth at the centerline. Expanding by each pen width here lets a
            // thick lower stroke get cut just before the tip reaches a thinner one.
            sweep.contact_intervals(&st.points, radius, |start, end| {
                hits.push(LayerHit { start, end, ink: !highlight, origin: index });
            });
        };
        for id in &self.spatial_scratch_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id)
                && let Some(origin) = gesture.original_index(*id, idx)
            {
                collect(origin, &page.strokes[idx]);
            }
        }
        for (index, st) in &gesture.removed {
            collect(*index, st);
        }
        let mut dirty = NotatorRect::EMPTY;
        let mut cursor = 0.0;
        while let Some(hit) = LayerHit::next_visible(&self.layer_hits, cursor) {
            let section = sweep.section(hit.start, hit.end);
            dirty = dirty.union(self.erase_sweep(section, radius, Some(hit.origin)));
            cursor = hit.end;
        }
        dirty
    }

    fn erase_sweep(&mut self, sweep: EraserSweep, radius: f32, target: Option<usize>) -> NotatorRect {
        let (Some(gesture), Some(page)) = (&mut self.active_eraser, &mut self.page) else {
            return NotatorRect::EMPTY;
        };
        page.spatial.query_rect_into(sweep.bounds(radius + 4.0), &mut self.spatial_scratch_ids);
        let highlighter_only = self.brush.eraser_highlighter_only != 0;
        let mut cuts = Vec::new();
        for id in &self.spatial_scratch_ids {
            let Some(&idx) = page.stroke_index_by_id.get(id) else {
                continue;
            };
            let st = &page.strokes[idx];
            if highlighter_only && !st.style.tool.is_highlighter() {
                continue;
            }
            let hit_radius = radius + st.style.width_pt * 0.5;
            let Some(origin) = gesture.original_index(*id, idx)
                .or_else(|| gesture.fragment_origins.get(id).copied())
            else {
                continue;
            };
            if target.is_some_and(|index| index != origin) || !sweep.hits(&st.points, hit_radius) {
                continue;
            }
            if self.brush.tool != NotatorToolKind::EraserStroke {
                if let Some(fragments) = sweep.split(&st.points, hit_radius) {
                    cuts.push((idx, origin, fragments));
                }
            } else {
                cuts.push((idx, origin, Vec::new()));
            }
        }
        if cuts.is_empty() {
            return NotatorRect::EMPTY;
        }

        gesture
            .original_index_by_id
            .get_or_insert_with(|| page.stroke_index_by_id.clone());
        cuts.sort_unstable_by_key(|(idx, ..)| *idx);
        let mut cuts = cuts.into_iter().peekable();
        let mut dirty = NotatorRect::EMPTY;
        let mut new_strokes = Vec::with_capacity(page.strokes.len());
        for (idx, st) in std::mem::take(&mut page.strokes).into_iter().enumerate() {
            let Some((_, origin, fragments)) = cuts.next_if(|(cut_idx, ..)| *cut_idx == idx) else {
                new_strokes.push(st);
                continue;
            };
            dirty = dirty.union(st.bounds);
            page.spatial.remove(st.id);
            let style = st.style;
            // Only original strokes belong in undo history, even when we cut a fragment again.
            if gesture.fragment_origins.remove(&st.id).is_none() {
                gesture.removed.push((origin, st));
            }
            for points in fragments {
                let fragment = CommittedStroke::new(page.alloc_id(), style, points);
                page.spatial.insert(fragment.id, fragment.bounds);
                dirty = dirty.union(fragment.bounds);
                gesture.fragment_origins.insert(fragment.id, origin);
                new_strokes.push(fragment);
            }
        }
        page.strokes = new_strokes;
        page.rebuild_stroke_index();
        // Only stroke_end pushes an undo entry and dirties the page for this gesture.
        gesture.dirty_rect = gesture.dirty_rect.union(dirty);
        dirty
    }

    // ---- Zero-Copy Vertex Buffer Queries ----

    pub fn active_vertices(&self) -> &[NotatorInkVertex] {
        self.active_ink
            .as_ref()
            .map_or(&[], |a| a.tess.vertices())
    }

    pub(crate) fn active_prefix(&self, revision: u64) -> (u64, usize) {
        self.active_ink.as_ref().map_or((0, 0), |active| {
            active.tess.unchanged_prefix(revision)
        })
    }

    pub fn active_is_highlighter(&self) -> bool {
        self.active_ink
            .as_ref()
            .is_some_and(|a| a.style.tool.is_highlighter())
    }

    pub fn predicted_vertices(&self) -> &[NotatorInkVertex] {
        &self.predicted_vertices
    }

    pub fn scribble_highlight_vertices(&self) -> &[NotatorInkVertex] {
        &self.scribble_highlight_vertices
    }

    /// Returns the vertices of the most recently committed stroke on the active page,
    /// enabling O(1) incremental tile stamping on stroke end without re-drawing existing strokes.
    pub fn last_committed_stroke_vertices(&self) -> &[NotatorInkVertex] {
        self.page
            .as_ref()
            .and_then(|p| p.strokes.last())
            .map_or(&[], |s| s.vertices.as_slice())
    }

    pub fn last_committed_stroke_is_highlighter(&self) -> bool {
        self.page
            .as_ref()
            .and_then(|p| p.strokes.last())
            .is_some_and(|s| s.style.tool.is_highlighter())
    }

    pub fn query_rect_vertices(
        &mut self,
        rect: NotatorRect,
        pass: NotatorRenderPass,
    ) -> &[NotatorInkVertex] {
        self.query_scratch_vertices.clear();
        let Some(ref page) = self.page else {
            return &self.query_scratch_vertices;
        };
        if rect.is_empty() {
            return &self.query_scratch_vertices;
        }
        query_doc_rect_vertices(
            page,
            rect,
            pass,
            &mut self.spatial_scratch_ids,
            &mut self.z_order_scratch_indices,
            &mut self.query_scratch_vertices,
        );
        &self.query_scratch_vertices
    }

    pub fn query_page_rect_vertices(
        &mut self,
        page_id: &str,
        rect: NotatorRect,
        pass: NotatorRenderPass,
    ) -> &[NotatorInkVertex] {
        self.query_scratch_vertices.clear();
        if rect.is_empty() {
            return &self.query_scratch_vertices;
        }
        if let Some(ref page) = self.page
            && page.page_id == page_id
        {
            query_doc_rect_vertices(
                page,
                rect,
                pass,
                &mut self.spatial_scratch_ids,
                &mut self.z_order_scratch_indices,
                &mut self.query_scratch_vertices,
            );
            return &self.query_scratch_vertices;
        }

        if let Some(pos) = self
            .neighbor_pages
            .iter()
            .position(|p| p.page_id == page_id)
        {
            self.neighbor_pages[pos..].rotate_left(1);
        } else {
            let _ = self.flush_page_if_pending(page_id);
            let Ok(blob) = self.storage.load_page_blob(page_id) else {
                return &self.query_scratch_vertices;
            };
            let blob_hash = crate::sync::sha256_hex(&blob);
            let Ok(stored) = decode_page_strokes(&blob) else {
                return &self.query_scratch_vertices;
            };
            if let Some(ref writer) = self.writer {
                writer.set_base_blob_hash(page_id, blob_hash.clone());
            }
            let doc = PageDocument::from_stored(page_id.to_string(), stored, Some(blob_hash));
            self.insert_neighbor_page(doc);
        }

        if let Some(doc) = self.neighbor_pages.last() {
            query_doc_rect_vertices(
                doc,
                rect,
                pass,
                &mut self.spatial_scratch_ids,
                &mut self.z_order_scratch_indices,
                &mut self.query_scratch_vertices,
            );
        }
        &self.query_scratch_vertices
    }

    pub fn hover_hit_vertices(&mut self, x: f32, y: f32, radius_pt: f32) -> &[NotatorInkVertex] {
        self.hover_scratch_vertices.clear();
        let Some(ref page) = self.page else {
            return &self.hover_scratch_vertices;
        };
        let r = radius_pt.max(3.0);
        page.spatial
            .query_point_into(x, y, r + 4.0, &mut self.spatial_scratch_ids);
        if self.spatial_scratch_ids.is_empty() {
            return &self.hover_scratch_vertices;
        }
        self.z_order_scratch_indices.clear();
        for id in &self.spatial_scratch_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id) {
                self.z_order_scratch_indices.push(idx);
            }
        }
        self.z_order_scratch_indices.sort_unstable();
        let highlighter_only = self.brush.eraser_highlighter_only != 0;
        // Top-most stroke under the hovered nib wins.
        for &idx in self.z_order_scratch_indices.iter().rev() {
            let st = &page.strokes[idx];
            if highlighter_only && !st.style.tool.is_highlighter() {
                continue;
            }
            if polyline_hits_circle(&st.points, x, y, r + st.style.width_pt * 0.5) {
                self.hover_scratch_vertices.extend_from_slice(&st.vertices);
                break;
            }
        }
        &self.hover_scratch_vertices
    }

    pub fn page_thumbnail_vertices(
        &mut self,
        page_id: &str,
        pass: NotatorRenderPass,
    ) -> &[NotatorInkVertex] {
        self.thumb_scratch_vertices.clear();
        // Fast path: currently open page or decoded neighbor page uses live in-memory vertices.
        if let Some(page) = self
            .page
            .as_ref()
            .filter(|p| p.page_id == page_id)
            .or_else(|| self.neighbor_pages.iter().find(|p| p.page_id == page_id))
        {
            for st in &page.strokes {
                let include = match pass {
                    NotatorRenderPass::Highlighter => st.style.tool.is_highlighter(),
                    NotatorRenderPass::Ink => !st.style.tool.is_highlighter(),
                    NotatorRenderPass::All => true,
                };
                if include {
                    self.thumb_scratch_vertices.extend_from_slice(&st.vertices);
                }
            }
            return &self.thumb_scratch_vertices;
        }

        let _ = self.flush_page_if_pending(page_id);
        if let Ok(blob) = self.storage.load_page_blob(page_id)
            && let Ok(stored) = decode_page_strokes(&blob)
        {
            for s in stored {
                let include = match pass {
                    NotatorRenderPass::Highlighter => s.style.tool.is_highlighter(),
                    NotatorRenderPass::Ink => !s.style.tool.is_highlighter(),
                    NotatorRenderPass::All => true,
                };
                if include {
                    let tess = tessellate_stroke(&s.points, s.style, true);
                    self.thumb_scratch_vertices.extend_from_slice(&tess.vertices);
                }
            }
        }
        &self.thumb_scratch_vertices
    }

    // ---- Lasso Operations ----

    pub fn lasso_outline_points(&self) -> &[NotatorPoint2D] {
        &self.lasso.outline
    }

    pub fn lasso_selected_count(&self) -> u32 {
        self.lasso.selected_ids.len() as u32
    }

    pub fn lasso_selected_bounds(&self) -> NotatorRect {
        let Some(ref page) = self.page else {
            return NotatorRect::EMPTY;
        };
        let mut rect = NotatorRect::EMPTY;
        for id in &self.lasso.selected_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id)
                && let Some(st) = page.strokes.get(idx)
            {
                rect = rect.union(st.bounds);
            }
        }
        rect
    }

    pub fn lasso_translate(&mut self, dx: f32, dy: f32) -> NotatorRect {
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso.selected_ids.is_empty() {
            return NotatorRect::EMPTY;
        }
        let dirty = page.translate_strokes(&self.lasso.selected_ids, dx, dy);
        for p in &mut self.lasso.outline {
            p.x += dx;
            p.y += dy;
        }
        self.lasso.pending_dx += dx;
        self.lasso.pending_dy += dy;
        page.dirty = true;
        dirty
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lasso_transform(
        &mut self,
        pivot_x: f32,
        pivot_y: f32,
        scale_x: f32,
        scale_y: f32,
        rotation_rad: f32,
        dx: f32,
        dy: f32,
    ) -> NotatorRect {
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso.selected_ids.is_empty() {
            return NotatorRect::EMPTY;
        }

        if self.lasso.transform_origin.is_none() {
            let mut origin = Vec::with_capacity(self.lasso.selected_ids.len());
            for id in &self.lasso.selected_ids {
                if let Some(&idx) = page.stroke_index_by_id.get(id)
                    && let Some(st) = page.strokes.get(idx)
                {
                    origin.push(st.clone());
                }
            }
            if origin.is_empty() {
                return NotatorRect::EMPTY;
            }
            self.lasso.transform_origin = Some(origin);
            self.lasso.outline_origin = Some(self.lasso.outline.clone());
        }

        let px = if pivot_x.is_finite() { pivot_x } else { 0.0 };
        let py = if pivot_y.is_finite() { pivot_y } else { 0.0 };
        let sx = if scale_x.is_finite() {
            scale_x.clamp(0.15, 8.0)
        } else {
            1.0
        };
        let sy = if scale_y.is_finite() {
            scale_y.clamp(0.15, 8.0)
        } else {
            1.0
        };
        let rot = if rotation_rad.is_finite() {
            rotation_rad
        } else {
            0.0
        };
        let tdx = if dx.is_finite() { dx } else { 0.0 };
        let tdy = if dy.is_finite() { dy } else { 0.0 };
        let cos_r = rot.cos();
        let sin_r = rot.sin();
        let width_scale = (sx.abs() * sy.abs()).sqrt().clamp(0.25, 4.0);

        let mut dirty = NotatorRect::EMPTY;
        if let Some(ref origins) = self.lasso.transform_origin {
            for orig in origins {
                let Some(&idx) = page.stroke_index_by_id.get(&orig.id) else {
                    continue;
                };
                if let Some(curr) = page.strokes.get(idx) {
                    dirty = dirty.union(curr.bounds);
                }
                let mut new_points = Vec::with_capacity(orig.points.len());
                for p in &orig.points {
                    let lx = (p.x - px) * sx;
                    let ly = (p.y - py) * sy;
                    let rx = lx * cos_r - ly * sin_r;
                    let ry = lx * sin_r + ly * cos_r;
                    let nax = p.azimuth_x * cos_r - p.azimuth_y * sin_r;
                    let nay = p.azimuth_x * sin_r + p.azimuth_y * cos_r;
                    new_points.push(StrokePoint {
                        x: px + rx + tdx,
                        y: py + ry + tdy,
                        azimuth_x: nax,
                        azimuth_y: nay,
                        ..*p
                    });
                }
                let mut new_style = orig.style;
                new_style.width_pt = (orig.style.width_pt * width_scale).clamp(0.4, 80.0);
                let updated = CommittedStroke::new(orig.id, new_style, new_points);
                dirty = dirty.union(updated.bounds);
                page.strokes[idx] = updated;
            }
        }
        page.rebuild_spatial();

        if let Some(ref orig_outline) = self.lasso.outline_origin {
            self.lasso.outline.clear();
            self.lasso.outline.reserve(orig_outline.len());
            for p in orig_outline {
                let lx = (p.x - px) * sx;
                let ly = (p.y - py) * sy;
                let rx = lx * cos_r - ly * sin_r;
                let ry = lx * sin_r + ly * cos_r;
                self.lasso
                    .outline
                    .push(NotatorPoint2D::new(px + rx + tdx, py + ry + tdy));
            }
        }

        page.dirty = true;
        dirty
    }

    pub fn lasso_commit_transform(&mut self) -> bool {
        let Some(ref mut page) = self.page else {
            return false;
        };
        if let Some(before) = self.lasso.transform_origin.take() {
            self.lasso.outline_origin = None;
            self.lasso.pending_dx = 0.0;
            self.lasso.pending_dy = 0.0;
            if before.is_empty() {
                return false;
            }
            let mut after = Vec::with_capacity(before.len());
            let mut changed = false;
            for orig in &before {
                if let Some(&idx) = page.stroke_index_by_id.get(&orig.id)
                    && let Some(curr) = page.strokes.get(idx)
                {
                    if (curr.style.width_pt - orig.style.width_pt).abs() > 1e-4
                        || curr.points != orig.points
                    {
                        changed = true;
                    }
                    after.push(curr.clone());
                }
            }
            if !changed || after.len() != before.len() {
                return false;
            }
            page.push_undo(UndoCommand::ReplaceStrokes { before, after });
            return true;
        }

        if self.lasso.selected_ids.is_empty()
            || (self.lasso.pending_dx.abs() < 1e-4 && self.lasso.pending_dy.abs() < 1e-4)
        {
            return false;
        }
        let cmd = UndoCommand::TransformStrokes {
            ids: self.lasso.selected_ids.clone(),
            dx: self.lasso.pending_dx,
            dy: self.lasso.pending_dy,
        };
        self.lasso.pending_dx = 0.0;
        self.lasso.pending_dy = 0.0;
        page.push_undo(cmd);
        true
    }

    pub fn lasso_recolor(&mut self, r: f32, g: f32, b: f32, a: f32) -> NotatorRect {
        if self.lasso.transform_origin.is_some() {
            let _ = self.lasso_commit_transform();
        }
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso.selected_ids.is_empty() {
            return NotatorRect::EMPTY;
        }
        let mut before = Vec::with_capacity(self.lasso.selected_ids.len());
        let mut after = Vec::with_capacity(self.lasso.selected_ids.len());
        let mut dirty = NotatorRect::EMPTY;

        for id in &self.lasso.selected_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id)
                && let Some(st) = page.strokes.get_mut(idx)
            {
                before.push(st.clone());
                dirty = dirty.union(st.bounds);
                let nr = if r.is_finite() {
                    r.clamp(0.0, 1.0)
                } else {
                    st.style.color[0]
                };
                let ng = if g.is_finite() {
                    g.clamp(0.0, 1.0)
                } else {
                    st.style.color[1]
                };
                let nb = if b.is_finite() {
                    b.clamp(0.0, 1.0)
                } else {
                    st.style.color[2]
                };
                let na = if !a.is_finite() || a <= 0.0 {
                    st.style.color[3]
                } else {
                    a.clamp(0.05, 1.0)
                };
                st.style.color = [nr, ng, nb, na];
                st.retessellate();
                dirty = dirty.union(st.bounds);
                after.push(st.clone());
            }
        }

        if !before.is_empty() {
            page.push_undo(UndoCommand::ReplaceStrokes { before, after });
        }
        dirty
    }

    pub fn lasso_copy(&mut self) -> u32 {
        let Some(ref page) = self.page else {
            return 0;
        };
        if self.lasso.selected_ids.is_empty() {
            return 0;
        }
        let mut copied = Vec::with_capacity(self.lasso.selected_ids.len());
        for id in &self.lasso.selected_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id)
                && let Some(st) = page.strokes.get(idx)
            {
                copied.push(st.clone());
            }
        }
        if copied.is_empty() {
            return 0;
        }
        let count = copied.len() as u32;
        self.lasso_clipboard = copied;
        count
    }

    pub fn lasso_has_clipboard(&self) -> bool {
        !self.lasso_clipboard.is_empty()
    }

    pub fn lasso_duplicate(&mut self, offset_x: f32, offset_y: f32) -> NotatorRect {
        if self.lasso.transform_origin.is_some() {
            let _ = self.lasso_commit_transform();
        }
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso.selected_ids.is_empty() {
            return NotatorRect::EMPTY;
        }
        let ox = if offset_x.is_finite() { offset_x } else { 0.0 };
        let oy = if offset_y.is_finite() { offset_y } else { 0.0 };

        let mut added = Vec::with_capacity(self.lasso.selected_ids.len());
        let mut new_selected_ids = Vec::with_capacity(self.lasso.selected_ids.len());
        let mut dirty = NotatorRect::EMPTY;

        let source_ids = self.lasso.selected_ids.clone();
        for id in source_ids {
            let Some(&idx) = page.stroke_index_by_id.get(&id) else {
                continue;
            };
            let Some(mut cloned) = page.strokes.get(idx).cloned() else {
                continue;
            };
            cloned.id = page.alloc_id();
            cloned.translate(ox, oy);
            dirty = dirty.union(cloned.bounds);
            new_selected_ids.push(cloned.id);
            added.push(cloned);
        }

        if added.is_empty() {
            return NotatorRect::EMPTY;
        }

        for st in &added {
            page.push_stroke(st.clone());
        }
        for p in &mut self.lasso.outline {
            p.x += ox;
            p.y += oy;
        }
        self.lasso.selected_ids = new_selected_ids;
        self.lasso.pending_dx = 0.0;
        self.lasso.pending_dy = 0.0;
        self.lasso.transform_origin = None;
        self.lasso.outline_origin = None;
        page.push_undo(UndoCommand::AddStrokes(added));
        dirty
    }

    pub fn lasso_paste(&mut self, center_x: f32, center_y: f32) -> NotatorRect {
        if self.lasso.transform_origin.is_some() {
            let _ = self.lasso_commit_transform();
        }
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso_clipboard.is_empty() {
            return NotatorRect::EMPTY;
        }
        let mut clip_bounds = NotatorRect::EMPTY;
        for st in &self.lasso_clipboard {
            clip_bounds = clip_bounds.union(st.bounds);
        }
        if clip_bounds.is_empty() {
            return NotatorRect::EMPTY;
        }
        let cx = if center_x.is_finite() { center_x } else { 0.0 };
        let cy = if center_y.is_finite() { center_y } else { 0.0 };
        let clip_cx = 0.5 * (clip_bounds.min_x + clip_bounds.max_x);
        let clip_cy = 0.5 * (clip_bounds.min_y + clip_bounds.max_y);
        let dx = cx - clip_cx;
        let dy = cy - clip_cy;

        let mut added = Vec::with_capacity(self.lasso_clipboard.len());
        let mut new_selected_ids = Vec::with_capacity(self.lasso_clipboard.len());
        let mut dirty = NotatorRect::EMPTY;

        for st in &self.lasso_clipboard {
            let mut cloned = st.clone();
            cloned.id = page.alloc_id();
            cloned.translate(dx, dy);
            dirty = dirty.union(cloned.bounds);
            new_selected_ids.push(cloned.id);
            added.push(cloned);
        }

        for st in &added {
            page.push_stroke(st.clone());
        }
        self.lasso.outline.clear();
        self.lasso.selected_ids = new_selected_ids;
        self.lasso.pending_dx = 0.0;
        self.lasso.pending_dy = 0.0;
        self.lasso.transform_origin = None;
        self.lasso.outline_origin = None;
        page.push_undo(UndoCommand::AddStrokes(added));
        dirty
    }

    pub fn lasso_delete_selected(&mut self) -> NotatorRect {
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if self.lasso.selected_ids.is_empty() {
            return NotatorRect::EMPTY;
        }
        let selected: HashSet<u64> = self.lasso.selected_ids.drain(..).collect();
        self.lasso.outline.clear();
        self.lasso.pending_dx = 0.0;
        self.lasso.pending_dy = 0.0;
        self.lasso.transform_origin = None;
        self.lasso.outline_origin = None;

        let mut removed = Vec::new();
        let mut kept = Vec::with_capacity(page.strokes.len());
        let mut dirty = NotatorRect::EMPTY;
        let old_strokes = std::mem::take(&mut page.strokes);
        for (idx, st) in old_strokes.into_iter().enumerate() {
            if selected.contains(&st.id) {
                dirty = dirty.union(st.bounds);
                page.spatial.remove(st.id);
                removed.push((idx, st));
            } else {
                kept.push(st);
            }
        }
        page.strokes = kept;
        page.rebuild_stroke_index();
        if !removed.is_empty() {
            page.push_undo(UndoCommand::EraseStrokes(removed));
        }
        dirty
    }

    pub fn lasso_clear(&mut self) {
        self.lasso = LassoState::default();
    }

    // ---- Undo / Redo & Page Utilities ----

    pub fn can_undo(&self) -> bool {
        self.page
            .as_ref()
            .is_some_and(|p| !p.undo_stack.is_empty())
    }

    pub fn can_redo(&self) -> bool {
        self.page
            .as_ref()
            .is_some_and(|p| !p.redo_stack.is_empty())
    }

    pub fn undo(&mut self) -> NotatorRect {
        self.lasso_clear();
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        let Some(cmd) = page.undo_stack.pop() else {
            return NotatorRect::EMPTY;
        };
        let mut dirty = NotatorRect::EMPTY;
        match &cmd {
            UndoCommand::AddStroke(st) => {
                dirty = dirty.union(st.bounds);
                page.strokes.retain(|s| s.id != st.id);
                page.spatial.remove(st.id);
                page.rebuild_stroke_index();
            }
            UndoCommand::AddStrokes(added) => {
                let ids: HashSet<u64> = added.iter().map(|s| s.id).collect();
                for s in added {
                    dirty = dirty.union(s.bounds);
                    page.spatial.remove(s.id);
                }
                page.strokes.retain(|s| !ids.contains(&s.id));
                page.rebuild_stroke_index();
            }
            UndoCommand::EraseStrokes(removed) => {
                let mut sorted = removed.clone();
                sorted.sort_by_key(|(idx, _)| *idx);
                for (idx, st) in sorted {
                    dirty = dirty.union(st.bounds);
                    let pos = idx.min(page.strokes.len());
                    page.spatial.insert(st.id, st.bounds);
                    page.strokes.insert(pos, st);
                }
                page.rebuild_stroke_index();
            }
            UndoCommand::SplitStrokes { removed, added } => {
                let added_ids: HashSet<u64> = added.iter().map(|(_, s)| s.id).collect();
                for (_, s) in added {
                    dirty = dirty.union(s.bounds);
                    page.spatial.remove(s.id);
                }
                page.strokes.retain(|s| !added_ids.contains(&s.id));
                let mut sorted = removed.clone();
                sorted.sort_by_key(|(idx, _)| *idx);
                for (idx, st) in sorted {
                    dirty = dirty.union(st.bounds);
                    let pos = idx.min(page.strokes.len());
                    page.spatial.insert(st.id, st.bounds);
                    page.strokes.insert(pos, st);
                }
                page.rebuild_stroke_index();
            }
            UndoCommand::ReplaceStrokes { before, .. } => {
                for orig in before {
                    if let Some(&idx) = page.stroke_index_by_id.get(&orig.id)
                        && let Some(slot) = page.strokes.get_mut(idx)
                    {
                        dirty = dirty.union(slot.bounds).union(orig.bounds);
                        *slot = orig.clone();
                        page.spatial.insert(orig.id, orig.bounds);
                    }
                }
            }
            UndoCommand::TransformStrokes { ids, dx, dy } => {
                dirty = page.translate_strokes(ids, -*dx, -*dy);
            }
            UndoCommand::ClearPage(prev) => {
                page.strokes = prev.clone();
                for st in &page.strokes {
                    dirty = dirty.union(st.bounds);
                }
                page.rebuild_spatial();
                page.rebuild_stroke_index();
            }
        }
        page.redo_stack.push(cmd);
        page.dirty = true;
        dirty
    }

    pub fn redo(&mut self) -> NotatorRect {
        self.lasso_clear();
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        let Some(cmd) = page.redo_stack.pop() else {
            return NotatorRect::EMPTY;
        };
        let mut dirty = NotatorRect::EMPTY;
        match &cmd {
            UndoCommand::AddStroke(st) => {
                dirty = dirty.union(st.bounds);
                page.push_stroke(st.clone());
            }
            UndoCommand::AddStrokes(added) => {
                for st in added {
                    dirty = dirty.union(st.bounds);
                    page.push_stroke(st.clone());
                }
            }
            UndoCommand::EraseStrokes(removed) => {
                let ids: HashSet<u64> = removed.iter().map(|(_, s)| s.id).collect();
                for (_, s) in removed {
                    dirty = dirty.union(s.bounds);
                    page.spatial.remove(s.id);
                }
                page.strokes.retain(|s| !ids.contains(&s.id));
                page.rebuild_stroke_index();
            }
            UndoCommand::SplitStrokes { removed, added } => {
                let ids: HashSet<u64> = removed.iter().map(|(_, s)| s.id).collect();
                for (_, s) in removed {
                    dirty = dirty.union(s.bounds);
                    page.spatial.remove(s.id);
                }
                page.strokes.retain(|s| !ids.contains(&s.id));
                let mut sorted_added = added.clone();
                sorted_added.sort_by_key(|(idx, _)| *idx);
                for (idx, st) in sorted_added {
                    dirty = dirty.union(st.bounds);
                    let pos = idx.min(page.strokes.len());
                    page.spatial.insert(st.id, st.bounds);
                    page.strokes.insert(pos, st);
                }
                page.rebuild_stroke_index();
            }
            UndoCommand::ReplaceStrokes { after, .. } => {
                for next in after {
                    if let Some(&idx) = page.stroke_index_by_id.get(&next.id)
                        && let Some(slot) = page.strokes.get_mut(idx)
                    {
                        dirty = dirty.union(slot.bounds).union(next.bounds);
                        *slot = next.clone();
                        page.spatial.insert(next.id, next.bounds);
                    }
                }
            }
            UndoCommand::TransformStrokes { ids, dx, dy } => {
                dirty = page.translate_strokes(ids, *dx, *dy);
            }
            UndoCommand::ClearPage(_) => {
                for st in &page.strokes {
                    dirty = dirty.union(st.bounds);
                }
                page.strokes.clear();
                page.spatial.clear();
                page.stroke_index_by_id.clear();
            }
        }
        page.undo_stack.push(cmd);
        page.dirty = true;
        dirty
    }

    pub fn insert_space(
        &mut self,
        page_id: &str,
        y: f32,
        dy: f32,
        page_height: f32,
    ) -> Result<NotatorRect, &'static str> {
        self.clear_error();
        if self.active_ink.is_some()
            || self.active_eraser.is_some()
            || self.lasso.transform_origin.is_some()
            || self.lasso.pending_dx != 0.0
            || self.lasso.pending_dy != 0.0
        {
            return Err("Finish the current gesture first.");
        }
        let page = self.page.as_mut().filter(|p| p.page_id == page_id).ok_or("Page changed.")?;
        if !page_height.is_finite() || !(0.0..page_height).contains(&y) || !dy.is_finite() || dy <= 0.0 {
            return Err("Choose a gap on the page.");
        }

        // Check the entire cut before moving any ink. A stroke straddling the cut
        // could otherwise separate part of a letter or a diagram from its neighbors.
        let mut ids = Vec::new();
        for st in &page.strokes {
            if st.bounds.max_y < y {
                continue;
            }
            if st.bounds.min_y <= y {
                return Err("Choose a gap between lines.");
            }
            if st.bounds.max_y + dy > page_height {
                return Err("No room at the bottom of the page.");
            }
            ids.push(st.id);
        }
        if ids.is_empty() {
            return Err("No ink below this point.");
        }
        let dirty = page.translate_strokes(&ids, 0.0, dy);
        page.push_undo(UndoCommand::TransformStrokes { ids, dx: 0.0, dy });
        self.lasso_clear();
        Ok(dirty)
    }

    pub fn page_clear(&mut self) -> NotatorRect {
        self.lasso_clear();
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        if page.strokes.is_empty() {
            return NotatorRect::EMPTY;
        }
        let mut dirty = NotatorRect::EMPTY;
        for st in &page.strokes {
            dirty = dirty.union(st.bounds);
        }
        let prev = std::mem::take(&mut page.strokes);
        page.spatial.clear();
        page.stroke_index_by_id.clear();
        page.push_undo(UndoCommand::ClearPage(prev));
        dirty
    }

    pub(crate) fn add_agent_ink(
        &mut self,
        id: &str,
        size: NotatorPoint2D,
        points: &[NotatorPoint2D],
        lengths: &[u32],
    ) -> NotatorRect {
        let Some(page) = self.page.as_mut() else {
            return NotatorRect::EMPTY;
        };
        if page.page_id != id
            || self.active_ink.is_some()
            || self.active_eraser.is_some()
            || self.lasso.transform_origin.is_some()
            || !(1.0..=14400.0).contains(&size.x)
            || !(1.0..=14400.0).contains(&size.y)
            || !(1..=32).contains(&lengths.len())
            || points.len() > 1024
            || lengths.iter().any(|&n| !(2..=512).contains(&n))
            || lengths.iter().sum::<u32>() as usize != points.len()
            || points
                .iter()
                .any(|p| !(0.0..=size.x).contains(&p.x) || !(0.0..=size.y).contains(&p.y))
        {
            return NotatorRect::EMPTY;
        }
        // Bound tessellation work as well as payload size before touching history.
        let mut paths = Vec::with_capacity(lengths.len());
        let mut start = 0;
        let mut length = 0.0;
        for &count in lengths {
            let end = start + count as usize;
            let path = &points[start..end];
            let distance: f32 = path
                .windows(2)
                .map(|p| (p[1].x - p[0].x).hypot(p[1].y - p[0].y))
                .sum();
            length += distance;
            if distance < 0.1 || length > 4096.0 {
                return NotatorRect::EMPTY;
            }
            paths.push(path);
            start = end;
        }
        let style = StrokeStyle {
            pen_v2: false,
            density: 0,
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            color: [0.85, 0.38, 0.23, 1.0],
            pressure_sensitivity: 0.0,
            tilt_sensitivity: 0.0,
        };
        let mut dirty = NotatorRect::EMPTY;
        let mut added = Vec::with_capacity(paths.len());
        for path in paths {
            let samples = path
                .iter()
                .enumerate()
                .map(|(i, p)| {
                    StrokePoint::from_input(NotatorInputSample {
                        x: p.x,
                        y: p.y,
                        timestamp: i as f64 / 120.0,
                        ..Default::default()
                    })
                })
                .collect();
            let stroke = CommittedStroke::new(page.alloc_id(), style, samples);
            dirty = dirty.union(stroke.bounds);
            page.push_stroke(stroke.clone());
            added.push(stroke);
        }
        page.push_undo(UndoCommand::AddStrokes(added));
        dirty
    }

    pub(crate) fn share_snapshot(&mut self, id: &str) -> Option<Vec<SnapshotStroke>> {
        self.clear_error();
        let page = self.page.as_ref()?;
        if page.page_id != id
            || self.active_ink.is_some()
            || self.active_eraser.is_some()
            || self.lasso.transform_origin.is_some()
        {
            return None;
        }
        Some(page.snapshot_strokes(None))
    }

    pub fn page_stroke_count(&self) -> u32 {
        self.page.as_ref().map_or(0, |p| p.strokes.len() as u32)
    }

    pub fn page_encoded_byte_size(&self) -> u64 {
        self.page
            .as_ref()
            .map_or(0, |p| p.encode_blob().len() as u64)
    }

    pub fn export_page_strokes_json(&mut self, page_id: &str) -> Result<String, String> {
        self.clear_error();
        self.flush_page_for_barrier(page_id)?;
        let info = self
            .storage
            .get_page_info(page_id)?
            .ok_or_else(|| "page not found".to_string())?;

        let stored: Vec<StoredStroke> = if let Some(page) = self
            .page
            .as_ref()
            .filter(|p| p.page_id == page_id)
            .or_else(|| self.neighbor_pages.iter().find(|p| p.page_id == page_id))
        {
            page.strokes.iter().map(CommittedStroke::to_stored).collect()
        } else {
            let blob = self.storage.load_page_blob(page_id)?;
            decode_page_strokes(&blob)?
        };

        let export_strokes = stored
            .into_iter()
            .map(|s| {
                let (line, opacity) = pdf_stroke(&s.points, s.style);
                let pts = line
                    .into_iter()
                    .map(|(x, y, w)| ExportPoint { x, y, w })
                    .collect();
                ExportStroke {
                    tool: s.style.tool as u32,
                    r: s.style.color[0],
                    g: s.style.color[1],
                    b: s.style.color[2],
                    a: opacity,
                    width_pt: s.style.width_pt,
                    is_highlighter: s.style.tool.is_highlighter(),
                    points: pts,
                }
            })
            .collect();

        let doc = ExportPage {
            page_id: info.id,
            width_pt: info.width_pt,
            height_pt: info.height_pt,
            surface: info.surface,
            template: info.template,
            pdf_asset_id: info.pdf_asset_id,
            pdf_page_index: info.pdf_page_index,
            right_margin_pt: info.right_margin_pt,
            strokes: export_strokes,
        };
        serde_json::to_string(&doc).map_err(|e| format!("json serialize error: {e}"))
    }
}

impl Drop for NotatorEngine {
    fn drop(&mut self) {
        let _ = self.enqueue_all_dirty_pages();
        if let Some(mut writer) = self.writer.take() {
            let _ = writer.shutdown_and_join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draw_stroke(engine: &mut NotatorEngine, coords: &[(f32, f32)], dt: f64) -> NotatorStrokeUpdateResult {
        let first = NotatorInputSample {
            x: coords[0].0,
            y: coords[0].1,
            timestamp: 0.0,
            force: 0.6,
            ..Default::default()
        };
        engine.stroke_begin(first);
        let rest: Vec<NotatorInputSample> = coords[1..]
            .iter()
            .enumerate()
            .map(|(i, &(x, y))| NotatorInputSample {
                x,
                y,
                timestamp: (i + 1) as f64 * dt,
                force: 0.6,
                ..Default::default()
            })
            .collect();
        engine.stroke_append(&rest);
        engine.stroke_end()
    }

    #[test]
    fn shading_over_ink_draws_while_upright_scribbling_erases() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine.create_notebook(
            "Graphite", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank,
        ).unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        draw_stroke(&mut engine, &[(50., 100.), (120., 100.), (180., 100.)], 0.01);
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Pencil,
            tilt_sensitivity: 1.,
            ..Default::default()
        });
        for altitude in [0.35, 1.15] {
            let samples: Vec<_> = (0..=40).map(|i| {
                let t = (i % 16) as f32;
                NotatorInputSample {
                    x: 150. - (8. - t).abs() * 10.,
                    y: if i % 16 < 8 { 92. + 2. * t } else { 108. - 2. * (t - 8.) },
                    timestamp: i as f64 * 0.008, altitude, ..Default::default()
                }
            }).collect();
            engine.stroke_begin(samples[0]);
            engine.stroke_append(&samples[1..]);
            let result = engine.stroke_end();
            if altitude < 0.5 {
                assert_eq!(result.erased_by_scribble, 0);
                assert_eq!(engine.page_stroke_count(), 2);
                engine.undo();
                assert_eq!(engine.page_stroke_count(), 1);
            } else {
                assert_eq!(result.erased_by_scribble, 1);
                assert_eq!(engine.page_stroke_count(), 0);
            }
        }
    }

    #[test]
    fn agent_paths_fail_atomically_and_never_interrupt_a_stroke() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let id = engine
            .create_notebook(
                "Test",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap()
            .first_page_id;
        engine.open_page(&id).unwrap();
        let size = NotatorPoint2D::new(612.0, 792.0);
        let a = NotatorPoint2D::new(10.0, 10.0);
        let b = NotatorPoint2D::new(25.0, 25.0);
        let bad = NotatorPoint2D::new(f32::NAN, 10.0);
        assert!(
            engine
                .add_agent_ink(&id, size, &[a, b, a, bad], &[2, 2])
                .is_empty()
        );
        assert!(engine.add_agent_ink(&id, size, &[a, b], &[3]).is_empty());
        assert!(
            engine
                .add_agent_ink("wrong", size, &[a, b], &[2])
                .is_empty()
        );
        assert!(
            engine
                .add_agent_ink(&id, size, &[a, size, a, size, a, size], &[6])
                .is_empty()
        );
        engine.stroke_begin(NotatorInputSample::default());
        assert!(engine.share_snapshot(&id).is_none());
        assert!(engine.add_agent_ink(&id, size, &[a, b], &[2]).is_empty());
        engine.stroke_cancel();
        assert_eq!(engine.page_stroke_count(), 0);
        assert!(!engine.can_undo());
        assert!(
            !engine
                .add_agent_ink(&id, size, &[a, b, b, a], &[2, 2])
                .is_empty()
        );
        assert_eq!(engine.page_stroke_count(), 2);
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 0);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 2);
    }

    #[test]
    fn scribble_sweeps_crossed_ink_after_a_pause_until_lift_or_cancel() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Test", None, NotatorPaperSurface::WarmAlabaster, NotatorPaperTemplate::Dotted5mm)
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        for x in [100.0, 200.0, 300.0] {
            draw_stroke(&mut engine, &[(x, 50.0), (x, 150.0)], 0.01);
        }
        draw_stroke(&mut engine, &[(250.0, 120.0), (250.0, 150.0)], 0.01);
        let sample = |x, timestamp| NotatorInputSample {
            x,
            y: 100.0,
            timestamp,
            force: 0.6,
            ..Default::default()
        };
        let scribble = |engine: &mut NotatorEngine, x: f32, start: f64| {
            for i in 0..=60 {
                let offset = ((i % 20) as f32 - 10.0).abs() * 6.0 - 30.0;
                engine.stroke_append(&[sample(x + offset, start + i as f64 * 0.005)]);
            }
        };

        engine.stroke_begin(sample(130.0, 0.0));
        scribble(&mut engine, 100.0, 0.01);
        let first = engine.scribble_highlight_vertices().len();
        assert!(first > 0);
        let paused = engine.stroke_append(&[sample(130.0, 1.5)]);
        assert_eq!(paused.scribble_active, 1);
        assert_eq!(paused.scribble_target_count, 1);
        assert_eq!(engine.stroke_set_predicted(&[]).scribble_active, 1);
        assert_eq!(engine.stroke_hold_snap().scribble_active, 1);
        assert_eq!(engine.scribble_highlight_vertices().len(), first);
        // Only the real path counts, including crossings between samples.
        assert_eq!(engine.stroke_set_predicted(&[sample(330.0, 1.51)]).scribble_target_count, 1);
        assert_eq!(engine.stroke_append(&[sample(230.0, 2.5)]).scribble_target_count, 2);
        let sweep = engine.stroke_append(&[sample(330.0, 3.0), sample(230.0, 3.25)]);
        assert_eq!(sweep.scribble_target_count, 3);
        let sweep = engine.stroke_append(&[sample(330.0, 3.5)]);
        assert_eq!(sweep.scribble_target_count, 3);
        scribble(&mut engine, 300.0, 3.51);
        assert_eq!(engine.scribble_highlight_vertices().len(), first * 3);
        assert_eq!(engine.stroke_append(&[sample(330.0, 5.0)]).scribble_target_count, 3);
        assert_eq!(engine.stroke_end().erased_by_scribble, 1);
        assert_eq!(engine.page_stroke_count(), 1);
        assert_eq!(engine.page.as_ref().unwrap().strokes[0].points[0].x, 250.0);
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 4);

        engine.stroke_begin(sample(130.0, 6.0));
        scribble(&mut engine, 100.0, 6.01);
        assert!(!engine.scribble_highlight_vertices().is_empty());
        engine.stroke_cancel();
        assert!(engine.scribble_highlight_vertices().is_empty());
        draw_stroke(&mut engine, &[(50.0, 75.0), (150.0, 75.0)], 0.1);
        assert_eq!(engine.page_stroke_count(), 5);
    }

    #[test]
    fn atomic_undo_redo_and_scribble_erase_and_tile_pass_separation() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "Test",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        // 1. Draw an ink stroke + a highlighter stroke.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(50.0, 100.0), (120.0, 100.0), (180.0, 100.0)], 0.01);
        assert_eq!(engine.page_stroke_count(), 1);

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter,
            width_pt: 16.0,
            color_r: 0.95,
            color_g: 0.83,
            color_b: 0.37,
            color_a: 0.32,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(50.0, 140.0), (180.0, 140.0)], 0.01);
        assert_eq!(engine.page_stroke_count(), 2);

        // Verify tile query cleanly separates highlighter pass vs ink pass.
        let tile = NotatorRect::new(0.0, 0.0, 512.0, 512.0);
        let hl_count = engine
            .query_rect_vertices(tile, NotatorRenderPass::Highlighter)
            .len();
        let ink_count = engine.query_rect_vertices(tile, NotatorRenderPass::Ink).len();
        let all_count = engine.query_rect_vertices(tile, NotatorRenderPass::All).len();
        assert!(hl_count > 0 && ink_count > 0);
        assert_eq!(hl_count + ink_count, all_count);

        // 2. Scribble-to-Erase over the ink stroke -> atomically erases without adding scribble.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            scribble_to_erase_enabled: 1,
            ..Default::default()
        });
        let scribble_pts = [
            (70.0, 92.0),
            (150.0, 108.0),
            (72.0, 106.0),
            (148.0, 93.0),
            (74.0, 109.0),
            (146.0, 95.0),
        ];
        // Interpolate densely so timestamps & steps match real 240Hz Apple Pencil scribble.
        let mut dense = Vec::new();
        for w in scribble_pts.windows(2) {
            for s in 0..8 {
                let t = s as f32 / 8.0;
                dense.push((w[0].0 + (w[1].0 - w[0].0) * t, w[0].1 + (w[1].1 - w[0].1) * t));
            }
        }
        dense.push(*scribble_pts.last().unwrap());
        let res = draw_stroke(&mut engine, &dense, 0.008);
        assert_eq!(res.erased_by_scribble, 1);
        assert_eq!(engine.page_stroke_count(), 1); // Only highlighter remains

        // Undo restores the erased stroke in ONE atomic step.
        assert!(engine.can_undo());
        let undo_dirty = engine.undo();
        assert!(!undo_dirty.is_empty());
        assert_eq!(engine.page_stroke_count(), 2);

        // Redo re-erases it.
        assert!(engine.can_redo());
        let redo_dirty = engine.redo();
        assert!(!redo_dirty.is_empty());
        assert_eq!(engine.page_stroke_count(), 1);

        // 3. Persistence roundtrip
        assert!(engine.save_active_page().unwrap());
        engine.open_page(&nb.first_page_id).unwrap();
        assert_eq!(engine.page_stroke_count(), 1);

        // 4. PDF vector export JSON
        let export_json = engine.export_page_strokes_json(&nb.first_page_id).unwrap();
        assert!(export_json.contains("\"is_highlighter\":true"));
    }

    #[test]
    fn zoomed_scribble_with_a_wide_nib_spares_a_nearby_dot() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Dots", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank)
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        for y in [60.0, 60.75] {
            draw_stroke(&mut engine, &[(50.0, y)], 0.01);
        }

        engine.set_brush(NotatorBrushConfig {
            width_pt: 8.0,
            smoothing: 0.0,
            ..Default::default()
        });
        let samples: [_; 11] = std::array::from_fn(|i| NotatorInputSample {
            x: [38.0, 50.0, 62.0, 50.0][i % 4],
            y: 60.0,
            timestamp: i as f64 * 0.02,
            ..Default::default()
        });
        engine.stroke_begin_at_zoom(samples[0], 4.0);
        let preview = engine.stroke_append(&samples[1..]);
        assert_eq!(preview.scribble_target_count, 1);
        assert_eq!(engine.stroke_end().erased_by_scribble, 1);
        let strokes = &engine.page.as_ref().unwrap().strokes;
        assert_eq!(strokes.len(), 1);
        assert_eq!(strokes[0].points[0].y, 60.75);
    }

    #[test]
    fn fine_precision_eraser_spares_adjacent_letter_and_cuts_only_the_nib_width() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Fine", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank)
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 1.0,
            smoothing: 0.0,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(20.0, 60.0), (80.0, 60.0)], 0.01);
        draw_stroke(&mut engine, &[(50.0, 61.0)], 0.01);
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 0.6,
            ..Default::default()
        });
        let hit = draw_stroke(&mut engine, &[(50.0, 60.0)], 0.01);
        assert_eq!(hit.committed_changed, 1);
        let strokes = &engine.page.as_ref().unwrap().strokes;
        assert_eq!(strokes.len(), 3, "adjacent dot was erased");
        assert!((strokes[0].points.last().unwrap().x - 49.2).abs() < 0.001);
        assert!((strokes[1].points[0].x - 50.8).abs() < 0.001);
        assert_eq!(strokes[2].points[0].y, 61.0);
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 2);
    }

    #[test]
    fn insert_space_moves_only_whole_strokes_and_refuses_partial_edits() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Space", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank)
            .unwrap();
        let id = &nb.first_page_id;
        engine.open_page(id).unwrap();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            smoothing: 0.0,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(30.0, 100.0), (32.0, 120.0)], 0.01);
        draw_stroke(&mut engine, &[(24.0, 40.0)], 0.01);
        draw_stroke(&mut engine, &[(50.0, 752.0)], 0.01);
        engine.save_active_page().unwrap();
        let original = engine.page.as_ref().unwrap().encode_blob();
        let undo_count = engine.page.as_ref().unwrap().undo_stack.len();
        for (y, dy) in [(110.0, 28.0), (80.0, 40.0), (780.0, 1.0), (-1.0, 28.0),
                         (80.0, -1.0), (f32::NAN, 28.0), (80.0, f32::INFINITY)] {
            assert!(engine.insert_space(id, y, dy, 792.0).is_err());
        }
        assert!(engine.insert_space("stale", 80.0, 28.0, 792.0).is_err());
        let page = engine.page.as_ref().unwrap();
        assert_eq!(page.encode_blob(), original);
        assert_eq!(page.undo_stack.len(), undo_count);
        assert!(!page.dirty);

        let dirty = engine.insert_space(id, 80.0, 28.0, 792.0).unwrap();
        assert!(dirty.min_y < 100.0 && dirty.max_y > 780.0);
        let page = engine.page.as_ref().unwrap();
        assert!(page.dirty);
        assert_eq!(page.undo_stack.len(), undo_count + 1);
        assert_eq!(page.strokes[0].points[0].y, 128.0);
        assert_eq!(page.strokes[1].points[0].y, 40.0);
        assert_eq!(page.strokes[2].points[0].y, 780.0);
        let moved = page.encode_blob();
        assert!(!engine.hover_hit_vertices(50.0, 780.0, 4.0).is_empty());
        assert!(engine.hover_hit_vertices(50.0, 752.0, 4.0).is_empty());
        engine.undo();
        assert_eq!(engine.page.as_ref().unwrap().encode_blob(), original);
        engine.redo();
        assert_eq!(engine.page.as_ref().unwrap().encode_blob(), moved);
    }

    #[test]
    fn precision_eraser_and_lasso_translate_and_undo() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "Edit",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            ..Default::default()
        });
        let line: Vec<(f32, f32)> = (0..=20).map(|i| (20.0 + i as f32 * 5.0, 60.0)).collect();
        draw_stroke(&mut engine, &line, 0.005);
        assert_eq!(engine.page_stroke_count(), 1);

        // Neither end of this sweep touches the line. The path crosses it between samples.
        let sweep = [(70.0, 50.0), (70.0, 70.0)];
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserStroke,
            width_pt: 14.0,
            ..Default::default()
        });
        let miss = draw_stroke(&mut engine, &[(70.0, 40.0), (70.0, 51.9)], 0.01);
        assert_eq!(miss.committed_changed, 0);
        assert!(miss.dirty_rect.is_empty());
        let hit = draw_stroke(&mut engine, &sweep, 0.01);
        assert_eq!(hit.committed_changed, 1, "stroke eraser skipped the crossing");
        assert_eq!(engine.page_stroke_count(), 0);
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 1);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 0);
        engine.undo();

        // Precision erase through the middle (x=70, y=60) splits into 2 strokes.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 14.0,
            ..Default::default()
        });
        let cut = draw_stroke(&mut engine, &sweep, 0.01);
        assert_eq!(cut.committed_changed, 1);
        assert_eq!(engine.page_stroke_count(), 2);
        let fragments = &engine.page.as_ref().unwrap().strokes;
        assert!((fragments[0].points.last().unwrap().x - 62.0).abs() < 0.001);
        assert!((fragments[1].points[0].x - 78.0).abs() < 0.001);

        // Lasso around left fragment and translate it.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Lasso,
            ..Default::default()
        });
        draw_stroke(
            &mut engine,
            &[(10.0, 40.0), (65.0, 40.0), (65.0, 80.0), (10.0, 80.0)],
            0.01,
        );
        assert_eq!(engine.lasso_selected_count(), 1);
        let moved_dirty = engine.lasso_translate(0.0, 40.0);
        assert!(!moved_dirty.is_empty());
        assert!(engine.lasso_commit_transform());

        // Undo move, then undo split -> back to 1 original stroke!
        engine.undo();
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 1);
    }

    fn layer_page() -> NotatorEngine {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Layers", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank)
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            smoothing: 0.0,
            ..Default::default()
        });
        engine
    }

    fn layer_brush() -> NotatorBrushConfig {
        NotatorBrushConfig { tool: NotatorToolKind::EraserLayer, width_pt: 10.0, ..Default::default() }
    }

    #[test]
    fn layer_eraser_keeps_the_upright_under_a_crossbar_until_lift() {
        let mut engine = layer_page();
        draw_stroke(&mut engine, &[(100.0, 40.0), (100.0, 160.0)], 0.01);
        draw_stroke(&mut engine, &[(40.0, 100.0), (160.0, 100.0)], 0.01);
        let original = engine.page.as_ref().unwrap().encode_blob();
        let upright = engine.page.as_ref().unwrap().strokes[0].clone();
        engine.set_brush(layer_brush());
        let touch = |x| NotatorInputSample { x, y: 100.0, ..Default::default() };
        engine.stroke_begin(touch(100.0));
        engine.stroke_append(&[touch(100.0), touch(120.0), touch(90.0)]);
        engine.stroke_append(&[touch(100.0)]);
        assert_eq!(engine.stroke_end().committed_changed, 1);
        let page = engine.page.as_ref().unwrap();
        assert_eq!(page.strokes.len(), 3);
        assert_eq!(page.strokes[0].id, upright.id);
        assert_eq!(page.strokes[0].points, upright.points);
        assert!((page.strokes[1].points.last().unwrap().x - 84.0).abs() < 0.001);
        assert!((page.strokes[2].points[0].x - 126.0).abs() < 0.001);
        let erased = page.encode_blob();
        engine.undo();
        assert_eq!(engine.page.as_ref().unwrap().encode_blob(), original);
        engine.redo();
        assert_eq!(engine.page.as_ref().unwrap().encode_blob(), erased);
        draw_stroke(&mut engine, &[(100.0, 100.0)], 0.01);
        assert_eq!(engine.page_stroke_count(), 4);
    }

    #[test]
    fn layer_eraser_handles_separate_stacks_between_samples_and_retraces() {
        let mut engine = layer_page();
        for x in [40.0, 180.0] {
            for _ in 0..2 {
                draw_stroke(&mut engine, &[(x, 100.0)], 0.01);
            }
        }
        let ids: Vec<_> = engine.page.as_ref().unwrap().strokes.iter().map(|s| s.id).collect();
        engine.set_brush(layer_brush());
        draw_stroke(&mut engine, &[(0.0, 100.0), (240.0, 100.0), (0.0, 100.0)], 0.01);
        let page = engine.page.as_ref().unwrap();
        assert!(page.strokes.iter().map(|s| s.id).eq([ids[0], ids[2]]));
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 4);
    }

    #[test]
    fn layer_eraser_swiping_across_a_thin_line_does_not_cut_the_highlight_below() {
        let mut engine = layer_page();
        let line = [(20.0, 100.0), (180.0, 100.0)];
        draw_stroke(&mut engine, &line, 0.01);
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter, width_pt: 12.0, ..Default::default()
        });
        draw_stroke(&mut engine, &line, 0.01);
        let highlight = engine.page.as_ref().unwrap().strokes[1].id;
        engine.set_brush(layer_brush());
        draw_stroke(&mut engine, &[(100.0, 40.0), (100.0, 160.0)], 0.01);
        let strokes = &engine.page.as_ref().unwrap().strokes;
        assert_eq!(strokes.len(), 3);
        assert_eq!(strokes[2].id, highlight);
    }

    #[test]
    fn layer_eraser_follows_render_order_and_highlighter_filter() {
        let mut engine = layer_page();
        let dot = [(60.0, 60.0)];
        draw_stroke(&mut engine, &dot, 0.01);
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter, width_pt: 12.0, ..Default::default()
        });
        draw_stroke(&mut engine, &dot, 0.01);
        draw_stroke(&mut engine, &dot, 0.01);
        let ids: Vec<_> = engine.page.as_ref().unwrap().strokes.iter().map(|s| s.id).collect();
        for (highlighter_only, remaining) in [(0, [ids[1], ids[2]]), (1, [ids[0], ids[1]])] {
            engine.set_brush(NotatorBrushConfig {
                eraser_highlighter_only: highlighter_only,
                ..layer_brush()
            });
            draw_stroke(&mut engine, &dot, 0.01);
            let page = engine.page.as_ref().unwrap();
            assert!(page.strokes.iter().map(|s| s.id).eq(remaining));
            engine.undo();
        }
    }

    #[test]
    fn eraser_sweeps_across_grid_cells_cut_sparse_ink_and_dots() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook("Sweep", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank)
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            smoothing: 0.0,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(20.0, 60.0), (520.0, 60.0)], 0.01);
        draw_stroke(&mut engine, &[(74.0, 100.0)], 0.01);
        draw_stroke(&mut engine, &[(78.1, 100.0)], 0.01);

        for tool in [NotatorToolKind::EraserStroke, NotatorToolKind::EraserPrecision] {
            engine.set_brush(NotatorBrushConfig { tool, width_pt: 14.0, ..Default::default() });
            let result = draw_stroke(&mut engine, &[(70.0, -80.0), (70.0, 260.0)], 0.01);
            assert_eq!(result.committed_changed, 1, "{tool:?} missed the sparse crossing");
            let strokes = &engine.page.as_ref().unwrap().strokes;
            assert_eq!(strokes.last().unwrap().points[0].x, 78.1);
            if tool == NotatorToolKind::EraserPrecision {
                assert_eq!(strokes.len(), 3);
                assert!((strokes[0].points.last().unwrap().x - 62.0).abs() < 0.001);
                assert!((strokes[1].points[0].x - 78.0).abs() < 0.001);
            } else {
                assert_eq!(strokes.len(), 1);
            }
            engine.undo();
            assert_eq!(engine.page_stroke_count(), 3);
            assert_eq!(engine.page.as_ref().unwrap().strokes[1].points[0].x, 74.0);
        }
    }

    #[test]
    fn late_estimation_patch_updates_committed_stroke_and_returns_tight_dirty_rect() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "Est",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 3.0,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample {
            x: 10.0,
            y: 50.0,
            timestamp: 0.0,
            force: 0.2,
            estimation_id: 5001,
            ..Default::default()
        });
        engine.stroke_append(&[
            NotatorInputSample {
                x: 40.0,
                y: 50.0,
                timestamp: 0.01,
                force: 0.2,
                estimation_id: 5002,
                ..Default::default()
            },
            NotatorInputSample {
                x: 70.0,
                y: 50.0,
                timestamp: 0.02,
                force: 0.2,
                estimation_id: 5003,
                ..Default::default()
            },
        ]);
        engine.stroke_end();

        // Patch arrives AFTER stroke_end!
        let dirty = engine.update_estimated_sample(NotatorInputSample {
            force: 1.0,
            altitude: 0.8,
            estimation_id: 5002,
            ..Default::default()
        });
        assert!(!dirty.is_empty());
        assert!(dirty.min_x <= 40.0 && dirty.max_x >= 40.0);
    }

    #[test]
    fn eraser_highlighter_only_skips_ink_and_erases_only_highlighters() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "HLFilter",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        // Draw one pen stroke and one overlapping highlighter stroke along y = 100.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample { x: 20.0, y: 100.0, timestamp: 0.0, ..Default::default() });
        engine.stroke_append(&[NotatorInputSample { x: 120.0, y: 100.0, timestamp: 0.02, ..Default::default() }]);
        engine.stroke_end();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter,
            width_pt: 14.0,
            color_a: 0.35,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample { x: 20.0, y: 100.0, timestamp: 0.1, ..Default::default() });
        engine.stroke_append(&[NotatorInputSample { x: 120.0, y: 100.0, timestamp: 0.12, ..Default::default() }]);
        engine.stroke_end();
        assert_eq!(engine.page_stroke_count(), 2);

        // Enable highlighter-only stroke eraser.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserStroke,
            width_pt: 16.0,
            eraser_highlighter_only: 1,
            ..Default::default()
        });
        assert!(!engine.hover_hit_vertices(70.0, 100.0, 10.0).is_empty());
        draw_stroke(&mut engine, &[(70.0, 78.0), (70.0, 122.0)], 0.01);

        // Highlighter was erased; pen stroke remains untouched and is ignored by hover hit.
        assert_eq!(engine.page_stroke_count(), 1);
        assert!(engine.hover_hit_vertices(70.0, 100.0, 10.0).is_empty());
        let ink_verts = engine.query_rect_vertices(
            NotatorRect::new(0.0, 0.0, 200.0, 200.0),
            NotatorRenderPass::Ink,
        );
        assert!(!ink_verts.is_empty());
    }

    #[test]
    fn duplicate_active_estimates_preserve_smoothed_ink_and_mesh_revision() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let samples: Vec<_> = (0..40)
            .map(|i| NotatorInputSample {
                x: i as f32 * 1.5,
                y: if i == 8 { 50.5 } else { 50.0 },
                timestamp: i as f64 / 240.0,
                estimation_id: i + 1,
                ..Default::default()
            })
            .collect();
        engine.stroke_begin(samples[0]);
        engine.stroke_append(&samples[1..]);
        let active = engine.active_ink.as_ref().unwrap();
        let (displayed, raw) = (active.points[8], active.raw_points[8]);
        assert_ne!(displayed.y, raw.y);

        let patch = NotatorInputSample {
            estimation_id: displayed.estimation_id,
            force: 0.8,
            altitude: 0.6,
            azimuth_x: 3.0,
            azimuth_y: 4.0,
            ..Default::default()
        };
        assert_eq!(engine.update_estimated_samples(&[patch]).active_changed, 1);
        let active = engine.active_ink.as_ref().unwrap();
        assert_eq!(active.points[8], corrected_dynamics(displayed, patch));
        assert_eq!(active.raw_points[8], corrected_dynamics(raw, patch));
        let revision = engine.active_prefix(0).0;
        let vertices = engine.active_vertices().to_vec();
        let duplicate = NotatorInputSample {
            azimuth_x: 6.0,
            azimuth_y: 8.0,
            ..patch
        };
        let result = engine.update_estimated_samples(&[duplicate, patch]);
        assert_eq!((result.active_changed, result.committed_changed), (0, 0));
        assert!(result.dirty_rect.is_empty());
        assert_eq!(engine.active_prefix(revision), (revision, vertices.len()));
        assert_eq!(engine.active_vertices(), vertices);

        let roll = NotatorInputSample {
            roll_angle: 0.7,
            ..samples[39]
        };
        let mixed = engine.update_estimated_samples(&[duplicate, roll]);
        assert_eq!(mixed.active_changed, 1);
        let active = engine.active_ink.as_ref().unwrap();
        assert_eq!(active.points[39].roll_angle, roll.roll_angle);
        assert_eq!(
            mixed.dirty_rect,
            PageDocument::stroke_bounds_for_window(&active.points, 39, active.style.width_pt)
        );
        let fresh = tessellate_stroke(&active.points, active.style, false);
        assert_eq!(engine.active_vertices(), fresh.vertices);
    }

    #[test]
    fn batched_estimation_distinguishes_active_vs_committed_and_preserves_parity() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "BatchEst",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.8,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });

        engine.stroke_begin(NotatorInputSample {
            x: 10.0,
            y: 50.0,
            timestamp: 0.0,
            force: 0.25,
            estimation_id: 9001,
            ..Default::default()
        });
        let batch: Vec<NotatorInputSample> = (1..=12)
            .map(|i| NotatorInputSample {
                x: 10.0 + i as f32 * 5.0,
                y: 50.0 + (i as f32 * 0.4).sin() * 4.0,
                timestamp: i as f64 / 240.0,
                force: 0.25,
                estimation_id: 9001 + i as u64,
                ..Default::default()
            })
            .collect();
        engine.stroke_append(&batch);

        let verts_before: Vec<NotatorInkVertex> = engine.active_vertices().to_vec();

        // 1. Mid-stroke batched estimation update: MUST set active_changed=1, committed_changed=0!
        let active_patches = [
            NotatorInputSample {
                force: 1.0,
                altitude: 0.7,
                estimation_id: 9009,
                ..Default::default()
            },
            NotatorInputSample {
                force: 1.1,
                altitude: 0.6,
                estimation_id: 9011,
                ..Default::default()
            },
        ];
        let res_active = engine.update_estimated_samples(&active_patches);
        assert_eq!(res_active.active_changed, 1);
        assert_eq!(
            res_active.committed_changed, 0,
            "active-only estimation patch must NEVER trigger committed TileCache invalidation"
        );
        assert!(!res_active.dirty_rect.is_empty());
        assert_ne!(
            engine.active_vertices(),
            verts_before.as_slice(),
            "patched active stroke vertices must reflect updated force"
        );

        // 2. End stroke, then send post-lift estimation patch: MUST set committed_changed=1, active_changed=0!
        engine.stroke_end();
        let res_committed = engine.update_estimated_samples(&[NotatorInputSample {
            force: 0.95,
            altitude: 0.5,
            estimation_id: 9005,
            ..Default::default()
        }]);
        assert_eq!(res_committed.active_changed, 0);
        assert_eq!(res_committed.committed_changed, 1);
        assert!(!res_committed.dirty_rect.is_empty());

        // 3. Start a new stroke and send a mixed batch patching BOTH committed + active!
        let reused = NotatorInputSample {
            x: 10.0,
            y: 120.0,
            timestamp: 1.0,
            force: 0.3,
            estimation_id: 9005,
            ..Default::default()
        };
        engine.stroke_begin(reused);
        engine.stroke_append(&[NotatorInputSample {
            x: 35.0,
            y: 120.0,
            timestamp: 1.01,
            force: 0.3,
            estimation_id: 9102,
            ..Default::default()
        }]);
        let res_mixed = engine.update_estimated_samples(&[
            NotatorInputSample {
                force: 0.9,
                estimation_id: 9006, // committed stroke
                ..Default::default()
            },
            NotatorInputSample {
                force: 0.95,
                estimation_id: 9102, // active stroke
                ..Default::default()
            },
        ]);
        assert_eq!(res_mixed.active_changed, 1);
        assert_eq!(res_mixed.committed_changed, 1);

        // A matching active ID takes priority even when the packet is a duplicate.
        let correction = NotatorInputSample {
            estimation_id: 9007,
            force: 0.8,
            ..Default::default()
        };
        let result = engine.update_estimated_samples(&[reused, correction]);
        assert_eq!((result.active_changed, result.committed_changed), (0, 1));
        let points = &engine.page.as_ref().unwrap().strokes[0].points;
        let force = |id| points.iter().find(|p| p.estimation_id == id).unwrap().force;
        assert_eq!(force(9005), 0.95);
        assert_eq!(force(9007), 0.8);
    }

    #[test]
    fn stabilizer_preserves_confirmed_turns_without_replaying_jitter() {
        for zoom in [1.0, 2.6, 4.0] {
            let mut engine = NotatorEngine::new(":memory:").unwrap();
            engine.set_brush(NotatorBrushConfig { smoothing: 0.35, ..Default::default() });
            let sample = |i: usize| NotatorInputSample {
                x: (i.min(16) as f32) / zoom,
                y: (i.saturating_sub(16) as f32 + if i == 8 { 0.5 } else { 0.0 }) / zoom,
                timestamp: i as f64 / 240.0,
                ..Default::default()
            };
            engine.stroke_begin_at_zoom(sample(0), zoom);
            for i in 1..=32 {
                engine.stroke_append(&[sample(i)]);
                let active = engine.active_ink.as_ref().unwrap();
                let fresh = tessellate_stroke(&active.points, active.style, false);
                assert_eq!(active.tess.vertices(), fresh.vertices);
            }
            let points = &engine.active_ink.as_ref().unwrap().points;
            assert!(points[8].y * zoom < 0.34);
            let distance = (points[16].x * zoom - 16.0).hypot(points[16].y * zoom);
            assert!(distance < 0.3, "right angle missed by {distance} at {zoom}x");
        }
    }

    #[test]
    fn corrected_pen_lifts_match_rebuilding_every_vertex_at_each_zoom() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine.create_notebook("Pen", None, NotatorPaperSurface::PurePaper, NotatorPaperTemplate::Blank).unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        for tool in [NotatorToolKind::FountainPen, NotatorToolKind::Ballpoint, NotatorToolKind::BrushPen, NotatorToolKind::Pencil] {
            engine.set_brush(NotatorBrushConfig {
                tool, smoothing: 0.35, scribble_to_erase_enabled: 0, ..Default::default()
            });
            for zoom in [1.0, 2.5, 6.0] {
                let sample = |i: u64| {
                    let t = i as f32;
                    NotatorInputSample {
                        x: 50.0 + (1.3 * t + 4.0 * (0.21 * t).sin()) / zoom,
                        y: 100.0 + 10.0 * (0.21 * t).cos() / zoom,
                        roll_angle: 0.02 * t,
                        timestamp: i as f64 / 240.0,
                        force: 0.5 + 0.2 * (0.1 * t).sin(),
                        estimation_id: i + 1,
                        ..Default::default()
                    }
                };
                engine.stroke_begin_at_zoom(sample(0), zoom);
                let (initial, _) = engine.active_prefix(0);
                for i in (1..301).step_by(2) {
                    engine.stroke_append(&[sample(i), sample(i + 1)]);
                }
                assert_eq!(engine.active_prefix(initial).1, 0);
                let (revision, _) = engine.active_prefix(0);
                let before = engine.active_vertices().to_vec();
                engine.update_estimated_sample(NotatorInputSample { force: 0.95, ..sample(90) });
                engine.stroke_append(&[sample(301), sample(302)]);
                let (_, prefix) = engine.active_prefix(revision);
                assert!(prefix > 0 && prefix < before.len() / 2);
                assert!(before[..prefix] == engine.active_vertices()[..prefix]);
                engine.stroke_end();
                let st = engine.page.as_ref().unwrap().strokes.last().unwrap();
                let fresh = tessellate_stroke(&st.points, st.style, true);
                assert!(st.vertices.as_slice() == fresh.vertices, "{tool:?} at {zoom}x");
                assert_eq!(st.bounds, fresh.bounds);
            }
        }
    }

    #[test]
    fn live_mesh_matches_fresh_tessellation_after_each_input_batch() {
        let samples: Vec<_> = (0..320)
            .map(|i: usize| {
                // Vary pressure at touchdown and occasionally repeat a position mid-stroke.
                let t = i.saturating_sub(3 + usize::from(i.is_multiple_of(19))) as f32;
                NotatorInputSample {
                    x: 30.0 + t * 1.3 + (i % 3) as f32 * 0.01,
                    y: 80.0 + 6.0 * (t * 0.24).sin(),
                    timestamp: i as f64 / 240.0,
                    force: 0.12 + (i % 11) as f32 * 0.08,
                    ..Default::default()
                }
            })
            .collect();

        for (tool, smoothing) in [
            (NotatorToolKind::FountainPen, 0.75),
            (NotatorToolKind::FountainPen, 0.0),
            (NotatorToolKind::Highlighter, 0.75),
        ] {
            let mut engine = NotatorEngine::new(":memory:").unwrap();
            engine.set_brush(NotatorBrushConfig {
                tool,
                smoothing,
                width_pt: if tool.is_highlighter() { 14.0 } else { 2.5 },
                ..Default::default()
            });
            engine.stroke_begin(samples[0]);
            let mut cursor = 1;
            // Include batches larger than the smoothing window.
            for size in [1, 2, 3, 1, 5, 1, 57, 4, 1, 3].into_iter().cycle() {
                let end = (cursor + size).min(samples.len());
                let (revision, _) = engine.active_prefix(0);
                let before = engine.active_vertices().to_vec();
                let predicted = engine.predicted_vertices().to_vec();
                let update = engine.stroke_append(&samples[cursor..end]);
                let active = engine.active_ink.as_ref().unwrap();
                let fresh = tessellate_stroke(&active.points, active.style, false);
                let after = engine.active_vertices();
                assert_eq!(update.active_vertex_count as usize, after.len());
                assert!(engine.predicted_vertices().is_empty());
                assert!(after == fresh.vertices, "{tool:?} smoothing={smoothing} at {end}");

                let common = before.iter().zip(after).take_while(|(a, b)| a == b).count();
                assert!(engine.active_prefix(revision).1 <= common);
                let dirty = update.dirty_rect;
                for v in before[common..].iter().chain(&after[common..]).chain(&predicted) {
                    assert!(
                        (dirty.min_x..=dirty.max_x).contains(&v.x)
                            && (dirty.min_y..=dirty.max_y).contains(&v.y),
                        "{tool:?} smoothing={smoothing} at {end}: {v:?} outside {dirty:?}"
                    );
                }
                if end == samples.len() {
                    assert_eq!(active.live_smoothed, smoothing > 0.0 && !tool.is_highlighter());
                    break;
                }
                cursor = end;
                if cursor > 5 && size == 1 {
                    engine.stroke_set_predicted(&samples[cursor..(cursor + 3).min(samples.len())]);
                    assert!(!engine.predicted_vertices().is_empty());
                }
            }
        }
    }

    #[test]
    fn predicted_tail_uses_transient_filter_without_mutating_active_state() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "Pred",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            smoothing: 0.6,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });

        engine.stroke_begin(NotatorInputSample {
            x: 20.0,
            y: 80.0,
            timestamp: 0.0,
            force: 0.5,
            ..Default::default()
        });
        let real: Vec<NotatorInputSample> = (1..=10)
            .map(|i| NotatorInputSample {
                x: 20.0 + i as f32 * 4.0,
                y: 80.0,
                timestamp: i as f64 / 240.0,
                force: 0.5,
                ..Default::default()
            })
            .collect();
        engine.stroke_append(&real);
        let active_verts_before = engine.active_vertices().to_vec();

        // Feed a sudden high-force jump in predicted touches; transient EMA keeps width smooth
        // and does not mutate active stroke's filter state.
        let pred = [
            NotatorInputSample {
                x: 64.0,
                y: 80.0,
                timestamp: 11.0 / 240.0,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
            NotatorInputSample {
                x: 68.0,
                y: 80.0,
                timestamp: 12.0 / 240.0,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
        ];
        let pred_res = engine.stroke_set_predicted(&pred);
        assert!(pred_res.predicted_vertex_count > 0);
        assert_eq!(engine.active_vertices(), active_verts_before.as_slice());

        // Calling stroke_set_predicted a second time with the same input produces bit-identical output
        // (proving active.filter was cloned transiently and never mutated!).
        let pred_verts_first = engine.predicted_vertices().to_vec();
        engine.stroke_set_predicted(&pred);
        assert_eq!(engine.predicted_vertices(), pred_verts_first.as_slice());

        // First predicted vertex edge_dist matches active tip smoothly (zero abrupt snap).
        let active_tip_hw = active_verts_before.last().unwrap().edge_dist;
        let pred_start_hw = pred_verts_first[0].edge_dist;
        assert!(
            (pred_start_hw - active_tip_hw).abs() < 1e-4,
            "predicted start half_width ({pred_start_hw}) diverged from active tip ({active_tip_hw})"
        );
    }

    #[test]
    fn ballpoint_clean_ink_suppresses_lift_hooks_on_commit() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "BallpointHooks",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Ballpoint,
            width_pt: 2.27, // 0.8 mm default ballpoint
            smoothing: 0.20,
            pressure_sensitivity: 0.72,
            tilt_sensitivity: 0.0,
            ..Default::default()
        });

        let dt = 1.0 / 240.0;
        engine.stroke_begin(NotatorInputSample {
            x: 50.0,
            y: 20.0,
            timestamp: 0.0,
            force: 0.35,
            ..Default::default()
        });
        let mut body = Vec::new();
        for i in 1..=22 {
            body.push(NotatorInputSample {
                x: 50.0,
                y: 20.0 + i as f32 * 1.1,
                timestamp: i as f64 * dt,
                force: 0.38,
                ..Default::default()
            });
        }
        // Apple Pencil lift-off J-hook shooting right-up over final 12ms as force drops.
        body.push(NotatorInputSample {
            x: 51.0,
            y: 43.8,
            timestamp: 23.0 * dt,
            force: 0.14,
            ..Default::default()
        });
        body.push(NotatorInputSample {
            x: 53.6,
            y: 41.2,
            timestamp: 24.0 * dt,
            force: 0.02,
            ..Default::default()
        });
        for chunk in body.chunks(2) {
            engine.stroke_append(chunk);
        }
        let end_res = engine.stroke_end();
        assert_eq!(end_res.committed_changed, 1);

        let verts = engine.query_rect_vertices(
            NotatorRect::new(0.0, 0.0, 200.0, 200.0),
            NotatorRenderPass::Ink,
        );
        assert!(!verts.is_empty());
        let max_x = verts.iter().map(|v| v.x).fold(f32::NEG_INFINITY, f32::max);
        // Stem is at x=50, half_width ~1.1pt + AA 0.75pt => max_x should stay well under 52.5 (hook reached 53.6+1.8=55.4).
        assert!(
            max_x < 52.6,
            "committed ballpoint stroke retained lift-off hook: max_x={max_x}"
        );
    }

    #[test]
    fn undo_depth_is_bounded_and_scratch_buffers_shrink_on_reopen() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "MemoryCap",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        for idx in 0..120 {
            let y = 20.0 + (idx % 40) as f32 * 10.0;
            engine.stroke_begin(NotatorInputSample {
                x: 20.0,
                y,
                timestamp: idx as f64,
                force: 0.5,
                ..Default::default()
            });
            let pts: Vec<NotatorInputSample> = (1..=8)
                .map(|j| NotatorInputSample {
                    x: 20.0 + j as f32 * 25.0,
                    y,
                    timestamp: idx as f64 + j as f64 / 240.0,
                    force: 0.5,
                    ..Default::default()
                })
                .collect();
            engine.stroke_append(&pts);
            engine.stroke_end();
        }

        // Undo stack is capped at MAX_UNDO_DEPTH (100) even after 120 strokes.
        let mut undo_count = 0;
        while engine.can_undo() {
            engine.undo();
            undo_count += 1;
        }
        assert_eq!(undo_count, PageDocument::MAX_UNDO_DEPTH);
        assert_eq!(engine.page_stroke_count(), 20);

        // Grow query_scratch_vertices past 16_384 then reopen -> shrinks cleanly.
        engine.query_scratch_vertices.reserve(40_000);
        assert!(engine.query_scratch_vertices.capacity() >= 40_000);
        engine.save_active_page().unwrap();
        engine.open_page(&nb.first_page_id).unwrap();
        assert!(engine.query_scratch_vertices.capacity() <= 16_384);
    }

    #[test]
    fn neighbor_lru_cache_queries_promotes_evicts_and_invalidates() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "MultiPage",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();

        let mut page_ids = vec![nb.first_page_id.clone()];
        for _ in 0..5 {
            let p = engine
                .add_page(
                    &nb.id,
                    NotatorPaperSurface::WarmAlabaster,
                    NotatorPaperTemplate::Dotted5mm,
                    612.0,
                    792.0,
                )
                .unwrap();
            page_ids.push(p.id);
        }

        // Draw a distinct stroke on each of the 6 pages.
        for (i, pid) in page_ids.iter().enumerate() {
            engine.open_page(pid).unwrap();
            let y = 40.0 + i as f32 * 30.0;
            draw_stroke(&mut engine, &[(20.0, y), (140.0, y)], 0.01);
            assert_eq!(engine.page_stroke_count(), 1);
        }
        // Opening already-active page is a no-op that preserves undo stack.
        assert!(engine.can_undo());
        engine.open_page(&page_ids[5]).unwrap();
        assert!(engine.can_undo());
        // Cache is bounded to MAX_NEIGHBOR_CACHE_PAGES (4).
        assert_eq!(engine.neighbor_pages.len(), MAX_NEIGHBOR_CACHE_PAGES);
        // Page 0 was the oldest demoted page and should have been evicted.
        assert!(!engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[0]));

        let full_rect = NotatorRect::new(0.0, 0.0, 612.0, 792.0);
        // Active page query returns vertices directly.
        assert!(
            !engine
                .query_page_rect_vertices(&page_ids[5], full_rect, NotatorRenderPass::Ink)
                .is_empty()
        );
        // Cache miss on page 0 loads from storage & evicts LRU (page 1).
        assert!(
            !engine
                .query_page_rect_vertices(&page_ids[0], full_rect, NotatorRenderPass::Ink)
                .is_empty()
        );
        assert_eq!(engine.neighbor_pages.len(), MAX_NEIGHBOR_CACHE_PAGES);
        assert_eq!(engine.neighbor_pages.last().unwrap().page_id, page_ids[0]);
        assert!(!engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[1]));

        // Promote page 0 from neighbor cache in O(1); page 5 is demoted into cache.
        engine.open_page(&page_ids[0]).unwrap();
        assert_eq!(engine.page_stroke_count(), 1);
        assert!(engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[5]));

        // Invalidation checks: set_page_appearance, set_page_pdf_background, delete_page, delete_notebook.
        assert!(
            engine
                .set_page_appearance(
                    &page_ids[5],
                    NotatorPaperSurface::Sepia,
                    NotatorPaperTemplate::Blank
                )
                .unwrap()
        );
        assert!(!engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[5]));

        // Re-populate page 5 into neighbor cache, then invalidate via set_page_pdf_background.
        assert!(
            !engine
                .query_page_rect_vertices(&page_ids[5], full_rect, NotatorRenderPass::Ink)
                .is_empty()
        );
        assert!(engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[5]));
        assert!(
            engine
                .set_page_pdf_background(&page_ids[5], Some("doc_1"), Some(0))
                .unwrap()
        );
        assert!(!engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[5]));

        // Delete page 4 evicts it from neighbor cache.
        assert!(engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[4]));
        assert!(engine.delete_page(&page_ids[4]).unwrap());
        assert!(!engine.neighbor_pages.iter().any(|p| p.page_id == page_ids[4]));

        // Delete notebook evicts all remaining cached pages belonging to it.
        assert!(!engine.neighbor_pages.is_empty());
        assert!(engine.delete_notebook(&nb.id).unwrap());
        assert!(engine.neighbor_pages.is_empty());
    }

    #[test]
    fn lasso_power_tools_transform_recolor_duplicate_copy_paste_and_atomic_undo() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb1 = engine
            .create_notebook(
                "Lasso1",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let nb2 = engine
            .create_notebook(
                "Lasso2",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb1.first_page_id).unwrap();

        // Draw 1 pen stroke + 1 highlighter stroke inside (20..120, 40..90).
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            color_r: 0.1,
            color_g: 0.1,
            color_b: 0.1,
            color_a: 1.0,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(30.0, 50.0), (110.0, 50.0)], 0.01);

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter,
            width_pt: 12.0,
            color_r: 0.95,
            color_g: 0.85,
            color_b: 0.25,
            color_a: 0.32,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(30.0, 75.0), (110.0, 75.0)], 0.01);
        assert_eq!(engine.page_stroke_count(), 2);

        // Select both with lasso.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Lasso,
            ..Default::default()
        });
        draw_stroke(
            &mut engine,
            &[(10.0, 30.0), (130.0, 30.0), (130.0, 100.0), (10.0, 100.0)],
            0.01,
        );
        assert_eq!(engine.lasso_selected_count(), 2);
        let orig_bounds = engine.lasso_selected_bounds();

        // 1. Live transform called repeatedly with same params -> zero drift!
        let d1 = engine.lasso_transform(70.0, 62.5, 2.0, 2.0, std::f32::consts::FRAC_PI_2, 30.0, 10.0);
        assert!(!d1.is_empty());
        let bounds_after_1 = engine.lasso_selected_bounds();
        let width_after_1 = engine.page.as_ref().unwrap().strokes[0].style.width_pt;
        engine.lasso_transform(70.0, 62.5, 2.0, 2.0, std::f32::consts::FRAC_PI_2, 30.0, 10.0);
        assert_eq!(engine.lasso_selected_bounds(), bounds_after_1);
        assert!((width_after_1 - 4.0).abs() < 1e-3);
        assert!(engine.lasso_commit_transform());

        // Undo restores exact original bounds & stroke width in ONE step, redo re-applies.
        engine.undo();
        assert!((engine.page.as_ref().unwrap().strokes[0].style.width_pt - 2.0).abs() < 1e-3);
        assert!((engine.page.as_ref().unwrap().strokes[0].bounds.min_x - orig_bounds.min_x).abs() < 15.0);
        engine.redo();
        assert!((engine.page.as_ref().unwrap().strokes[0].style.width_pt - 4.0).abs() < 1e-3);
        engine.undo();

        // Re-select both for recolor, duplicate, copy/paste.
        draw_stroke(
            &mut engine,
            &[(10.0, 30.0), (130.0, 30.0), (130.0, 100.0), (10.0, 100.0)],
            0.01,
        );
        assert_eq!(engine.lasso_selected_count(), 2);

        // 2. Recolor with a = 0.0 keeps highlighter original alpha (0.32).
        let rec_dirty = engine.lasso_recolor(0.85, 0.2, 0.15, 0.0);
        assert!(!rec_dirty.is_empty());
        {
            let strokes = &engine.page.as_ref().unwrap().strokes;
            assert!((strokes[0].style.color[0] - 0.85).abs() < 1e-3);
            assert!((strokes[0].style.color[3] - 1.0).abs() < 1e-3);
            assert!((strokes[1].style.color[0] - 0.85).abs() < 1e-3);
            assert!((strokes[1].style.color[3] - 0.32).abs() < 1e-3);
        }
        // Atomic undo of recolor restores both strokes' colors.
        engine.undo();
        assert!((engine.page.as_ref().unwrap().strokes[0].style.color[0] - 0.1).abs() < 1e-3);
        engine.redo();
        assert!((engine.page.as_ref().unwrap().strokes[0].style.color[0] - 0.85).abs() < 1e-3);

        // 3. Re-select, duplicate with offset, verify atomic undo.
        draw_stroke(
            &mut engine,
            &[(10.0, 30.0), (130.0, 30.0), (130.0, 100.0), (10.0, 100.0)],
            0.01,
        );
        assert_eq!(engine.lasso_selected_count(), 2);
        assert!(!engine.lasso_has_clipboard());
        assert_eq!(engine.lasso_copy(), 2);
        assert!(engine.lasso_has_clipboard());

        let dup_dirty = engine.lasso_duplicate(24.0, 24.0);
        assert!(!dup_dirty.is_empty());
        assert_eq!(engine.page_stroke_count(), 4);
        assert_eq!(engine.lasso_selected_count(), 2);
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 2);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 4);

        // 4. Switch to a DIFFERENT notebook and paste centered at (300, 400).
        engine.open_page(&nb2.first_page_id).unwrap();
        assert!(engine.lasso_has_clipboard());
        assert_eq!(engine.page_stroke_count(), 0);
        let paste_dirty = engine.lasso_paste(300.0, 400.0);
        assert!(!paste_dirty.is_empty());
        assert_eq!(engine.page_stroke_count(), 2);
        assert_eq!(engine.lasso_selected_count(), 2);
        let pasted_bounds = engine.lasso_selected_bounds();
        let pasted_cx = 0.5 * (pasted_bounds.min_x + pasted_bounds.max_x);
        let pasted_cy = 0.5 * (pasted_bounds.min_y + pasted_bounds.max_y);
        assert!((pasted_cx - 300.0).abs() < 1.0);
        assert!((pasted_cy - 400.0).abs() < 1.0);
        // Atomic undo removes both pasted strokes at once.
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 0);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 2);
    }

    #[test]
    fn hold_snap_ex_and_live_post_snap_drag_and_pdf_export_metadata() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "SnapAndPdf",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Grid5mm,
            )
            .unwrap();
        let pdf_pg = engine
            .add_page_with_pdf(
                &nb.id,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
                Some("pdf_asset_42"),
                Some(2),
            )
            .unwrap();
        engine.open_page(&pdf_pg.id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            hold_to_snap_enabled: 1,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample {
            x: 21.0,
            y: 41.0,
            timestamp: 0.0,
            ..Default::default()
        });
        let seg: Vec<NotatorInputSample> = (1..=10)
            .map(|i| NotatorInputSample {
                x: 21.0 + i as f32 * 10.0,
                y: 41.0 + i as f32 * 0.4,
                timestamp: i as f64 / 240.0,
                ..Default::default()
            })
            .collect();
        engine.stroke_append(&seg);
        let snap = engine.stroke_hold_snap_ex(ShapeSnapOptions {
            snap_angles: true,
            snap_to_grid: true,
            grid_spacing_pt: 20.0,
        });
        assert_eq!(snap.snapped_shape, NotatorShapeKind::Line);

        // Live drag after snap -> snaps to 90 deg vertical & grid (20, 160).
        let drag = engine.stroke_append(&[NotatorInputSample {
            x: 23.0,
            y: 162.0,
            timestamp: 0.5,
            ..Default::default()
        }]);
        assert_eq!(drag.snapped_shape, NotatorShapeKind::Line);
        let end_res = engine.stroke_end();
        assert_eq!(end_res.committed_changed, 1);
        assert_eq!(engine.page_stroke_count(), 1);
        let last_pt = engine.page.as_ref().unwrap().strokes[0].points.last().unwrap();
        assert!((last_pt.x - 20.0).abs() < 1e-2);
        assert!((last_pt.y - 160.0).abs() < 1e-2);

        // Export JSON includes pdf_asset_id & pdf_page_index.
        let exp = engine.export_page_strokes_json(&pdf_pg.id).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&exp).unwrap();
        assert_eq!(parsed["pdf_asset_id"].as_str(), Some("pdf_asset_42"));
        assert_eq!(parsed["pdf_page_index"].as_i64(), Some(2));
    }

    #[test]
    fn fast_lift_ends_at_true_sample_while_preserving_anti_hooks_and_undo_redo() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "FastLift",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        let dt = 1.0 / 240.0;

        // 1. Clean fast straight stroke with strong smoothing (0.65) -> must end at true final sample.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.5,
            smoothing: 0.65,
            pressure_sensitivity: 0.8,
            ..Default::default()
        });
        let fast_line: Vec<(f32, f32)> = (0..=20).map(|i| (20.0 + i as f32 * 14.0, 60.0)).collect();
        let res = draw_stroke(&mut engine, &fast_line, dt);
        assert_eq!(res.committed_changed, 1);
        let committed_line = &engine.page.as_ref().unwrap().strokes[0];
        let last_pt = committed_line.points.last().unwrap();
        assert!(
            (last_pt.x - 300.0).abs() < 0.05 && (last_pt.y - 60.0).abs() < 0.05,
            "fast straight lift stopped short of true sample (300, 60): got ({}, {})",
            last_pt.x,
            last_pt.y
        );
        let max_vx = committed_line
            .vertices
            .iter()
            .map(|v| v.x)
            .fold(f32::NEG_INFINITY, f32::max);
        assert!(
            max_vx >= 300.0,
            "committed vertices did not reach true fast lift x=300: max_vx={max_vx}"
        );

        // 2. Short fast 3-sample dash with smoothing -> must also end at exact true sample.
        let short_dash = [(20.0, 120.0), (50.0, 120.0), (80.0, 120.0)];
        draw_stroke(&mut engine, &short_dash, dt);
        let dash_last = engine.page.as_ref().unwrap().strokes[1].points.last().unwrap();
        assert!(
            (dash_last.x - 80.0).abs() < 0.05 && (dash_last.y - 120.0).abs() < 0.05,
            "short fast dash stopped short of (80, 120): got ({}, {})",
            dash_last.x,
            dash_last.y
        );

        // 3. Fast highlighter swipe with smoothing -> must also end at true final sample.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Highlighter,
            width_pt: 14.0,
            smoothing: 0.5,
            color_a: 0.32,
            ..Default::default()
        });
        let hl_line: Vec<(f32, f32)> = (0..=15).map(|i| (30.0 + i as f32 * 12.0, 170.0)).collect();
        draw_stroke(&mut engine, &hl_line, dt);
        let hl_last = engine.page.as_ref().unwrap().strokes[2].points.last().unwrap();
        assert!(
            (hl_last.x - 210.0).abs() < 0.05 && (hl_last.y - 170.0).abs() < 0.05,
            "fast highlighter lift stopped short of (210, 170): got ({}, {})",
            hl_last.x,
            hl_last.y
        );

        // 4. Vertical stem with lift-off J-hook at high smoothing (0.7) -> anti-hook MUST still win!
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Ballpoint,
            width_pt: 2.27,
            smoothing: 0.70,
            pressure_sensitivity: 0.72,
            tilt_sensitivity: 0.0,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample {
            x: 100.0,
            y: 200.0,
            timestamp: 0.0,
            force: 0.38,
            ..Default::default()
        });
        let mut hooked = Vec::new();
        for i in 1..=22 {
            hooked.push(NotatorInputSample {
                x: 100.0,
                y: 200.0 + i as f32 * 1.1,
                timestamp: i as f64 * dt,
                force: 0.38,
                ..Default::default()
            });
        }
        hooked.push(NotatorInputSample {
            x: 101.0,
            y: 223.8,
            timestamp: 23.0 * dt,
            force: 0.14,
            ..Default::default()
        });
        hooked.push(NotatorInputSample {
            x: 103.6,
            y: 221.2,
            timestamp: 24.0 * dt,
            force: 0.02,
            ..Default::default()
        });
        for chunk in hooked.chunks(2) {
            engine.stroke_append(chunk);
        }
        engine.stroke_end();
        let hooked_stroke = engine.page.as_ref().unwrap().strokes.last().unwrap();
        let hook_max_x = hooked_stroke
            .vertices
            .iter()
            .map(|v| v.x)
            .fold(f32::NEG_INFINITY, f32::max);
        assert!(
            hook_max_x < 102.6,
            "fast-lift catch-up re-introduced J-hook at smoothing=0.70: max_x={hook_max_x}"
        );

        // 5. Undo / Redo preserves the exact fast-lift endpoint.
        engine.undo(); // removes hooked stroke
        engine.undo(); // removes highlighter
        engine.undo(); // removes short dash
        engine.undo(); // removes fast_line
        assert_eq!(engine.page_stroke_count(), 0);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 1);
        let redone_last = engine.page.as_ref().unwrap().strokes[0].points.last().unwrap();
        assert!((redone_last.x - 300.0).abs() < 0.05);
    }

    #[test]
    fn stationary_dot_pressure_and_late_estimation_patch_consistent_active_committed_and_undo_redo() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "DotPressure",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 4.0,
            smoothing: 0.25,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });

        let dt = 1.0 / 240.0;
        engine.stroke_begin(NotatorInputSample {
            x: 120.0,
            y: 120.0,
            timestamp: 0.0,
            force: 0.15,
            estimation_id: 6001,
            ..Default::default()
        });
        let initial_bounds = engine.active_ink.as_ref().unwrap().tess.bounds();

        // Press harder while stationary, then lift with low force.
        engine.stroke_append(&[
            NotatorInputSample {
                x: 120.05,
                y: 120.05,
                timestamp: dt,
                force: 1.05,
                estimation_id: 6002,
                ..Default::default()
            },
            NotatorInputSample {
                x: 120.05,
                y: 120.05,
                timestamp: 2.0 * dt,
                force: 1.05,
                estimation_id: 6003,
                ..Default::default()
            },
            NotatorInputSample {
                x: 120.05,
                y: 120.05,
                timestamp: 3.0 * dt,
                force: 0.05,
                estimation_id: 6004,
                ..Default::default()
            },
        ]);
        let active_verts = engine.active_vertices().to_vec();
        let active_bounds = engine.active_ink.as_ref().unwrap().tess.bounds();
        assert!(
            active_bounds.width() > initial_bounds.width() * 1.2,
            "active stationary dot should grow with pressure: before={}, after={}",
            initial_bounds.width(),
            active_bounds.width()
        );

        let end_res = engine.stroke_end();
        assert_eq!(end_res.committed_changed, 1);
        let committed_verts = engine.page.as_ref().unwrap().strokes[0].vertices.clone();
        assert_eq!(
            active_verts, *committed_verts,
            "committed stationary dot must match active incremental rendering"
        );

        // Post-lift late estimation patch raises sample 6003 further -> updates committed dot + survives undo/redo.
        let width_before_patch = engine.page.as_ref().unwrap().strokes[0].bounds.width();
        let patch_res = engine.update_estimated_samples(&[NotatorInputSample {
            force: 1.45,
            altitude: std::f32::consts::FRAC_PI_2,
            estimation_id: 6003,
            ..Default::default()
        }]);
        assert_eq!(patch_res.committed_changed, 1);
        assert!(!patch_res.dirty_rect.is_empty());
        let width_after_patch = engine.page.as_ref().unwrap().strokes[0].bounds.width();
        assert!(
            width_after_patch > width_before_patch * 1.1,
            "post-lift patch on stationary dot must widen dot: before={width_before_patch}, after={width_after_patch}"
        );

        engine.undo();
        assert_eq!(engine.page_stroke_count(), 0);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 1);
        assert!(
            (engine.page.as_ref().unwrap().strokes[0].bounds.width() - width_after_patch).abs()
                < 1e-4,
            "undo/redo must preserve late pressure patch on stationary dot"
        );
    }

    #[test]
    fn eraser_cancel_rolls_back_all_modes_preserving_order_index_and_history() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "EraserCancel",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            ..Default::default()
        });
        for i in 0..4 {
            let y = 40.0 + i as f32 * 40.0;
            let pts: Vec<(f32, f32)> = (0..=16).map(|k| (20.0 + k as f32 * 6.0, y)).collect();
            draw_stroke(&mut engine, &pts, 0.005);
        }
        // Add a 5th stroke and undo it so BOTH undo_stack and redo_stack are non-empty.
        draw_stroke(&mut engine, &[(20.0, 260.0), (100.0, 260.0)], 0.005);
        engine.undo();
        assert!(engine.can_undo());
        assert!(engine.can_redo());
        assert!(engine.save_active_page().unwrap());
        assert!(!engine.page.as_ref().unwrap().dirty);

        let orig_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();
        let orig_undo_len = engine.page.as_ref().unwrap().undo_stack.len();
        let orig_redo_len = engine.page.as_ref().unwrap().redo_stack.len();
        assert_eq!(orig_ids.len(), 4);

        for tool in [
            NotatorToolKind::EraserStroke,
            NotatorToolKind::EraserPrecision,
            NotatorToolKind::EraserLayer,
        ] {
            engine.set_brush(NotatorBrushConfig { tool, width_pt: 14.0, ..Default::default() });
            let sample = |x, y| NotatorInputSample { x, y, ..Default::default() };
            engine.stroke_begin(sample(60.0, 20.0));
            engine.stroke_append(&[sample(60.0, 30.0)]);
            let crossed = engine.stroke_append(&[sample(60.0, 50.0)]);
            assert_eq!(crossed.committed_changed, 1, "{tool:?} missed across batches");
            assert!(!crossed.dirty_rect.is_empty());
            assert!(!engine.stroke_cancel().is_empty());
            let page = engine.page.as_ref().unwrap();
            assert!(page.strokes.iter().map(|st| st.id).eq(orig_ids.iter().copied()));
            assert_eq!(page.undo_stack.len(), orig_undo_len);
            assert_eq!(page.redo_stack.len(), orig_redo_len);
        }

        // 1. Stroke Eraser multi-step erase out of order (S2, S0, S1), then cancel!
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserStroke,
            width_pt: 14.0,
            ..Default::default()
        });
        let b_res = engine.stroke_begin(NotatorInputSample {
            x: 60.0,
            y: 120.0, // S2
            timestamp: 1.0,
            ..Default::default()
        });
        assert_eq!(b_res.committed_changed, 1);
        engine.stroke_append(&[
            NotatorInputSample {
                x: 60.0,
                y: 40.0, // S0
                timestamp: 1.01,
                ..Default::default()
            },
            NotatorInputSample {
                x: 60.0,
                y: 80.0, // S1
                timestamp: 1.02,
                ..Default::default()
            },
        ]);
        assert_eq!(engine.page_stroke_count(), 1);

        let cancel_dirty = engine.stroke_cancel();
        assert!(!cancel_dirty.is_empty(), "stroke eraser cancel must return dirty rect");
        {
            let page = engine.page.as_ref().unwrap();
            let restored_ids: Vec<u64> = page.strokes.iter().map(|s| s.id).collect();
            assert_eq!(restored_ids, orig_ids, "stroke eraser cancel must preserve exact z-order");
            assert_eq!(page.undo_stack.len(), orig_undo_len);
            assert_eq!(page.redo_stack.len(), orig_redo_len);
            assert!(!page.dirty, "cancelled stroke eraser on clean page must not leave page dirty");
            for (idx, st) in page.strokes.iter().enumerate() {
                assert_eq!(page.stroke_index_by_id.get(&st.id), Some(&idx));
                let hits = page.spatial.query_rect(st.bounds);
                assert!(hits.contains(&st.id), "spatial index missing rolled-back stroke {}", st.id);
            }
        }

        // 2. Precision Eraser multi-step split + secondary split + full erase, then cancel!
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 14.0,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample {
            x: 68.0,
            y: 80.0, // splits S1 into 2 fragments
            timestamp: 2.0,
            ..Default::default()
        });
        engine.stroke_append(&[
            NotatorInputSample {
                x: 42.0,
                y: 80.0, // re-splits left fragment of S1
                timestamp: 2.01,
                ..Default::default()
            },
            NotatorInputSample {
                x: 68.0,
                y: 40.0, // splits S0
                timestamp: 2.02,
                ..Default::default()
            },
        ]);
        assert!(engine.page_stroke_count() > 4);

        let cancel_prec_dirty = engine.stroke_cancel();
        assert!(
            !cancel_prec_dirty.is_empty(),
            "precision eraser cancel must return dirty rect"
        );
        {
            let page = engine.page.as_ref().unwrap();
            let restored_ids: Vec<u64> = page.strokes.iter().map(|s| s.id).collect();
            assert_eq!(
                restored_ids, orig_ids,
                "precision eraser cancel must remove temp fragments and restore exact z-order"
            );
            assert_eq!(page.undo_stack.len(), orig_undo_len);
            assert_eq!(page.redo_stack.len(), orig_redo_len);
            assert!(
                !page.dirty,
                "cancelled precision eraser on clean page must not leave page dirty"
            );
            assert_eq!(page.stroke_index_by_id.len(), 4);
            for (idx, st) in page.strokes.iter().enumerate() {
                assert_eq!(page.stroke_index_by_id.get(&st.id), Some(&idx));
                let hits = page.spatial.query_rect(st.bounds);
                assert!(hits.contains(&st.id));
            }
        }
        // Existing redo history must still function after cancelled erasures.
        assert!(engine.can_redo());
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 5);
    }

    #[test]
    fn completed_erasure_returns_committed_changed_and_dirty_and_preserves_order_on_undo_redo() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "EraserCommit",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::Monoline,
            width_pt: 2.0,
            ..Default::default()
        });
        for i in 0..4 {
            let y = 40.0 + i as f32 * 40.0;
            let pts: Vec<(f32, f32)> = (0..=16).map(|k| (20.0 + k as f32 * 6.0, y)).collect();
            draw_stroke(&mut engine, &pts, 0.005);
        }
        assert!(engine.save_active_page().unwrap());
        let orig_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();

        // 1. Empty eraser gesture hitting nothing -> committed_changed=0, empty dirty, page stays clean.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserStroke,
            width_pt: 14.0,
            ..Default::default()
        });
        let empty_end = draw_stroke(&mut engine, &[(400.0, 400.0), (420.0, 400.0)], 0.01);
        assert_eq!(empty_end.committed_changed, 0);
        assert!(empty_end.dirty_rect.is_empty());
        assert!(!engine.page.as_ref().unwrap().dirty);

        // 2. Completed multi-step Stroke Eraser erasing S2 then S0 then S1.
        engine.stroke_begin(NotatorInputSample {
            x: 60.0,
            y: 120.0, // S2
            timestamp: 1.0,
            ..Default::default()
        });
        engine.stroke_append(&[
            NotatorInputSample {
                x: 60.0,
                y: 40.0, // S0
                timestamp: 1.01,
                ..Default::default()
            },
            NotatorInputSample {
                x: 60.0,
                y: 80.0, // S1
                timestamp: 1.02,
                ..Default::default()
            },
        ]);
        let stroke_end_res = engine.stroke_end();
        assert_eq!(
            stroke_end_res.committed_changed, 1,
            "completed stroke erasure must return committed_changed=1 for save"
        );
        assert!(
            !stroke_end_res.dirty_rect.is_empty(),
            "completed stroke erasure must return non-empty dirty_rect"
        );
        assert!(engine.page.as_ref().unwrap().dirty);
        assert_eq!(engine.page_stroke_count(), 1);

        // Undo must restore exact original [S0, S1, S2, S3] z-order!
        engine.undo();
        let after_undo_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();
        assert_eq!(
            after_undo_ids, orig_ids,
            "undo of multi-step stroke erasure must restore exact z-order"
        );
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 1);
        engine.undo();

        // 3. The sweep from S0 to S2 also splits S1, all in one undo step.
        assert!(engine.save_active_page().unwrap());
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 14.0,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample {
            x: 68.0,
            y: 40.0, // splits S0
            timestamp: 2.0,
            ..Default::default()
        });
        engine.stroke_append(&[NotatorInputSample {
            x: 68.0,
            y: 120.0, // splits S2
            timestamp: 2.01,
            ..Default::default()
        }]);
        let prec_end_res = engine.stroke_end();
        assert_eq!(
            prec_end_res.committed_changed, 1,
            "completed precision erasure must return committed_changed=1 for save"
        );
        assert!(
            !prec_end_res.dirty_rect.is_empty(),
            "completed precision erasure must return non-empty dirty_rect"
        );
        assert!(engine.page.as_ref().unwrap().dirty);
        let post_split_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();
        assert_eq!(post_split_ids.len(), 7);

        // Undo restores exact [S0, S1, S2, S3] z-order; redo restores exact post-split z-order!
        engine.undo();
        let restored_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();
        assert_eq!(restored_ids, orig_ids);

        engine.redo();
        let redone_split_ids: Vec<u64> = engine
            .page
            .as_ref()
            .unwrap()
            .strokes
            .iter()
            .map(|s| s.id)
            .collect();
        assert_eq!(redone_split_ids, post_split_ids);
    }

    #[test]
    fn late_pressure_patch_syncs_filter_and_survives_undo_redo_and_predicted_reuses_buffers() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "PatchAndPred",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 3.0,
            smoothing: 0.4,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });

        let dt = 1.0 / 240.0;
        engine.stroke_begin(NotatorInputSample {
            x: 20.0,
            y: 80.0,
            timestamp: 0.0,
            force: 0.15,
            estimation_id: 7001,
            ..Default::default()
        });
        engine.stroke_append(&[
            NotatorInputSample {
                x: 40.0,
                y: 80.0,
                timestamp: dt,
                force: 0.15,
                estimation_id: 7002,
                ..Default::default()
            },
            NotatorInputSample {
                x: 60.0,
                y: 80.0,
                timestamp: 2.0 * dt,
                force: 0.15,
                estimation_id: 7003,
                ..Default::default()
            },
        ]);

        // Mid-stroke patch on latest sample (7003) updates force from 0.15 -> 1.0.
        let active_patch = engine.update_estimated_samples(&[NotatorInputSample {
            force: 1.0,
            altitude: std::f32::consts::FRAC_PI_2,
            estimation_id: 7003,
            ..Default::default()
        }]);
        assert_eq!(active_patch.active_changed, 1);

        // Next sample at force=1.0 should remain near 1.0 (filter EMA synced, not lagging from 0.15).
        engine.stroke_append(&[NotatorInputSample {
            x: 80.0,
            y: 80.0,
            timestamp: 3.0 * dt,
            force: 1.0,
            estimation_id: 7004,
            ..Default::default()
        }]);
        let next_force = engine.active_ink.as_ref().unwrap().points.last().unwrap().force;
        assert!(
            next_force > 0.95,
            "filter EMA should sync with patched latest force: got {next_force}"
        );

        // Repeated stroke_set_predicted calls must reuse predicted_vertices allocation (zero realloc).
        let pred_a = [
            NotatorInputSample {
                x: 88.0,
                y: 80.0,
                timestamp: 4.0 * dt,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
            NotatorInputSample {
                x: 96.0,
                y: 80.0,
                timestamp: 5.0 * dt,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
        ];
        let pred_b = [
            NotatorInputSample {
                x: 90.0,
                y: 81.0,
                timestamp: 4.0 * dt,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
            NotatorInputSample {
                x: 98.0,
                y: 82.0,
                timestamp: 5.0 * dt,
                force: 1.0,
                is_predicted: 1,
                ..Default::default()
            },
        ];
        engine.stroke_set_predicted(&pred_a);
        engine.stroke_set_predicted(&pred_b);
        let ptr_after_warmup = engine.predicted_vertices.as_ptr();
        let cap_after_warmup = engine.predicted_vertices.capacity();
        assert!(cap_after_warmup > 0);
        for i in 0..8 {
            let batch = if i % 2 == 0 { &pred_a } else { &pred_b };
            let r = engine.stroke_set_predicted(batch);
            assert!(r.predicted_vertex_count > 0);
            assert_eq!(
                engine.predicted_vertices.as_ptr(),
                ptr_after_warmup,
                "stroke_set_predicted reallocated predicted_vertices on iteration {i}"
            );
            assert_eq!(engine.predicted_vertices.capacity(), cap_after_warmup);
        }

        // End stroke, then apply post-lift late pressure patch on committed sample 7002.
        engine.stroke_end();
        let post_patch = engine.update_estimated_samples(&[NotatorInputSample {
            force: 1.25,
            altitude: std::f32::consts::FRAC_PI_2,
            estimation_id: 7002,
            ..Default::default()
        }]);
        assert_eq!(post_patch.committed_changed, 1);
        let patched_force = engine.page.as_ref().unwrap().strokes[0].points[1].force;
        assert!((patched_force - 1.25).abs() < 1e-4);

        // Undo + Redo must retain the post-lift pressure patch!
        engine.undo();
        assert_eq!(engine.page_stroke_count(), 0);
        engine.redo();
        assert_eq!(engine.page_stroke_count(), 1);
        let redone_force = engine.page.as_ref().unwrap().strokes[0].points[1].force;
        assert!(
            (redone_force - 1.25).abs() < 1e-4,
            "undo/redo lost post-lift pressure patch: got {redone_force}"
        );
    }

    fn make_temp_db_file(name: &str) -> (std::path::PathBuf, String) {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!(
            "notator_doc_{name}_{}_{nanos}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("notator.sqlite");
        let db_str = db_path.to_str().unwrap().to_string();
        (dir, db_str)
    }

    #[test]
    fn eraser_flush_keeps_committed_ink_on_cancel_and_page_switch_until_lift() {
        let (dir, db_str) = make_temp_db_file("eraser_flush");
        for tool in [
            NotatorToolKind::EraserStroke,
            NotatorToolKind::EraserPrecision,
            NotatorToolKind::EraserLayer,
        ] {
            for dirty in [false, true] {
                let mut engine = NotatorEngine::new(&db_str).unwrap();
                let surface = NotatorPaperSurface::PurePaper;
                let template = NotatorPaperTemplate::Blank;
                let nb = engine.create_notebook("Erase", None, surface, template).unwrap();
                let pid = nb.first_page_id;
                let other = engine.add_page(&nb.id, surface, template, 612.0, 792.0).unwrap();
                engine.open_page(&pid).unwrap();
                engine.set_brush(NotatorBrushConfig {
                    tool: NotatorToolKind::Monoline,
                    width_pt: 2.0,
                    ..Default::default()
                });
                // Erase the last and first strokes in reverse order, leaving the middle one.
                for y in [40.0, 140.0, 80.0] {
                    draw_stroke(&mut engine, &[(20.0, y), (120.0, y)], 0.01);
                }
                if !dirty {
                    engine.flush_saves().unwrap();
                }
                let reader = Storage::open(&db_str).unwrap();
                let original = engine.page.as_ref().unwrap().encode_blob();
                let erase = |engine: &mut NotatorEngine| {
                    engine.set_brush(NotatorBrushConfig { tool, width_pt: 14.0, ..Default::default() });
                    let sample = |y| NotatorInputSample { x: 70.0, y, ..Default::default() };
                    engine.stroke_begin(sample(80.0));
                    engine.stroke_append(&[sample(40.0)]);
                    assert_ne!(engine.page_stroke_count(), 3);
                };
                erase(&mut engine);
                engine.flush_saves().unwrap();
                assert_eq!(reader.load_page_blob(&pid).unwrap(), original, "{tool:?}, dirty={dirty}");
                assert!(!engine.stroke_cancel().is_empty());
                assert!(!engine.has_pending_saves());
                drop(engine);

                let mut engine = NotatorEngine::new(&db_str).unwrap();
                engine.open_page(&pid).unwrap();
                assert_eq!(engine.page_stroke_count(), 3);
                erase(&mut engine);
                engine.open_page(&other.id).unwrap();
                engine.open_page(&pid).unwrap();
                assert_eq!(engine.page_stroke_count(), 3, "page cache kept a preview");
                assert_eq!(engine.page.as_ref().unwrap().encode_blob(), original);

                erase(&mut engine);
                assert!(engine.save_active_page().unwrap());
                assert_eq!(reader.load_page_blob(&pid).unwrap(), original);
                assert_eq!(engine.stroke_end().committed_changed, 1);
                assert!(engine.has_pending_saves());
                let committed = engine.page.as_ref().unwrap().encode_blob();
                assert_ne!(committed, original);
                engine.flush_saves().unwrap();
                assert_eq!(reader.load_page_blob(&pid).unwrap(), committed);
                engine.undo();
                assert_eq!(engine.page.as_ref().unwrap().encode_blob(), original);
                engine.redo();
                assert_eq!(engine.page.as_ref().unwrap().encode_blob(), committed);
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn file_backed_background_autosave_rapid_updates_and_page_switches_reopen_roundtrip() {
        let (dir, db_str) = make_temp_db_file("rapid_reopen");

        let nb_id: String;
        let dup_nb_id: String;
        let mut page_ids = Vec::new();
        let mut expected_counts = Vec::new();

        {
            let mut engine = NotatorEngine::new(&db_str).unwrap();
            assert!(engine.writer.is_some());

            let nb = engine
                .create_notebook(
                    "Rapid Autosave",
                    None,
                    NotatorPaperSurface::WarmAlabaster,
                    NotatorPaperTemplate::Dotted5mm,
                )
                .unwrap();
            nb_id = nb.id.clone();
            page_ids.push(nb.first_page_id.clone());

            // Create 8 pages total (> MAX_NEIGHBOR_CACHE_PAGES = 4) to exercise eviction + reload barriers.
            for _ in 0..7 {
                let p = engine
                    .add_page(
                        &nb_id,
                        NotatorPaperSurface::WarmAlabaster,
                        NotatorPaperTemplate::Dotted5mm,
                        612.0,
                        792.0,
                    )
                    .unwrap();
                page_ids.push(p.id);
            }
            expected_counts.resize(page_ids.len(), 0u32);

            engine.set_brush(NotatorBrushConfig {
                tool: NotatorToolKind::FountainPen,
                width_pt: 2.2,
                ..Default::default()
            });

            // Pass 1: rapid multi-stroke updates + async enqueues + rapid page switches.
            for (idx, pid) in page_ids.iter().enumerate() {
                engine.open_page(pid).unwrap();
                let stroke_total = (idx % 4) + 2;
                for s in 0..stroke_total {
                    let y = 40.0 + (idx as f32 * 18.0) + (s as f32 * 12.0);
                    draw_stroke(&mut engine, &[(24.0, y), (90.0, y + 3.0), (160.0, y)], 0.008);
                    assert!(engine.enqueue_active_page_save().unwrap());
                }
                // Exercise undo -> redo -> CoW mutation while snapshot may be in-flight.
                engine.undo();
                assert!(engine.enqueue_active_page_save().unwrap());
                engine.redo();
                assert!(engine.enqueue_active_page_save().unwrap());
                expected_counts[idx] = stroke_total as u32;
            }

            // Pass 2: immediately jump back to evicted page 0 and page 1, verify no stale data,
            // add one more stroke to each, and leave page 1 dirty without explicit save (drop barrier).
            for &idx in &[0usize, 3usize, 1usize] {
                engine.open_page(&page_ids[idx]).unwrap();
                assert_eq!(engine.page_stroke_count(), expected_counts[idx]);
                let y = 320.0 + idx as f32 * 20.0;
                draw_stroke(&mut engine, &[(40.0, y), (200.0, y + 6.0)], 0.008);
                expected_counts[idx] += 1;
                if idx != 1 {
                    assert!(engine.enqueue_active_page_save().unwrap());
                }
            }

            // Export barrier on an evicted page (page 0) and active page (page 1).
            for &idx in &[0usize, 1usize] {
                let exp = engine.export_page_strokes_json(&page_ids[idx]).unwrap();
                let parsed: serde_json::Value = serde_json::from_str(&exp).unwrap();
                assert_eq!(
                    parsed["strokes"].as_array().unwrap().len(),
                    expected_counts[idx] as usize
                );
            }

            // Duplicate barrier must include all recent background writes.
            let dup = engine.duplicate_notebook(&nb_id).unwrap();
            dup_nb_id = dup.id;

            // Leave one final unsaved stroke on page 1 so Drop flushes it durably on exit.
            draw_stroke(&mut engine, &[(60.0, 500.0), (220.0, 505.0)], 0.008);
            expected_counts[1] += 1;
            assert!(engine.has_pending_saves());
        }

        // Reopen from disk in a brand-new engine and verify every page's exact state.
        {
            let mut reopened = NotatorEngine::new(&db_str).unwrap();
            assert_eq!(reopened.last_save_error(), None);

            for (idx, pid) in page_ids.iter().enumerate() {
                reopened.open_page(pid).unwrap();
                assert_eq!(
                    reopened.page_stroke_count(),
                    expected_counts[idx],
                    "page {idx} stroke count mismatch after reopen"
                );
            }

            // Duplicated notebook (taken before the final stroke on page 1) must match snapshot at duplicate time.
            let dup_detail = reopened.get_notebook(&dup_nb_id).unwrap().unwrap();
            assert_eq!(dup_detail.pages.len(), page_ids.len());
            for (idx, p) in dup_detail.pages.iter().enumerate() {
                reopened.open_page(&p.id).unwrap();
                let expected_at_dup = if idx == 1 {
                    expected_counts[idx] - 1
                } else {
                    expected_counts[idx]
                };
                assert_eq!(reopened.page_stroke_count(), expected_at_dup);
            }
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn file_backed_autosave_error_propagation_recovery_and_destructive_barriers() {
        let (dir, db_str) = make_temp_db_file("err_and_delete");

        let mut engine = NotatorEngine::new(&db_str).unwrap();
        let nb = engine
            .create_notebook(
                "ErrorAndDelete",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let p0 = nb.first_page_id.clone();
        let p1 = engine
            .add_page(
                &nb.id,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
            )
            .unwrap()
            .id;

        engine.open_page(&p0).unwrap();
        draw_stroke(&mut engine, &[(20.0, 20.0), (120.0, 20.0)], 0.01);

        // Inject a deterministic SQLite write failure via a trigger on `pages`.
        {
            let raw = crate::sqlite::SqliteDb::open(&db_str).unwrap();
            raw.exec(
                "CREATE TRIGGER fail_page_save BEFORE UPDATE OF strokes_blob ON pages
                 BEGIN
                     SELECT RAISE(ABORT, 'injected autosave failure');
                 END;",
            )
            .unwrap();
        }

        assert!(engine.enqueue_active_page_save().unwrap());
        let err = engine.flush_saves().unwrap_err();
        assert!(err.contains("injected autosave failure"));
        assert!(
            engine
                .last_save_error()
                .unwrap()
                .contains("injected autosave failure")
        );

        // Remove the fault -> explicit save_active_page retries the unpersisted page and clears the error.
        {
            let raw = crate::sqlite::SqliteDb::open(&db_str).unwrap();
            raw.exec("DROP TRIGGER fail_page_save;").unwrap();
        }
        assert!(engine.save_active_page().unwrap());
        assert_eq!(engine.last_save_error(), None);
        engine.flush_saves().unwrap();

        // Destructive barrier: enqueue on p1, then immediately delete p1 and the notebook.
        engine.open_page(&p1).unwrap();
        draw_stroke(&mut engine, &[(30.0, 40.0), (140.0, 40.0)], 0.01);
        assert!(engine.enqueue_active_page_save().unwrap());
        assert!(engine.delete_page(&p1).unwrap());
        engine.flush_saves().unwrap();
        assert_eq!(engine.last_save_error(), None);

        engine.open_page(&p0).unwrap();
        draw_stroke(&mut engine, &[(40.0, 80.0), (180.0, 80.0)], 0.01);
        assert!(engine.enqueue_active_page_save().unwrap());
        assert!(engine.delete_notebook(&nb.id).unwrap());
        engine.flush_saves().unwrap();
        assert_eq!(engine.last_save_error(), None);

        drop(engine);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn memory_db_preserves_synchronous_save_and_flush_semantics() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        assert!(engine.writer.is_none());

        let nb = engine
            .create_notebook(
                "InMem",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let p0 = nb.first_page_id.clone();
        let p1 = engine
            .add_page(
                &nb.id,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
            )
            .unwrap()
            .id;

        engine.open_page(&p0).unwrap();
        assert!(!engine.has_pending_saves());
        draw_stroke(&mut engine, &[(10.0, 10.0), (100.0, 10.0)], 0.01);
        assert!(engine.has_pending_saves());
        assert!(engine.enqueue_active_page_save().unwrap());
        assert!(!engine.has_pending_saves());

        engine.open_page(&p1).unwrap();
        draw_stroke(&mut engine, &[(10.0, 30.0), (100.0, 30.0)], 0.01);
        engine.flush_saves().unwrap();
        assert!(!engine.has_pending_saves());
        assert_eq!(engine.last_save_error(), None);

        // Synchronous saves must include unsaved ink, but exclude the eraser preview.
        draw_stroke(&mut engine, &[(10.0, 60.0), (100.0, 60.0)], 0.01);
        let original = engine.page.as_ref().unwrap().encode_blob();
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 14.0,
            ..Default::default()
        });
        engine.stroke_begin(NotatorInputSample { x: 50.0, y: 60.0, ..Default::default() });
        assert_eq!(engine.page_stroke_count(), 3);
        assert!(engine.enqueue_active_page_save().unwrap());
        assert_eq!(engine.storage.load_page_blob(&p1).unwrap(), original);
        engine.stroke_cancel();
        assert!(!engine.has_pending_saves());

        // Verify both pages persisted to :memory: SQLite.
        let exp0 = engine.export_page_strokes_json(&p0).unwrap();
        let exp1 = engine.export_page_strokes_json(&p1).unwrap();
        assert!(exp0.contains("\"strokes\":[{"));
        assert!(exp1.contains("\"strokes\":[{"));
    }

    #[test]
    fn stationary_estimated_zero_pressure_dot_updates_mid_stroke_and_post_lift() {
        let mut engine = NotatorEngine::new(":memory:").unwrap();
        let nb = engine
            .create_notebook(
                "EstDot",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        engine.open_page(&nb.first_page_id).unwrap();

        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::FountainPen,
            width_pt: 4.0,
            smoothing: 0.3,
            pressure_sensitivity: 1.0,
            ..Default::default()
        });

        let dt = 1.0 / 240.0;

        // 1. Mid-stroke estimated force=0.0 patched before lift (average calibrated force = 0.5).
        engine.stroke_begin(NotatorInputSample {
            x: 80.0,
            y: 80.0,
            timestamp: 0.0,
            force: 0.0,
            estimation_id: 8101,
            ..Default::default()
        });
        let width_initial = engine.active_ink.as_ref().unwrap().tess.bounds().width();
        let mid_patch = engine.update_estimated_samples(&[NotatorInputSample {
            force: 0.5,
            altitude: std::f32::consts::FRAC_PI_2,
            estimation_id: 8101,
            ..Default::default()
        }]);
        assert_eq!(mid_patch.active_changed, 1);
        assert_eq!(mid_patch.committed_changed, 0);
        assert!(!mid_patch.dirty_rect.is_empty());
        let width_mid_patched = engine.active_ink.as_ref().unwrap().tess.bounds().width();
        assert!(width_mid_patched > width_initial * 1.4);

        // Final lift touch at same position with force=0.0 must not collapse the dot.
        engine.stroke_append(&[NotatorInputSample {
            x: 80.0,
            y: 80.0,
            timestamp: dt,
            force: 0.0,
            estimation_id: 8102,
            ..Default::default()
        }]);
        let active_verts = engine.active_vertices().to_vec();
        let end1 = engine.stroke_end();
        assert_eq!(end1.committed_changed, 1);
        assert_eq!(
            active_verts,
            *engine.page.as_ref().unwrap().strokes[0].vertices
        );

        // 2. Quick stationary tap committed with estimated force=0.0, patched post-lift to firm 1.0.
        engine.stroke_begin(NotatorInputSample {
            x: 160.0,
            y: 80.0,
            timestamp: 1.0,
            force: 0.0,
            estimation_id: 8201,
            ..Default::default()
        });
        engine.stroke_append(&[NotatorInputSample {
            x: 160.0,
            y: 80.0,
            timestamp: 1.0 + dt,
            force: 0.0,
            estimation_id: 8202,
            ..Default::default()
        }]);
        engine.stroke_end();
        let width_before_post = engine.page.as_ref().unwrap().strokes[1].bounds.width();

        let post_patch = engine.update_estimated_samples(&[
            NotatorInputSample {
                force: 1.0,
                altitude: std::f32::consts::FRAC_PI_2,
                estimation_id: 8201,
                ..Default::default()
            },
            NotatorInputSample {
                force: 0.05,
                altitude: std::f32::consts::FRAC_PI_2,
                estimation_id: 8202,
                ..Default::default()
            },
        ]);
        assert_eq!(post_patch.committed_changed, 1);
        assert!(!post_patch.dirty_rect.is_empty());
        let width_after_post = engine.page.as_ref().unwrap().strokes[1].bounds.width();
        assert!(
            width_after_post > width_before_post * 1.8,
            "post-lift estimated dot patch should widen dot: before={width_before_post}, after={width_after_post}"
        );

        engine.undo();
        engine.redo();
        assert!(
            (engine.page.as_ref().unwrap().strokes[1].bounds.width() - width_after_post).abs()
                < 1e-4
        );
    }

    #[test]
    fn flush_saves_retries_failed_page_and_stray_eraser_append_is_ignored() {
        let (dir, db_str) = make_temp_db_file("flush_retry_and_eraser_guard");
        let page_id = {
            let mut engine = NotatorEngine::new(&db_str).unwrap();
            let nb = engine
                .create_notebook(
                    "Retry",
                    None,
                    NotatorPaperSurface::PurePaper,
                    NotatorPaperTemplate::Blank,
                )
                .unwrap();
            let pid = nb.first_page_id.clone();
            engine.open_page(&pid).unwrap();
            draw_stroke(&mut engine, &[(40.0, 40.0), (140.0, 40.0)], 0.01);
            assert_eq!(engine.page_stroke_count(), 1);

            // Stray eraser append without stroke_begin must not mutate committed strokes.
            engine.set_brush(NotatorBrushConfig {
                tool: NotatorToolKind::EraserStroke,
                width_pt: 24.0,
                ..Default::default()
            });
            let stray = engine.stroke_append(&[NotatorInputSample {
                x: 80.0,
                y: 40.0,
                timestamp: 1.0,
                ..Default::default()
            }]);
            assert_eq!(stray.committed_changed, 0);
            assert_eq!(engine.page_stroke_count(), 1);

            // A lingering eraser gesture rolled back cleanly if a new ink stroke begins.
            let er_begin = engine.stroke_begin(NotatorInputSample {
                x: 80.0,
                y: 40.0,
                timestamp: 1.1,
                ..Default::default()
            });
            assert_eq!(er_begin.committed_changed, 1);
            assert_eq!(engine.page_stroke_count(), 0);
            engine.set_brush(NotatorBrushConfig {
                tool: NotatorToolKind::FountainPen,
                width_pt: 3.0,
                ..Default::default()
            });
            let ink_begin = engine.stroke_begin(NotatorInputSample {
                x: 40.0,
                y: 120.0,
                timestamp: 1.2,
                force: 0.6,
                ..Default::default()
            });
            assert_eq!(ink_begin.committed_changed, 1);
            assert_eq!(engine.page_stroke_count(), 1);
            engine.stroke_end();
            assert_eq!(engine.page_stroke_count(), 2);

            // Inject write failure, enqueue, fail flush, then clear fault and verify flush_saves retries.
            {
                let raw = crate::sqlite::SqliteDb::open(&db_str).unwrap();
                raw.exec(
                    "CREATE TRIGGER fail_flush_retry BEFORE UPDATE OF strokes_blob ON pages
                     BEGIN
                         SELECT RAISE(ABORT, 'injected flush retry failure');
                     END;",
                )
                .unwrap();
            }
            assert!(engine.enqueue_active_page_save().unwrap());
            assert!(engine.flush_saves().is_err());
            assert!(engine.has_pending_saves());

            {
                let raw = crate::sqlite::SqliteDb::open(&db_str).unwrap();
                raw.exec("DROP TRIGGER fail_flush_retry;").unwrap();
            }
            engine.set_brush(NotatorBrushConfig {
                tool: NotatorToolKind::EraserStroke,
                width_pt: 14.0,
                ..Default::default()
            });
            engine.stroke_begin(NotatorInputSample { x: 80.0, y: 40.0, ..Default::default() });
            assert_eq!(engine.page_stroke_count(), 1);
            engine.flush_saves().unwrap();
            assert_eq!(engine.last_save_error(), None);
            assert!(!engine.has_pending_saves());
            engine.stroke_cancel();
            assert!(!engine.has_pending_saves());
            pid
        };

        let mut reopened = NotatorEngine::new(&db_str).unwrap();
        reopened.open_page(&page_id).unwrap();
        assert_eq!(reopened.page_stroke_count(), 2);
        drop(reopened);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
