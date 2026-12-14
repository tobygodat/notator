use serde::{Deserialize, Serialize};

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NotatorToolKind {
    FountainPen = 0,
    Ballpoint = 1,
    Monoline = 2,
    Pencil = 3,
    Highlighter = 4,
    EraserStroke = 5,
    EraserPrecision = 6,
    Lasso = 7,
    BrushPen = 8,
    EraserLayer = 9,
}

impl NotatorToolKind {
    pub fn from_u32(v: u32) -> Option<Self> {
        match v {
            0 => Some(Self::FountainPen),
            1 => Some(Self::Ballpoint),
            2 => Some(Self::Monoline),
            3 => Some(Self::Pencil),
            4 => Some(Self::Highlighter),
            5 => Some(Self::EraserStroke),
            6 => Some(Self::EraserPrecision),
            7 => Some(Self::Lasso),
            8 => Some(Self::BrushPen),
            9 => Some(Self::EraserLayer),
            _ => None,
        }
    }

    pub fn is_ink_tool(self) -> bool {
        matches!(
            self,
            Self::FountainPen
                | Self::Ballpoint
                | Self::Monoline
                | Self::BrushPen
                | Self::Pencil
                | Self::Highlighter
        )
    }

    pub fn is_highlighter(self) -> bool {
        matches!(self, Self::Highlighter)
    }
}

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NotatorPaperSurface {
    WarmAlabaster = 0,
    PurePaper = 1,
    Sepia = 2,
    WarmCharcoal = 3,
}

impl NotatorPaperSurface {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::PurePaper,
            2 => Self::Sepia,
            3 => Self::WarmCharcoal,
            _ => Self::WarmAlabaster,
        }
    }
}

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NotatorPaperTemplate {
    Blank = 0,
    Dotted5mm = 1,
    RuledNarrow = 2,
    RuledStandard = 3,
    Grid5mm = 4,
    Cornell = 5,
}

impl NotatorPaperTemplate {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::Dotted5mm,
            2 => Self::RuledNarrow,
            3 => Self::RuledStandard,
            4 => Self::Grid5mm,
            5 => Self::Cornell,
            _ => Self::Blank,
        }
    }
}

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NotatorShapeKind {
    None = 0,
    Line = 1,
    Arrow = 2,
    Circle = 3,
    Ellipse = 4,
    Rectangle = 5,
    Triangle = 6,
}

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NotatorRenderPass {
    Highlighter = 0,
    Ink = 1,
    All = 2,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorPoint2D {
    pub x: f32,
    pub y: f32,
}

impl NotatorPoint2D {
    pub const fn new(x: f32, y: f32) -> Self {
        Self { x, y }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorRect {
    pub min_x: f32,
    pub min_y: f32,
    pub max_x: f32,
    pub max_y: f32,
}

impl Default for NotatorRect {
    fn default() -> Self {
        Self::EMPTY
    }
}

impl NotatorRect {
    pub const EMPTY: Self = Self {
        min_x: 0.0,
        min_y: 0.0,
        max_x: -1.0,
        max_y: -1.0,
    };

    pub const fn new(min_x: f32, min_y: f32, max_x: f32, max_y: f32) -> Self {
        Self {
            min_x,
            min_y,
            max_x,
            max_y,
        }
    }

    pub fn is_empty(self) -> bool {
        self.max_x < self.min_x || self.max_y < self.min_y
    }

    pub fn from_point(x: f32, y: f32, pad: f32) -> Self {
        Self {
            min_x: x - pad,
            min_y: y - pad,
            max_x: x + pad,
            max_y: y + pad,
        }
    }

    pub fn include_point(&mut self, x: f32, y: f32) {
        if self.is_empty() {
            self.min_x = x;
            self.min_y = y;
            self.max_x = x;
            self.max_y = y;
        } else {
            self.min_x = self.min_x.min(x);
            self.min_y = self.min_y.min(y);
            self.max_x = self.max_x.max(x);
            self.max_y = self.max_y.max(y);
        }
    }

    pub fn union(self, other: Self) -> Self {
        if self.is_empty() {
            return other;
        }
        if other.is_empty() {
            return self;
        }
        Self {
            min_x: self.min_x.min(other.min_x),
            min_y: self.min_y.min(other.min_y),
            max_x: self.max_x.max(other.max_x),
            max_y: self.max_y.max(other.max_y),
        }
    }

    pub fn expand(self, margin: f32) -> Self {
        if self.is_empty() {
            return self;
        }
        Self {
            min_x: self.min_x - margin,
            min_y: self.min_y - margin,
            max_x: self.max_x + margin,
            max_y: self.max_y + margin,
        }
    }

    pub fn intersects(self, other: Self) -> bool {
        if self.is_empty() || other.is_empty() {
            return false;
        }
        self.min_x <= other.max_x
            && self.max_x >= other.min_x
            && self.min_y <= other.max_y
            && self.max_y >= other.min_y
    }

    pub fn width(self) -> f32 {
        if self.is_empty() {
            0.0
        } else {
            self.max_x - self.min_x
        }
    }

    pub fn height(self) -> f32 {
        if self.is_empty() {
            0.0
        } else {
            self.max_y - self.min_y
        }
    }

    pub fn diagonal(self) -> f32 {
        if self.is_empty() {
            0.0
        } else {
            let w = self.width();
            let h = self.height();
            (w * w + h * h).sqrt()
        }
    }

    pub fn translate(self, dx: f32, dy: f32) -> Self {
        if self.is_empty() {
            self
        } else {
            Self {
                min_x: self.min_x + dx,
                min_y: self.min_y + dy,
                max_x: self.max_x + dx,
                max_y: self.max_y + dy,
            }
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorInputSample {
    pub x: f32,
    pub y: f32,
    pub timestamp: f64,
    pub force: f32,
    pub altitude: f32,
    pub azimuth_x: f32,
    pub azimuth_y: f32,
    pub roll_angle: f32,
    pub estimation_id: u64,
    pub is_predicted: u8,
    pub _pad: [u8; 7],
}

impl Default for NotatorInputSample {
    fn default() -> Self {
        Self {
            x: 0.0,
            y: 0.0,
            timestamp: 0.0,
            force: 0.5,
            altitude: std::f32::consts::FRAC_PI_2,
            azimuth_x: 1.0,
            azimuth_y: 0.0,
            roll_angle: 0.0,
            estimation_id: 0,
            is_predicted: 0,
            _pad: [0; 7],
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorInkVertex {
    pub x: f32,
    pub y: f32,
    pub u: f32,
    pub v: f32,
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
    pub edge_dist: f32,
    pub grain: f32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorBrushConfig {
    pub tool: NotatorToolKind,
    pub width_pt: f32,
    pub color_r: f32,
    pub color_g: f32,
    pub color_b: f32,
    pub color_a: f32,
    pub smoothing: f32,
    pub pressure_sensitivity: f32,
    pub tilt_sensitivity: f32,
    pub scribble_to_erase_enabled: u8,
    pub hold_to_snap_enabled: u8,
    pub eraser_highlighter_only: u8,
    pub _pad: u8,
}

impl Default for NotatorBrushConfig {
    fn default() -> Self {
        Self {
            tool: NotatorToolKind::FountainPen,
            width_pt: 2.2,
            color_r: 0.102, // #1A1918 Obsidian Ink
            color_g: 0.098,
            color_b: 0.094,
            color_a: 1.0,
            smoothing: 0.4,
            pressure_sensitivity: 0.75,
            tilt_sensitivity: 0.65,
            scribble_to_erase_enabled: 1,
            hold_to_snap_enabled: 1,
            eraser_highlighter_only: 0,
            _pad: 0,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorStrokeUpdateResult {
    pub dirty_rect: NotatorRect,
    pub active_vertex_count: u32,
    pub predicted_vertex_count: u32,
    pub scribble_target_count: u32,
    pub snapped_shape: NotatorShapeKind,
    pub scribble_active: u8,
    pub committed_changed: u8,
    pub erased_by_scribble: u8,
    pub _pad: u8,
}

impl Default for NotatorStrokeUpdateResult {
    fn default() -> Self {
        Self {
            dirty_rect: NotatorRect::EMPTY,
            active_vertex_count: 0,
            predicted_vertex_count: 0,
            scribble_target_count: 0,
            snapped_shape: NotatorShapeKind::None,
            scribble_active: 0,
            committed_changed: 0,
            erased_by_scribble: 0,
            _pad: 0,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotatorEstimationUpdateResult {
    pub dirty_rect: NotatorRect,
    pub committed_changed: u8,
    pub active_changed: u8,
    pub _pad: [u8; 6],
}

impl Default for NotatorEstimationUpdateResult {
    fn default() -> Self {
        Self {
            dirty_rect: NotatorRect::EMPTY,
            committed_changed: 0,
            active_changed: 0,
            _pad: [0; 6],
        }
    }
}

/// Internal filtered/stored point used across spline, tessellation, and codec.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StrokePoint {
    pub x: f32,
    pub y: f32,
    pub timestamp: f64,
    pub force: f32,
    pub altitude: f32,
    pub azimuth_x: f32,
    pub azimuth_y: f32,
    pub roll_angle: f32,
    pub estimation_id: u64,
}

impl StrokePoint {
    pub fn from_input(s: NotatorInputSample) -> Self {
        let mut ax = s.azimuth_x;
        let mut ay = s.azimuth_y;
        let alen = (ax * ax + ay * ay).sqrt();
        if alen > 1e-4 {
            ax /= alen;
            ay /= alen;
        } else {
            ax = 1.0;
            ay = 0.0;
        }
        Self {
            x: s.x,
            y: s.y,
            timestamp: s.timestamp,
            force: if s.force.is_finite() && s.force >= 0.0 {
                s.force.clamp(0.0, 2.0)
            } else {
                0.5
            },
            altitude: if s.altitude.is_finite() {
                s.altitude.clamp(0.0, std::f32::consts::FRAC_PI_2)
            } else {
                std::f32::consts::FRAC_PI_2
            },
            azimuth_x: ax,
            azimuth_y: ay,
            roll_angle: if s.roll_angle.is_finite() {
                s.roll_angle
            } else {
                0.0
            },
            estimation_id: s.estimation_id,
        }
    }

    pub fn azimuth_angle(self) -> f32 {
        self.azimuth_y.atan2(self.azimuth_x)
    }
}

/// Stored brush style persisted with each committed stroke.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StrokeStyle {
    /// Additional quarter-steps above 1× at capture. Zero preserves legacy geometry.
    pub density: u8,
    /// Screen-space dynamics and an elliptical Fountain nib for new Pen strokes.
    pub pen_v2: bool,
    pub tool: NotatorToolKind,
    pub width_pt: f32,
    pub color: [f32; 4],
    pub pressure_sensitivity: f32,
    pub tilt_sensitivity: f32,
}

impl StrokeStyle {
    pub fn capture_scale(self) -> f32 {
        1.0 + f32::from(self.density) * 0.25
    }
}

impl From<NotatorBrushConfig> for StrokeStyle {
    fn from(b: NotatorBrushConfig) -> Self {
        Self {
            density: 0,
            pen_v2: matches!(b.tool, NotatorToolKind::FountainPen | NotatorToolKind::Ballpoint | NotatorToolKind::BrushPen),
            tool: b.tool,
            width_pt: b.width_pt.clamp(0.25, 128.0),
            color: [
                b.color_r.clamp(0.0, 1.0),
                b.color_g.clamp(0.0, 1.0),
                b.color_b.clamp(0.0, 1.0),
                b.color_a.clamp(0.0, 1.0),
            ],
            pressure_sensitivity: b.pressure_sensitivity.clamp(0.0, 1.0),
            tilt_sensitivity: b.tilt_sensitivity.clamp(0.0, 1.0),
        }
    }
}

// Compile-time ABI size assertions matching `include/notator_core.h`.
const _: () = {
    assert!(std::mem::size_of::<NotatorToolKind>() == 4);
    assert!(std::mem::size_of::<NotatorPaperSurface>() == 4);
    assert!(std::mem::size_of::<NotatorPaperTemplate>() == 4);
    assert!(std::mem::size_of::<NotatorShapeKind>() == 4);
    assert!(std::mem::size_of::<NotatorRenderPass>() == 4);
    assert!(std::mem::size_of::<NotatorPoint2D>() == 8);
    assert!(std::mem::size_of::<NotatorRect>() == 16);
    assert!(std::mem::size_of::<NotatorInputSample>() == 56);
    assert!(std::mem::size_of::<NotatorInkVertex>() == 40);
    assert!(std::mem::size_of::<NotatorBrushConfig>() == 40);
    assert!(std::mem::size_of::<NotatorStrokeUpdateResult>() == 36);
    assert!(std::mem::size_of::<NotatorEstimationUpdateResult>() == 24);
};
