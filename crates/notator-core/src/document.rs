use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use serde::Serialize;

use crate::codec::{StoredStroke, decode_page_strokes, encode_page_strokes};
use crate::filter::{
    StrokeFilter, patch_estimated_point_with_delta, smooth_committed_points,
    smooth_committed_points_against_anchor, smooth_trailing_window, trim_endpoint_hooks,
};
use crate::scribble::{check_scribble_kinematics, find_scribble_targets};
use crate::shape::{
    ShapeSnapOptions, SnappedShape, adjust_snapped_shape_with_options, fit_shape_with_options,
};
use crate::spatial::{
    SpatialIndex, point_in_polygon, polyline_hits_circle, split_stroke_by_eraser,
};
use crate::storage::{
    FolderInfo, NotebookDetail, NotebookSummary, PageInfo, Storage, TagInfo,
};
use crate::tessellate::{
    IncrementalTessellator, TessellatedStroke, compute_pdf_point_widths,
    tessellate_predicted_tail_from_anchor, tessellate_stroke,
};
use crate::types::{
    NotatorBrushConfig, NotatorEstimationUpdateResult, NotatorInkVertex, NotatorInputSample,
    NotatorPaperSurface, NotatorPaperTemplate, NotatorPoint2D, NotatorRect, NotatorRenderPass,
    NotatorShapeKind, NotatorStrokeUpdateResult, NotatorToolKind, StrokePoint, StrokeStyle,
};

#[derive(Debug, Clone)]
pub struct CommittedStroke {
    pub id: u64,
    pub style: StrokeStyle,
    pub points: Vec<StrokePoint>,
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
            points,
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
            points: self.points.clone(),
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
        added: Vec<CommittedStroke>,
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

struct ActiveInkStroke {
    style: StrokeStyle,
    smoothing: f32,
    filter: StrokeFilter,
    points: Vec<StrokePoint>,
    raw_points: Vec<StrokePoint>,
    live_smoothed: bool,
    tess: IncrementalTessellator,
    snapped: Option<SnappedShape>,
    snap_options: ShapeSnapOptions,
    scribble_targets: Vec<u64>,
}

struct ActiveEraserGesture {
    removed: Vec<(usize, CommittedStroke)>,
    added_ids: Vec<u64>,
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
    next_stroke_id: u64,
}

impl PageDocument {
    fn from_stored(page_id: String, stored: Vec<StoredStroke>) -> Self {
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

    fn encode_blob(&self) -> Vec<u8> {
        let stored: Vec<StoredStroke> = self.strokes.iter().map(CommittedStroke::to_stored).collect();
        encode_page_strokes(&stored)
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
    scribble_highlight_vertices: Vec<NotatorInkVertex>,
    query_scratch_vertices: Vec<NotatorInkVertex>,
    hover_scratch_vertices: Vec<NotatorInkVertex>,
    thumb_scratch_vertices: Vec<NotatorInkVertex>,
    spatial_scratch_ids: Vec<u64>,
    z_order_scratch_indices: Vec<usize>,
    last_error: Option<String>,
}

impl NotatorEngine {
    pub fn new(db_path: &str) -> Result<Self, String> {
        let storage = Storage::open(db_path)?;
        Ok(Self {
            storage,
            brush: NotatorBrushConfig::default(),
            page: None,
            neighbor_pages: Vec::with_capacity(MAX_NEIGHBOR_CACHE_PAGES),
            active_ink: None,
            active_eraser: None,
            lasso: LassoState::default(),
            lasso_clipboard: Vec::new(),
            predicted_vertices: Vec::new(),
            predicted_bounds: NotatorRect::EMPTY,
            pred_points_scratch: Vec::with_capacity(8),
            scribble_highlight_vertices: Vec::new(),
            query_scratch_vertices: Vec::new(),
            hover_scratch_vertices: Vec::new(),
            thumb_scratch_vertices: Vec::new(),
            spatial_scratch_ids: Vec::with_capacity(64),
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
        let _ = self.save_active_page();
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
        } else if let Some(ref page) = self.page
            && let Ok(Some(info)) = self.storage.get_page_info(&page.page_id)
            && info.notebook_id == id
        {
            self.page = None;
            self.reset_ephemeral_state();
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
        self.storage.delete_page(page_id)
    }

    pub fn set_page_appearance(
        &mut self,
        page_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<bool, String> {
        self.clear_error();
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
        self.neighbor_pages.retain(|p| p.page_id != page_id);
        self.storage
            .set_page_pdf_background(page_id, pdf_asset_id, pdf_page_index)
    }

    pub fn get_page_info(&mut self, page_id: &str) -> Result<Option<PageInfo>, String> {
        self.clear_error();
        self.storage.get_page_info(page_id)
    }

    fn insert_neighbor_page(&mut self, doc: PageDocument) {
        self.neighbor_pages.retain(|p| p.page_id != doc.page_id);
        self.neighbor_pages.push(doc);
        while self.neighbor_pages.len() > MAX_NEIGHBOR_CACHE_PAGES {
            self.neighbor_pages.remove(0);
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
        let _ = self.save_active_page();

        let next_page = if let Some(pos) = self
            .neighbor_pages
            .iter()
            .position(|p| p.page_id == page_id)
        {
            self.neighbor_pages.remove(pos)
        } else {
            let blob = self.storage.load_page_blob(page_id)?;
            let stored = decode_page_strokes(&blob)?;
            PageDocument::from_stored(page_id.to_string(), stored)
        };

        self.reset_ephemeral_state();
        if let Some(prev_page) = self.page.replace(next_page) {
            self.insert_neighbor_page(prev_page);
        }
        Ok(true)
    }

    pub fn save_active_page(&mut self) -> Result<bool, String> {
        self.clear_error();
        let Some(page) = self.page.as_mut() else {
            return Ok(false);
        };
        if !page.dirty {
            return Ok(true);
        }
        let blob = page.encode_blob();
        let saved = self.storage.save_page_blob(&page.page_id, &blob)?;
        if saved {
            page.dirty = false;
        }
        Ok(saved)
    }

    fn reset_ephemeral_state(&mut self) {
        self.active_ink = None;
        self.active_eraser = None;
        self.lasso = LassoState::default();
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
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
    }

    // ---- Brush & 240Hz Ink Pipeline ----

    pub fn set_brush(&mut self, brush: NotatorBrushConfig) {
        self.brush = brush;
        if brush.tool != NotatorToolKind::Lasso {
            self.lasso.outline.clear();
        }
    }

    pub fn stroke_begin(&mut self, sample: NotatorInputSample) -> NotatorStrokeUpdateResult {
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_highlight_vertices.clear();

        match self.brush.tool {
            NotatorToolKind::EraserStroke | NotatorToolKind::EraserPrecision => {
                self.active_ink = None;
                self.active_eraser = Some(ActiveEraserGesture {
                    removed: Vec::new(),
                    added_ids: Vec::new(),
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
                let style = StrokeStyle::from(self.brush);
                let smoothing = self.brush.smoothing.clamp(0.0, 1.0);
                let mut filter = StrokeFilter::new(smoothing);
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
                    raw_points,
                    live_smoothed: false,
                    tess,
                    snapped: None,
                    snap_options: ShapeSnapOptions::default(),
                    scribble_targets: Vec::new(),
                });
                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    active_vertex_count: active_count,
                    ..Default::default()
                }
            }
        }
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
            NotatorToolKind::EraserStroke | NotatorToolKind::EraserPrecision => {
                let mut dirty = prev_pred_bounds;
                for s in samples {
                    dirty = dirty.union(self.apply_eraser_at(s.x, s.y));
                }
                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    committed_changed: u8::from(!dirty.is_empty()),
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
                for &s in samples {
                    let pt = active.filter.filter_sample(s);
                    segment_dirty.include_point(pt.x, pt.y);
                    active.points.push(pt);
                    active.raw_points.push(pt);
                }
                let tail_dirty = active.tess.append_points(&active.points, old_raw_len);

                // Progressive live trailing-window stabilization ("StreamLine"): smoothly polishes
                // curves right behind the nib while drawing so pen lift never visibly pops or snaps.
                if active.smoothing > 1e-3
                    && active.points.len() >= 7
                    && style.tool.is_ink_tool()
                    && !style.tool.is_highlighter()
                    && let Some(first_changed) = smooth_trailing_window(
                        &mut active.points,
                        &active.raw_points,
                        active.smoothing,
                    )
                {
                    active.live_smoothed = true;
                    active
                        .tess
                        .rebuild_from_raw_index(&active.points, first_changed);
                    for p in &active.points[first_changed..] {
                        segment_dirty.include_point(p.x, p.y);
                    }
                }
                let active_count = active.tess.vertices().len() as u32;
                let active_bounds = active.tess.bounds();
                let pad = style.width_pt.max(2.0) * 1.8 + 4.0;
                let mut dirty = segment_dirty.expand(pad).union(tail_dirty);
                if dirty.is_empty() {
                    dirty = active_bounds;
                }

                // Live Scribble-to-Erase detection (kinematic-first: zero alloc & zero spatial
                // queries on normal handwriting; O(1) id->index lookup on candidates when gated in).
                let mut scribble_active = 0u8;
                let mut scribble_target_count = 0u32;
                self.scribble_highlight_vertices.clear();
                if self.brush.scribble_to_erase_enabled != 0
                    && style.tool.is_ink_tool()
                    && let Some(ref page) = self.page
                    && let Some(ref mut active_mut) = self.active_ink
                {
                    if let Some(kinematics) = check_scribble_kinematics(&active_mut.points) {
                        let hit_tol = (style.width_pt * 1.5).max(6.0);
                        page.spatial.query_rect_into(
                            kinematics.window_bounds.expand(hit_tol + 4.0),
                            &mut self.spatial_scratch_ids,
                        );
                        let candidates = self.spatial_scratch_ids.iter().filter_map(|id| {
                            let &idx = page.stroke_index_by_id.get(id)?;
                            let st = page.strokes.get(idx)?;
                            Some((st.id, st.points.as_slice(), st.bounds))
                        });
                        let analysis =
                            find_scribble_targets(&active_mut.points, kinematics, candidates, hit_tol);
                        if analysis.is_scribble {
                            scribble_active = 1;
                            scribble_target_count = analysis.target_stroke_ids.len() as u32;
                            active_mut.scribble_targets = analysis.target_stroke_ids;
                            for &tid in &active_mut.scribble_targets {
                                if let Some(&idx) = page.stroke_index_by_id.get(&tid)
                                    && let Some(st) = page.strokes.get(idx)
                                {
                                    self.scribble_highlight_vertices
                                        .extend_from_slice(&st.vertices);
                                    dirty = dirty.union(st.bounds);
                                }
                            }
                        } else {
                            active_mut.scribble_targets.clear();
                        }
                    } else {
                        active_mut.scribble_targets.clear();
                    }
                }

                NotatorStrokeUpdateResult {
                    dirty_rect: dirty,
                    active_vertex_count: active_count,
                    scribble_target_count,
                    scribble_active,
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
                if d > 0.3 {
                    tip_tan = Some((dx / d, dy / d));
                }
                prev_pos = (pt.x, pt.y);
                self.pred_points_scratch.push(pt);
            }

            let tess = tessellate_predicted_tail_from_anchor(
                anchor,
                &self.pred_points_scratch,
                active.style,
            );
            self.predicted_vertices = tess.vertices;
            self.predicted_bounds = tess.bounds;
        }

        NotatorStrokeUpdateResult {
            dirty_rect: prev_bounds.union(self.predicted_bounds),
            active_vertex_count: active.tess.vertices().len() as u32,
            predicted_vertex_count: self.predicted_vertices.len() as u32,
            scribble_target_count: active.scribble_targets.len() as u32,
            scribble_active: u8::from(!active.scribble_targets.is_empty()),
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
        let mut active_changed = false;
        let mut committed_changed = false;
        let mut min_active_patched_idx: Option<usize> = None;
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
                && let Some((idx, df, da)) = patch_estimated_point_with_delta(&mut active.points, sample)
            {
                let _ = patch_estimated_point_with_delta(&mut active.raw_points, sample);
                let tool = active.style.tool;
                let affects_visual = match tool {
                    NotatorToolKind::Monoline | NotatorToolKind::Highlighter => false,
                    NotatorToolKind::Pencil => df >= 0.025 || da >= 0.03,
                    _ => df >= 0.025,
                };
                if affects_visual {
                    active_changed = true;
                    min_active_patched_idx = Some(match min_active_patched_idx {
                        Some(prev) => prev.min(idx),
                        None => idx,
                    });
                    dirty = dirty.union(PageDocument::stroke_bounds_for_window(
                        &active.points,
                        idx,
                        active.style.width_pt,
                    ));
                }
                continue;
            }

            // 2. Check recent committed strokes (delayed Bluetooth force packets arriving post-lift).
            if let Some(ref mut page) = self.page {
                for (offset, st) in page.strokes[committed_window_start..]
                    .iter_mut()
                    .enumerate()
                    .rev()
                {
                    if let Some((idx, df, da)) = patch_estimated_point_with_delta(&mut st.points, sample) {
                        let affects_visual = match st.style.tool {
                            NotatorToolKind::Monoline | NotatorToolKind::Highlighter => false,
                            NotatorToolKind::Pencil => df >= 0.035 || da >= 0.04,
                            _ => df >= 0.035,
                        };
                        if affects_visual {
                            committed_changed = true;
                            committed_patched_mask |= 1u8 << offset;
                            dirty = dirty.union(PageDocument::stroke_bounds_for_window(
                                &st.points,
                                idx,
                                st.style.width_pt,
                            ));
                        }
                        break;
                    }
                }
            }
        }

        // Re-tessellate active stroke ONCE from the earliest patched sample forward.
        if let Some(min_idx) = min_active_patched_idx
            && let Some(ref mut active) = self.active_ink
        {
            active.tess.rebuild_from_raw_index(&active.points, min_idx);
        }

        // Re-tessellate any patched committed strokes ONCE each, keeping `dirty` strictly tight
        // around the patched sample window instead of invalidating every tile across the whole stroke!
        if committed_patched_mask != 0
            && let Some(ref mut page) = self.page
        {
            let window_len = page.strokes.len().saturating_sub(committed_window_start);
            for offset in 0..window_len {
                if (committed_patched_mask & (1u8 << offset)) == 0 {
                    continue;
                }
                let st = &mut page.strokes[committed_window_start + offset];
                st.retessellate();
                let new_bounds = st.bounds;
                let stroke_id = st.id;
                page.spatial.insert(stroke_id, new_bounds);
            }
            page.dirty = true;
        }

        NotatorEstimationUpdateResult {
            dirty_rect: dirty,
            committed_changed: u8::from(committed_changed),
            active_changed: u8::from(active_changed),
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
        if let Some(ref snapped) = active.snapped {
            active.snap_options = options;
            return NotatorStrokeUpdateResult {
                active_vertex_count: active.tess.vertices().len() as u32,
                snapped_shape: snapped.kind,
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
        active.scribble_targets.clear();
        self.scribble_highlight_vertices.clear();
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
            if let Some(ref mut page) = self.page
                && (!eraser.removed.is_empty() || !eraser.added_ids.is_empty())
            {
                let added: Vec<CommittedStroke> = page
                    .strokes
                    .iter()
                    .filter(|s| eraser.added_ids.contains(&s.id))
                    .cloned()
                    .collect();
                if added.is_empty() {
                    page.push_undo(UndoCommand::EraseStrokes(eraser.removed));
                } else {
                    page.push_undo(UndoCommand::SplitStrokes {
                        removed: eraser.removed,
                        added,
                    });
                }
            }
            return NotatorStrokeUpdateResult {
                dirty_rect: pred_dirty,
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
        let Some(active) = self.active_ink.take() else {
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
        if !active.scribble_targets.is_empty() {
            let target_set: HashSet<u64> = active.scribble_targets.iter().copied().collect();
            let mut removed = Vec::new();
            let mut dirty = active_bounds.union(pred_dirty);
            let mut kept = Vec::with_capacity(page.strokes.len());
            let old_strokes = std::mem::take(&mut page.strokes);
            for (idx, st) in old_strokes.into_iter().enumerate() {
                if target_set.contains(&st.id) {
                    dirty = dirty.union(st.bounds);
                    page.spatial.remove(st.id);
                    removed.push((idx, st));
                } else {
                    kept.push(st);
                }
            }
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

        // Normal stroke commit: suppress involuntary Apple Pencil landing/lift hooks,
        // apply subtle corner-preserving Clean Ink polish when smoothing is enabled,
        // and finalize into a committed stroke.
        let id = page.alloc_id();
        let snapped_kind = active
            .snapped
            .as_ref()
            .map_or(NotatorShapeKind::None, |s| s.kind);
        let mut points = active.points;
        let raw_points = active.raw_points;
        let live_smoothed = active.live_smoothed;
        let mut needs_retess = false;
        if snapped_kind == NotatorShapeKind::None
            && active.style.tool.is_ink_tool()
            && !active.style.tool.is_highlighter()
        {
            let trimmed = trim_endpoint_hooks(&mut points);
            if trimmed {
                needs_retess = true;
            }
            if active.smoothing > 1e-3 {
                let polished = if live_smoothed && !trimmed && raw_points.len() == points.len() {
                    // Stroke body was already progressively smoothed live; apply only a gentle
                    // <= 0.22 pt final settle pass so pen lift never visibly pops!
                    smooth_committed_points_against_anchor(&mut points, &raw_points, active.smoothing)
                } else if live_smoothed {
                    // Trimmed hooks shifted indices slightly: apply a gentle finish pass.
                    smooth_committed_points(&mut points, active.smoothing * 0.45)
                } else {
                    smooth_committed_points(&mut points, active.smoothing)
                };
                if polished {
                    needs_retess = true;
                }
            }
        }
        let mut finalized = if needs_retess {
            tessellate_stroke(&points, active.style, true)
        } else {
            active.tess.finalize_into_committed()
        };
        finalized.vertices.shrink_to_fit();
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

    pub fn stroke_cancel(&mut self) -> NotatorRect {
        let mut dirty = self.predicted_bounds;
        if let Some(active) = self.active_ink.take() {
            dirty = dirty.union(active.tess.bounds());
        }
        self.active_eraser = None;
        self.predicted_vertices.clear();
        self.predicted_bounds = NotatorRect::EMPTY;
        self.scribble_highlight_vertices.clear();
        self.lasso.outline.clear();
        dirty
    }

    fn apply_eraser_at(&mut self, x: f32, y: f32) -> NotatorRect {
        let Some(ref mut page) = self.page else {
            return NotatorRect::EMPTY;
        };
        let radius = (self.brush.width_pt * 0.5).max(4.0);
        let candidates = page.spatial.query_point(x, y, radius + 4.0);
        if candidates.is_empty() {
            return NotatorRect::EMPTY;
        }
        let candidate_set: HashSet<u64> = candidates.into_iter().collect();
        let is_precision = self.brush.tool == NotatorToolKind::EraserPrecision;
        let highlighter_only = self.brush.eraser_highlighter_only != 0;

        let mut dirty = NotatorRect::EMPTY;
        let mut new_strokes = Vec::with_capacity(page.strokes.len());
        let mut added_ids_now = Vec::new();
        let mut removed_now = Vec::new();

        let old_strokes = std::mem::take(&mut page.strokes);
        for (idx, st) in old_strokes.into_iter().enumerate() {
            if !candidate_set.contains(&st.id) || (highlighter_only && !st.style.tool.is_highlighter()) {
                new_strokes.push(st);
                continue;
            }
            let hit_r = radius + st.style.width_pt * 0.5;
            if is_precision {
                if let Some(fragments) = split_stroke_by_eraser(&st.points, x, y, hit_r) {
                    dirty = dirty.union(st.bounds);
                    page.spatial.remove(st.id);
                    let style = st.style;
                    // Track only strokes that were not created mid-gesture in removed history.
                    let was_temp = self
                        .active_eraser
                        .as_ref()
                        .is_some_and(|g| g.added_ids.contains(&st.id));
                    if was_temp {
                        if let Some(ref mut g) = self.active_eraser {
                            g.added_ids.retain(|&id| id != st.id);
                        }
                    } else {
                        removed_now.push((idx, st));
                    }
                    for frag in fragments {
                        let new_id = page.alloc_id();
                        let sub = CommittedStroke::new(new_id, style, frag);
                        page.spatial.insert(sub.id, sub.bounds);
                        dirty = dirty.union(sub.bounds);
                        added_ids_now.push(sub.id);
                        new_strokes.push(sub);
                    }
                } else {
                    new_strokes.push(st);
                }
            } else if polyline_hits_circle(&st.points, x, y, hit_r) {
                dirty = dirty.union(st.bounds);
                page.spatial.remove(st.id);
                removed_now.push((idx, st));
            } else {
                new_strokes.push(st);
            }
        }

        page.strokes = new_strokes;
        if !dirty.is_empty() {
            page.rebuild_stroke_index();
        }
        if let Some(ref mut g) = self.active_eraser {
            g.removed.extend(removed_now);
            g.added_ids.extend(added_ids_now);
        }
        if !dirty.is_empty() {
            page.dirty = true;
        }
        dirty
    }

    // ---- Zero-Copy Vertex Buffer Queries ----

    pub fn active_vertices(&self) -> &[NotatorInkVertex] {
        self.active_ink
            .as_ref()
            .map_or(&[], |a| a.tess.vertices())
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
            let Ok(blob) = self.storage.load_page_blob(page_id) else {
                return &self.query_scratch_vertices;
            };
            let Ok(stored) = decode_page_strokes(&blob) else {
                return &self.query_scratch_vertices;
            };
            let doc = PageDocument::from_stored(page_id.to_string(), stored);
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
        let mut dirty = NotatorRect::EMPTY;
        for id in &self.lasso.selected_ids {
            if let Some(&idx) = page.stroke_index_by_id.get(id)
                && let Some(st) = page.strokes.get_mut(idx)
            {
                dirty = dirty.union(st.bounds);
                st.translate(dx, dy);
                dirty = dirty.union(st.bounds);
                page.spatial.insert(st.id, st.bounds);
            }
        }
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
                let added_ids: HashSet<u64> = added.iter().map(|s| s.id).collect();
                for s in added {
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
                for id in ids {
                    if let Some(&idx) = page.stroke_index_by_id.get(id)
                        && let Some(st) = page.strokes.get_mut(idx)
                    {
                        dirty = dirty.union(st.bounds);
                        st.translate(-*dx, -*dy);
                        dirty = dirty.union(st.bounds);
                        page.spatial.insert(st.id, st.bounds);
                    }
                }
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
                for st in added {
                    dirty = dirty.union(st.bounds);
                    page.spatial.insert(st.id, st.bounds);
                    page.strokes.push(st.clone());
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
                for id in ids {
                    if let Some(&idx) = page.stroke_index_by_id.get(id)
                        && let Some(st) = page.strokes.get_mut(idx)
                    {
                        dirty = dirty.union(st.bounds);
                        st.translate(*dx, *dy);
                        dirty = dirty.union(st.bounds);
                        page.spatial.insert(st.id, st.bounds);
                    }
                }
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
        let info = self
            .storage
            .get_page_info(page_id)?
            .ok_or_else(|| "page not found".to_string())?;

        let stored: Vec<StoredStroke> = if let Some(ref page) = self.page
            && page.page_id == page_id
        {
            page.strokes.iter().map(CommittedStroke::to_stored).collect()
        } else {
            let blob = self.storage.load_page_blob(page_id)?;
            decode_page_strokes(&blob)?
        };

        let export_strokes = stored
            .into_iter()
            .map(|s| {
                let pts = compute_pdf_point_widths(&s.points, s.style)
                    .into_iter()
                    .map(|(x, y, w)| ExportPoint { x, y, w })
                    .collect();
                ExportStroke {
                    tool: s.style.tool as u32,
                    r: s.style.color[0],
                    g: s.style.color[1],
                    b: s.style.color[2],
                    a: s.style.color[3],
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
            strokes: export_strokes,
        };
        serde_json::to_string(&doc).map_err(|e| format!("json serialize error: {e}"))
    }
}

impl Drop for NotatorEngine {
    fn drop(&mut self) {
        let _ = self.save_active_page();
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

        // Precision erase through the middle (x=70, y=60) splits into 2 strokes.
        engine.set_brush(NotatorBrushConfig {
            tool: NotatorToolKind::EraserPrecision,
            width_pt: 14.0,
            ..Default::default()
        });
        draw_stroke(&mut engine, &[(70.0, 55.0), (70.0, 65.0)], 0.01);
        assert_eq!(engine.page_stroke_count(), 2);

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
        engine.stroke_begin(NotatorInputSample { x: 70.0, y: 100.0, timestamp: 0.2, ..Default::default() });
        engine.stroke_end();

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
        engine.stroke_begin(NotatorInputSample {
            x: 10.0,
            y: 120.0,
            timestamp: 1.0,
            force: 0.3,
            estimation_id: 9101,
            ..Default::default()
        });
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
}
