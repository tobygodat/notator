#ifndef NOTATOR_CORE_H
#define NOTATOR_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Notator Core C ABI (libnotator_core.a)
 *
 * Linker flags: -lnotator_core -lsqlite3
 *
 * Threading:
 *   NotatorEngine is NOT internally synchronized; call all functions for a
 *   given engine instance from one serialized actor/thread (e.g. @MainActor).
 *
 * Memory Ownership:
 *   - Strings returned as `char *` are heap-allocated by Rust; free them with
 *     `notator_string_free`.
 *   - Vertex/point pointers returned as `const NotatorInkVertex *` or
 *     `const NotatorPoint2D *` borrow internal engine scratch buffers and stay
 *     valid until the next call on the same engine.
 *   - Geometry is always a flat triangle list (every 3 vertices = 1 triangle,
 *     matching MTLPrimitiveType.triangle) for zero degenerate-strip artifacts
 *     and direct multi-stroke batching.
 * ============================================================================ */

typedef struct NotatorEngine NotatorEngine;

typedef enum NotatorToolKind {
    NOTATOR_TOOL_FOUNTAIN_PEN     = 0,
    NOTATOR_TOOL_BALLPOINT        = 1,
    NOTATOR_TOOL_MONOLINE         = 2,
    NOTATOR_TOOL_PENCIL           = 3,
    NOTATOR_TOOL_HIGHLIGHTER      = 4,
    NOTATOR_TOOL_ERASER_STROKE    = 5,
    NOTATOR_TOOL_ERASER_PRECISION = 6,
    NOTATOR_TOOL_LASSO            = 7,
    NOTATOR_TOOL_BRUSH_PEN        = 8,
    NOTATOR_TOOL_ERASER_LAYER     = 9
} NotatorToolKind;

typedef enum NotatorPaperSurface {
    NOTATOR_SURFACE_WARM_ALABASTER = 0,
    NOTATOR_SURFACE_PURE_PAPER     = 1,
    NOTATOR_SURFACE_SEPIA          = 2,
    NOTATOR_SURFACE_WARM_CHARCOAL  = 3
} NotatorPaperSurface;

typedef enum NotatorPaperTemplate {
    NOTATOR_TEMPLATE_BLANK          = 0,
    NOTATOR_TEMPLATE_DOTTED_5MM     = 1,
    NOTATOR_TEMPLATE_RULED_NARROW   = 2,
    NOTATOR_TEMPLATE_RULED_STANDARD = 3,
    NOTATOR_TEMPLATE_GRID_5MM       = 4,
    NOTATOR_TEMPLATE_CORNELL        = 5
} NotatorPaperTemplate;

typedef enum NotatorShapeKind {
    NOTATOR_SHAPE_NONE      = 0,
    NOTATOR_SHAPE_LINE      = 1,
    NOTATOR_SHAPE_ARROW     = 2,
    NOTATOR_SHAPE_CIRCLE    = 3,
    NOTATOR_SHAPE_ELLIPSE   = 4,
    NOTATOR_SHAPE_RECTANGLE = 5,
    NOTATOR_SHAPE_TRIANGLE  = 6
} NotatorShapeKind;

typedef enum NotatorRenderPass {
    NOTATOR_PASS_HIGHLIGHTER = 0,
    NOTATOR_PASS_INK         = 1,
    NOTATOR_PASS_ALL         = 2
} NotatorRenderPass;

typedef struct NotatorPoint2D {
    float x;
    float y;
} NotatorPoint2D;

/* Empty/invalid rect sentinel has max_x < min_x || max_y < min_y. */
typedef struct NotatorRect {
    float min_x;
    float min_y;
    float max_x;
    float max_y;
} NotatorRect;

typedef struct NotatorInputSample {
    float    x;
    float    y;
    double   timestamp;      /* seconds (e.g. UITouch.timestamp) */
    float    force;          /* normalized pressure [0.0, 1.0+]; 0.5 default if unavailable */
    float    altitude;       /* radians [0, pi/2]; pi/2 = vertical, 0 = flat */
    float    azimuth_x;      /* unit vector x in canvas space */
    float    azimuth_y;      /* unit vector y in canvas space */
    float    roll_angle;     /* Pencil Pro barrel roll in radians [0, 2*pi); 0 if unavailable */
    uint64_t estimation_id;  /* UITouch.estimationUpdateIndex (0 if none) */
    uint8_t  is_predicted;   /* 1 if predicted touch, 0 if real/coalesced */
    uint8_t  _pad[7];        /* reserved padding; set to 0 */
} NotatorInputSample;

/* Flat GPU-ready vertex for MTLPrimitiveType.triangle (40 bytes, 4-byte aligned).
 * Ribbon segments emit 2 triangles (6 verts) with uv = (0, ±1); caps, discs, and round joins
 * emit radial fans with uv = (0, 0) at center and unit circle (cos, sin) on rim. `edge_dist`
 * stores the rib core `half_width` in pt (AA feather = 0.75 pt), so fragment shaders evaluate
 * exact analytic signed distance as:
 *   sd = edge_dist - length(uv) * (edge_dist + 0.75)
 * Pencil (grain > 0) instead emits a six-vertex sweep in unit nib coordinates.
 * Its centerline runs from u = -(edge_dist - 1) to +(edge_dist - 1), v = 0.
 * The quad includes transparent padding outside the unit disc at each end. */
typedef struct NotatorInkVertex {
    float x;         /* canvas x in points */
    float y;         /* canvas y in points */
    float u;         /* radial SDF x coordinate (0 on ribbon quads, cos/sin on circular caps/joins) */
    float v;         /* radial SDF y coordinate ([-1, +1] across ribbon, 0 at cap center) */
    float r;         /* red [0.0, 1.0] */
    float g;         /* green [0.0, 1.0] */
    float b;         /* blue [0.0, 1.0] */
    float a;         /* alpha [0.0, 1.0] */
    float edge_dist; /* core half-width in points, or Pencil sweep extent in nib units */
    float grain;     /* pencil paper-tooth intensity [0.0, 1.0] */
} NotatorInkVertex;

typedef struct NotatorBrushConfig {
    NotatorToolKind tool;
    float           width_pt;
    float           color_r;
    float           color_g;
    float           color_b;
    float           color_a;
    float           smoothing;                 /* [0.0, 1.0] One-Euro stabilization strength */
    float           pressure_sensitivity;      /* [0.0, 1.0] Pencil lead softness or pen pressure response */
    float           tilt_sensitivity;          /* [0.0, 1.0] */
    uint8_t         scribble_to_erase_enabled; /* 1 = enabled, 0 = disabled */
    uint8_t         hold_to_snap_enabled;      /* 1 = enabled, 0 = disabled */
    uint8_t         eraser_highlighter_only;   /* 1 = eraser affects only highlighter strokes */
    uint8_t         _pad;                      /* reserved padding; set to 0 */
} NotatorBrushConfig;

typedef struct NotatorStrokeUpdateResult {
    NotatorRect      dirty_rect;            /* empty (max_x < min_x) if no visual change */
    uint32_t         active_vertex_count;
    uint32_t         predicted_vertex_count;
    uint32_t         scribble_target_count;
    NotatorShapeKind snapped_shape;
    uint8_t          scribble_active;       /* 1 while scribble-to-erase targets are highlighted */
    uint8_t          committed_changed;     /* 1 when committed tile cache must re-rasterize dirty_rect */
    uint8_t          erased_by_scribble;    /* 1 on stroke_end when scribble atomically erased targets */
    uint8_t          _pad;
} NotatorStrokeUpdateResult;

typedef struct NotatorEstimationUpdateResult {
    NotatorRect dirty_rect;        /* empty (max_x < min_x) if no matching sample found */
    uint8_t     committed_changed; /* 1 only if an already-committed stroke was patched */
    uint8_t     active_changed;    /* 1 if the active in-progress stroke was patched */
    uint8_t     _pad[6];
} NotatorEstimationUpdateResult;

/* ============================================================================
 * Lifecycle & Error Handling
 * ============================================================================ */

/* Opens or creates a SQLite WAL database at `db_path` (or ":memory:"). Returns NULL on error. */
NotatorEngine *notator_engine_new(const char *db_path);

/* Flushes any unsaved active page and frees the engine. Safe to pass NULL. */
void notator_engine_free(NotatorEngine *engine);

/* Frees a UTF-8 C string returned by any `notator_*` function. Safe to pass NULL. */
void notator_string_free(char *ptr);

/* Returns the last error message as a newly allocated string (free with notator_string_free), or NULL. */
char *notator_last_error(const NotatorEngine *engine);

/* ============================================================================
 * Library CRUD (Folders, Tags, Notebooks, Pages) — JSON Metadata
 * ============================================================================ */

/* Folder JSON: {"id":"...","name":"...","created_at":0,"updated_at":0,"notebook_count":0} */
char *notator_folder_create(NotatorEngine *engine, const char *name);
bool  notator_folder_rename(NotatorEngine *engine, const char *folder_id, const char *new_name);
bool  notator_folder_delete(NotatorEngine *engine, const char *folder_id);
char *notator_folders_list_json(NotatorEngine *engine);

/* Tag JSON: {"id":"...","name":"...","notebook_count":0} */
char *notator_tag_create(NotatorEngine *engine, const char *name);
bool  notator_tag_delete(NotatorEngine *engine, const char *tag_id);
char *notator_tags_list_json(NotatorEngine *engine);
bool  notator_notebook_add_tag(NotatorEngine *engine, const char *notebook_id, const char *tag_id);
bool  notator_notebook_remove_tag(NotatorEngine *engine, const char *notebook_id, const char *tag_id);

/* NotebookSummary JSON:
 * {"id":"...","title":"...","folder_id":null|"...", "is_pinned":false,
 *  "created_at":0,"updated_at":0,"page_count":1,"first_page_id":"...",
 *  "first_page_surface":0,"first_page_template":1,
 *  "first_page_width_pt":612.0,"first_page_height_pt":792.0,
 *  "tags":[{"id":"...","name":"..."}]} */
char *notator_notebook_create(
    NotatorEngine       *engine,
    const char          *title,
    const char          *folder_id_nullable,
    NotatorPaperSurface  surface,
    NotatorPaperTemplate template_kind
);

char *notator_notebook_create_with_size(
    NotatorEngine       *engine,
    const char          *title,
    const char          *folder_id_nullable,
    NotatorPaperSurface  surface,
    NotatorPaperTemplate template_kind,
    float                width_pt,
    float                height_pt
);

/* Lists notebooks filtered by optional folder_id, tag_id, pinned_only, and case-insensitive search_query. */
char *notator_notebook_list_json(
    NotatorEngine *engine,
    const char    *folder_id_nullable,
    const char    *tag_id_nullable,
    bool           pinned_only,
    const char    *search_query_nullable
);

/* NotebookDetail JSON: NotebookSummary fields + "pages": [PageInfo, ...] */
char *notator_notebook_get_json(NotatorEngine *engine, const char *notebook_id);
bool  notator_notebook_rename(NotatorEngine *engine, const char *notebook_id, const char *new_title);
bool  notator_notebook_set_pinned(NotatorEngine *engine, const char *notebook_id, bool pinned);
bool  notator_notebook_move_folder(NotatorEngine *engine, const char *notebook_id, const char *folder_id_nullable);
char *notator_notebook_duplicate(NotatorEngine *engine, const char *notebook_id);
bool  notator_notebook_delete(NotatorEngine *engine, const char *notebook_id);

/* PageInfo JSON:
 * {"id":"...","notebook_id":"...","page_index":0,"surface":0,"template":1,
 *  "width_pt":612.0,"height_pt":792.0,"updated_at":0,
 *  "pdf_asset_id":null|"...","pdf_page_index":null|0} */
char *notator_page_add(
    NotatorEngine       *engine,
    const char          *notebook_id,
    NotatorPaperSurface  surface,
    NotatorPaperTemplate template_kind,
    float                width_pt,
    float                height_pt
);
char *notator_page_add_with_pdf(
    NotatorEngine       *engine,
    const char          *notebook_id,
    NotatorPaperSurface  surface,
    NotatorPaperTemplate template_kind,
    float                width_pt,
    float                height_pt,
    const char          *pdf_asset_id_nullable,
    int32_t              pdf_page_index
);
bool  notator_page_set_pdf_background(
    NotatorEngine *engine,
    const char    *page_id,
    const char    *pdf_asset_id_nullable,
    int32_t        pdf_page_index
);
bool  notator_page_delete(NotatorEngine *engine, const char *page_id);
bool  notator_page_extend_right_margin(NotatorEngine *engine, const char *page_id, float margin_pt);
/* NULL preserves that setting on each page. */
bool  notator_notebook_set_appearance(
    NotatorEngine              *engine,
    const char                 *notebook_id,
    const NotatorPaperSurface  *surface,
    const NotatorPaperTemplate *template_kind
);
bool  notator_page_set_appearance(
    NotatorEngine       *engine,
    const char          *page_id,
    NotatorPaperSurface  surface,
    NotatorPaperTemplate template_kind
);
bool  notator_page_open(NotatorEngine *engine, const char *page_id);
bool  notator_page_save(NotatorEngine *engine);
/* Non-blocking background autosave handoff (coalescing per-page; synchronous for ":memory:"). */
bool  notator_page_save_async(NotatorEngine *engine);
/* Flush barrier: waits until all queued/in-flight background writes commit (false on error). */
bool  notator_saves_flush(NotatorEngine *engine);
bool  notator_saves_has_pending(const NotatorEngine *engine);
/* Returns latest unrecovered background save error (free with notator_string_free), or NULL. */
char *notator_saves_last_error(const NotatorEngine *engine);
/* Flushes pending writes and truncates the SQLite WAL file cleanly for backgrounding/backups. */
bool  notator_storage_checkpoint(NotatorEngine *engine);
/* Returns JSON array of distinct referenced `pdf_asset_id` strings (free with notator_string_free). */
char *notator_pdf_referenced_assets_json(NotatorEngine *engine);
/* Evicts `page_id` from neighbor cache and reloads it if currently open with no active gesture. */
bool  notator_page_reload(NotatorEngine *engine, const char *page_id);
char *notator_page_info_json(NotatorEngine *engine, const char *page_id);

/* ============================================================================
 * 240Hz Ink, Smoothing, Prediction, Estimation Patch & Gestures
 * ============================================================================ */

void notator_set_brush(NotatorEngine *engine, NotatorBrushConfig brush);

NotatorStrokeUpdateResult notator_stroke_begin(NotatorEngine *engine, NotatorInputSample sample);
NotatorStrokeUpdateResult notator_stroke_begin_at_zoom(NotatorEngine *engine, NotatorInputSample sample, float zoom);

NotatorStrokeUpdateResult notator_stroke_append(
    NotatorEngine            *engine,
    const NotatorInputSample *samples,
    size_t                    count
);

/* Sets ephemeral predicted samples (pass count = 0 to clear). Never mutates committed stroke state. */
NotatorStrokeUpdateResult notator_stroke_set_predicted(
    NotatorEngine            *engine,
    const NotatorInputSample *samples,
    size_t                    count
);

/* Late Apple Pencil estimation patch by estimation_id; returns tight dirty rect of re-tessellated region. */
NotatorRect notator_update_estimated_sample(NotatorEngine *engine, NotatorInputSample sample);

/* Batched late Apple Pencil estimation patch: patches all matching samples in a single pass,
 * re-tessellating the active stroke at most once. `committed_changed` is 1 ONLY when an
 * already-committed stroke was patched (requiring TileCache invalidation); when only the
 * active stroke changed, `active_changed` is 1 and `committed_changed` is 0. */
NotatorEstimationUpdateResult notator_update_estimated_samples(
    NotatorEngine            *engine,
    const NotatorInputSample *samples,
    size_t                    count
);

/* Hold-to-Snap: fits Line/Arrow/Circle/Ellipse/Rectangle/Triangle on active stroke (<0.2ms). */
NotatorStrokeUpdateResult notator_stroke_hold_snap(NotatorEngine *engine);

/* Hold-to-Snap with explicit 0/45/90 deg angle-snapping and grid-snapping options. */
NotatorStrokeUpdateResult notator_stroke_hold_snap_ex(
    NotatorEngine *engine,
    bool           snap_angles,
    bool           snap_to_grid,
    float          grid_spacing_pt
);

/* Ends active stroke/eraser/scribble/lasso gesture, commits atomic undo entry, updates spatial index. */
NotatorStrokeUpdateResult notator_stroke_end(NotatorEngine *engine);

/* Cancels in-progress stroke without committing; returns dirty rect to clear. */
NotatorRect notator_stroke_cancel(NotatorEngine *engine);

/* ============================================================================
 * Zero-Copy Vertex Buffer Queries (Flat Triangle List)
 * ============================================================================ */

const NotatorInkVertex *notator_active_vertices(const NotatorEngine *engine, size_t *out_count);
/* Update a buffer's revision token and return the length of its unchanged vertex prefix.
 * Pass zero for a new buffer. Query together with active_vertices before the next mutation. */
size_t                  notator_active_vertex_prefix(const NotatorEngine *engine, uint64_t *revision);
bool                    notator_active_is_highlighter(const NotatorEngine *engine);
const NotatorInkVertex *notator_predicted_vertices(const NotatorEngine *engine, size_t *out_count);
const NotatorInkVertex *notator_scribble_highlight_vertices(const NotatorEngine *engine, size_t *out_count);
const NotatorInkVertex *notator_last_committed_stroke_vertices(const NotatorEngine *engine, size_t *out_count);
bool                    notator_last_committed_stroke_is_highlighter(const NotatorEngine *engine);

/* Queries all committed strokes intersecting `rect` in z-order for the requested render pass. */
const NotatorInkVertex *notator_query_rect_vertices(
    NotatorEngine    *engine,
    NotatorRect       rect,
    NotatorRenderPass pass_kind,
    size_t           *out_count
);

/* Queries committed strokes intersecting `rect` for any page (active or neighbor LRU cache). */
const NotatorInkVertex *notator_query_page_rect_vertices(
    NotatorEngine    *engine,
    const char       *page_id,
    NotatorRect       rect,
    NotatorRenderPass pass_kind,
    size_t           *out_count
);

/* Returns vertices of the stroke currently hovered under (x, y) within `radius_pt` (for Stroke Eraser hover). */
const NotatorInkVertex *notator_hover_hit_vertices(
    NotatorEngine *engine,
    float          x,
    float          y,
    float          radius_pt,
    size_t        *out_count
);

/* Loads & tessellates any page's strokes for library thumbnail rendering without disturbing the active page. */
const NotatorInkVertex *notator_page_thumbnail_vertices(
    NotatorEngine    *engine,
    const char       *page_id,
    NotatorRenderPass pass_kind,
    size_t           *out_count
);

/* ============================================================================
 * Lasso Selection
 * ============================================================================ */

const NotatorPoint2D *notator_lasso_outline_points(const NotatorEngine *engine, size_t *out_count);
uint32_t              notator_lasso_selected_count(const NotatorEngine *engine);
NotatorRect           notator_lasso_selected_bounds(const NotatorEngine *engine);
NotatorRect           notator_lasso_translate(NotatorEngine *engine, float dx, float dy);
NotatorRect           notator_lasso_transform(
    NotatorEngine *engine,
    float          pivot_x,
    float          pivot_y,
    float          scale_x,
    float          scale_y,
    float          rotation_rad,
    float          dx,
    float          dy
);
NotatorRect           notator_lasso_recolor(NotatorEngine *engine, float r, float g, float b, float a);
uint32_t              notator_lasso_copy(NotatorEngine *engine);
bool                  notator_lasso_has_clipboard(const NotatorEngine *engine);
NotatorRect           notator_lasso_duplicate(NotatorEngine *engine, float offset_x, float offset_y);
NotatorRect           notator_lasso_paste(NotatorEngine *engine, float center_x, float center_y);
bool                  notator_lasso_commit_transform(NotatorEngine *engine);
NotatorRect           notator_lasso_delete_selected(NotatorEngine *engine);
void                  notator_lasso_clear(NotatorEngine *engine);

/* ============================================================================
 * Undo / Redo, Page Utilities & PDF Vector Export
 * ============================================================================ */

bool        notator_can_undo(const NotatorEngine *engine);
bool        notator_can_redo(const NotatorEngine *engine);
NotatorRect notator_undo(NotatorEngine *engine);
NotatorRect notator_redo(NotatorEngine *engine);

// Moves whole strokes below y by dy. Returns an empty rect if the edit cannot fit.
NotatorRect notator_page_insert_space(
    NotatorEngine *engine, const char *page_id, float y, float dy, float page_height
);
NotatorRect notator_page_clear(NotatorEngine *engine);
uint32_t    notator_page_stroke_count(const NotatorEngine *engine);
uint64_t    notator_page_encoded_byte_size(const NotatorEngine *engine);

/* Append a bounded batch of page-coordinate paths as one undo step. */
NotatorRect notator_add_agent_ink(NotatorEngine *engine, const char *page_id, NotatorPoint2D size,
    const NotatorPoint2D *points, size_t count, const uint32_t *lengths, size_t paths);

/* Only the idle, open page can be captured. The immutable result outlives the
 * engine and can be drawn on a worker. Borrowed buffers expire on callback return. */
typedef struct NotatorSnapshot NotatorSnapshot;
typedef void (*NotatorDrawPath)(void *context, const float *rgba, bool highlighter,
                                const NotatorPoint2D *points, size_t count, float width);
NotatorSnapshot *notator_snapshot_new(NotatorEngine *engine, const char *page_id);
bool notator_snapshot_draw(const NotatorSnapshot *snapshot, void *context, NotatorDrawPath visit);
void notator_snapshot_free(NotatorSnapshot *snapshot);

/* Exports vector stroke paths for crisp PDF rendering (caller frees via notator_string_free).
 * JSON: {"page_id":"...","width_pt":612.0,"height_pt":792.0,"surface":0,"template":1,
 *        "pdf_asset_id":null|"...","pdf_page_index":null|0,
 *        "strokes":[{"tool":0,"r":0.1,"g":0.1,"b":0.1,"a":1.0,"width_pt":2.0,
 *                    "is_highlighter":false,"points":[{"x":10.0,"y":20.0,"w":2.1},...]}]} */
char *notator_page_export_strokes_json(NotatorEngine *engine, const char *page_id);

/* ============================================================================
 * CloudKit Sync State, Assets & Remote Batch Apply
 * ============================================================================ */

typedef struct NotatorByteBuf {
    uint8_t *ptr;
    size_t   len;
    size_t   cap;
    uint8_t  found;
    uint8_t  _pad[7];
} NotatorByteBuf;

typedef struct NotatorBlobSlice {
    const uint8_t *ptr;
    size_t         len;
} NotatorBlobSlice;

void           notator_byte_buf_free(NotatorByteBuf buf);
bool           notator_notebook_set_auto_blank(NotatorEngine *engine, const char *notebook_id, bool is_auto_blank);
bool           notator_pdf_asset_upsert(NotatorEngine *engine, const char *asset_id, const char *sha256, int64_t byte_size, int32_t page_count, int32_t local_state);
bool           notator_pdf_asset_set_local_state(NotatorEngine *engine, const char *asset_id, int32_t local_state);
char          *notator_pdf_assets_list_json(NotatorEngine *engine);
bool           notator_scratch_sheet_upsert(NotatorEngine *engine, const char *notebook_id, float width_pt, float height_pt, const uint8_t *blob_ptr, size_t blob_len);
NotatorByteBuf notator_scratch_sheet_read_blob(NotatorEngine *engine, const char *notebook_id);
bool           notator_sync_set_state(NotatorEngine *engine, const char *key, const uint8_t *data, size_t len);
NotatorByteBuf notator_sync_get_state(NotatorEngine *engine, const char *key);
char          *notator_sync_pending_changes_json(NotatorEngine *engine, uint32_t limit);
NotatorByteBuf notator_sync_read_record_blob(NotatorEngine *engine, const char *record_type, const char *record_id);
NotatorByteBuf notator_sync_read_system_fields(NotatorEngine *engine, const char *record_type, const char *record_id);
bool           notator_sync_mark_pushed(NotatorEngine *engine, const char *record_type, const char *record_id, uint64_t pushed_local_revision, const char *pushed_blob_hash_nullable, const uint8_t *system_fields_ptr, size_t system_fields_len);
char          *notator_sync_apply_remote_batch_json(NotatorEngine *engine, const char *changes_json, const NotatorBlobSlice *blobs, size_t blob_count);
bool           notator_sync_reset_cloud_metadata(NotatorEngine *engine, bool mark_all_dirty);

#ifdef __cplusplus
}
#endif

#endif /* NOTATOR_CORE_H */
