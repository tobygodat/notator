# Design system: Notator

## Overview

Notator adapts Anthropic's warm literary parchment and olive-charcoal visual language to native iPadOS. Chrome stays quiet and tactile: warm neutrals, 1px hairline rings, editorial serif titles paired with clean sans-serif controls, high-opacity warm floating pills (zero live Gaussian blur over the 120Hz Metal surface), and snappy perceptual Apple Fluid springs.

The app icon (`assets/icon.svg`) uses a vertical terracotta gradient (`#D97757` to `#C15F3C`) with a warm alabaster (`#FAF9F5`) editorial serif `N` and a subtle nib cut so the launcher mark matches the in-app tint.

### Rules

- Keep writing chrome on one floating top pill row and one floating pen dock.
- Never place explainer subtitles under headers or promotional banners anywhere in the app.
- Use warm yellow-brown neutral tones across every chrome surface. Never use cool blue-gray or pure `#000000`.

## Colors

### UI chrome tokens

Light (Warm Parchment) and Dark (Warm Charcoal) appearances are both first-class. Depth relies on `1px` hairline borders (`border.hairline`) and soft ambient elevation rather than heavy drop shadows.

| Token | Light (Warm Parchment) | Dark (Warm Charcoal) | Usage |
| --- | --- | --- | --- |
| `surface.desk` | `#F2F0E8` | `#141413` | Backdrop behind pages and library canvas |
| `surface.sidebar` | `#FAF9F5` | `#1F1E1B` | Collapsible sidebar and secondary chrome |
| `surface.pill` | `#FFFFFF` at 96% (solid `#FAF9F5` under Reduce Transparency) | `#2B2A27` at 96% (solid `#1F1E1B` under Reduce Transparency) | Floating top pills and pen dock (zero live backdrop blur over 120Hz Metal) |
| `surface.popover` | `#FFFFFF` (solid) | `#2B2A27` (solid) | Tool, color, and page popovers |
| `surface.control` | `#EFECE4` | `#353430` | Search field, segmented track, inactive chips |
| `border.hairline` | `#DEDCD1` | `#3D3C38` | 1px structural ring around pills, cards, sidebar |
| `border.subtle` | `#E8E6DC` | `#2E2D29` | Hairline dividers inside popovers and lists |
| `ink.primary` | `#141413` | `#F5F4EE` | Titles, primary labels, active icons |
| `ink.secondary` | `#5E5D59` | `#A8A69E` | Metadata, page counts, inactive tool icons |
| `ink.muted` | `#87867F` | `#73716A` | Placeholders, disabled controls (0.35 alpha on buttons) |
| `accent.primary` | `#D97757` | `#D97757` | Primary `+` New Note button, active selection ring, sliders |
| `accent.pressed` | `#C15F3C` | `#E2886A` | Pointer-down pressed state |
| `accent.text` | `#B85A3A` | `#E48B6D` | Small interactive text and links (4.5:1 AA contrast or higher) |
| `accent.subtle` | `#F6E7DF` | `#3B2922` | Active tool capsule fill, selected sidebar row |
| `semantic.destructive` | `#C2413B` | `#E56B64` | Delete actions, destructive confirmation |
| `semantic.success` | `#5B7344` | `#8FA874` | Saved or export confirmation |
| `scrim.modal` | `rgba(20, 20, 19, 0.22)` | `rgba(0, 0, 0, 0.48)` | Portrait sidebar drawer backdrop only |

### Paper finishes and templates

Paper finishes are independent of the UI theme, with an optional auto-match setting.

| Paper finish | Fill | Rule or dot grid (5mm / 7mm) | Margin rule |
| --- | --- | --- | --- |
| Warm Alabaster (default) | `#FAF9F5` | `#E5E3D8` | `#E4C5BA` |
| Pure Paper | `#FFFFFF` | `#EBEBE8` | `#ECCBC0` |
| Sepia | `#F2EAD9` | `#DDD1BA` | `#D6B39F` |
| Warm Charcoal Dark | `#1F1E1B` | `#32312D` | `#5A3B31` |

Page templates available in the Page popover: Blank, Dotted (5mm), Ruled Narrow (6.5mm), Ruled Standard (8mm), Grid (5mm), and Cornell.

### Adaptive ink swatches

The pen dock shows quick dots 1 through 3 by default. The Color popover displays all 8 swatches in a 4x2 grid plus a native `ColorPicker` button. Each swatch adapts automatically when rendered on Warm Charcoal Dark paper.

| # | Swatch | Light paper | Dark paper auto-adapt | Dock default |
| --- | --- | --- | --- | --- |
| 1 | Obsidian Ink / Warm Chalk | `#1A1918` | `#F2F0E8` | Quick 1 |
| 2 | Terracotta | `#C96442` | `#E38566` | Quick 2 |
| 3 | Slate Blue | `#3B6FA0` | `#79AAD8` | Quick 3 |
| 4 | Moss Olive | `#5B7344` | `#8FA874` | Popover |
| 5 | Plum Fig | `#9E4A68` | `#D17A99` | Popover |
| 6 | Ochre Amber | `#B87A1E` | `#E0A84B` | Popover |
| 7 | Warm Graphite | `#63625C` | `#A6A49B` | Popover |
| 8 | Crimson Brick | `#B83B3B` | `#E36B6B` | Popover |

### Highlighter presets

Highlighters render behind ink with multiply or max-alpha blending at 32% opacity on light paper and 26% opacity on dark paper so overlapping strokes never self-darken.

| Preset | Hex |
| --- | --- |
| Warm Sun | `#F4D35E` |
| Apricot Blush | `#F0A586` |
| Sage Mist | `#A6C49F` |
| Sky Wash | `#8BBCE5` |
| Rose Fog | `#DF9BB4` |

### Rules

- Use one accent family (`accent.*`) strictly for primary actions, active states, and sliders.
- Never stack live Gaussian backdrop blur (`.ultraThinMaterial`) over the 120Hz Metal writing canvas. Floating pills use crisp high-opacity `surface.pill` (`96%`) with a `1px border.hairline`, while popovers use solid `surface.popover`.
- Auto-adapt Obsidian Ink to Warm Chalk (`#F2F0E8`) and shift colored swatches to their dark-paper equivalents on Warm Charcoal Dark paper.
- Pair terracotta active states with rings or checkmarks when Differentiate Without Color or Increase Contrast is enabled.

## Typography

Use system fonts with native Dynamic Type and zero bundled font weight overhead:

- **New York** (`.system(..., design: .serif)`): App wordmark, Library screen titles, note titles in the top pill, and library card titles.
- **SF Pro** (`.system(..., design: .default)`): Buttons, popovers, sidebar rows, tags, and menus.
- **Tabular numerals** (`.monospacedDigit()`): Page counters (`3 / 12`), stroke widths (`0.8 mm`), zoom readouts (`100%`), and metadata timestamps.

| Role | Font family | SwiftUI style and weight | Notes |
| --- | --- | --- | --- |
| Library header | New York | `.title2` (22pt) Semibold | Collapses to inline `.headline` on scroll; `-0.015em` tracking |
| Sidebar wordmark | New York | 20pt Semibold (Dynamic Type scaled) | Header row left; no tagline |
| Active note title (top pill) | New York | `.body` (17pt) Medium | Single line, tail truncation; tap to rename inline |
| Popover header | SF Pro | `.callout` (16pt) Semibold | Leading header inside floating cards |
| Card title (library) | New York | `.subheadline` (15pt) Medium | Max 1 line |
| Sidebar section and folder | SF Pro | `.callout` (16pt) Medium | 46pt minimum row height |
| Menu rows and popover controls | SF Pro | `.subheadline` (15pt) Medium | 48pt menu rows; SF Symbols `.medium` weight baseline-aligned |
| Live numeric readouts and page pill | SF Pro | `.subheadline` (15pt) Medium + `.monospacedDigit()` | `3 / 12`, `100%`, `0.8 mm` |
| Section labels and metadata | SF Pro | `.footnote` (13pt) Regular/Medium + `.monospacedDigit()` | `ink.secondary`; never use `.caption2` (`11pt`) in menus |

### Rules

- Never hard-code fixed pixel text sizes in chrome. Bind every label to a Dynamic Type text style with an 11pt absolute floor and 17pt body baseline.
- Tighten tracking to `-0.015em` on large serif headers and keep body tracking at `0`.
- Apply `.monospacedDigit()` to every numeric indicator that can change live so pills never jitter horizontally.

## Layout

### Canvas viewport

The paper canvas runs edge-to-edge across the full viewport with safe-area bleed. Floating pills sit `16pt` inside safe-area insets. Every interactive control preserves a `44x44 pt` minimum touch target.

### Notebook library and collapsible sidebar

The workspace uses a native `NavigationSplitView` (`300pt` ideal sidebar width, `280–320pt` range in landscape) that adapts to a 1:1 interactive finger-only overlay drawer with `scrim.modal`, rubber-banding, and momentum projection in portrait. Apple Pencil touches near the left edge pass straight through to the canvas without triggering the drawer.

- **Sidebar header row**. The sidebar toggle stays fixed at the workspace’s top leading inset as the sidebar opens and closes. The `Notator` wordmark follows it, with the terracotta `+` New Note button on the right (`38pt` visible fill, `44x44 pt` tap target).
- **New Note**. Tap in the sidebar or empty library to choose paper, template, size and orientation or import a PDF. Hold to create a note from one of the last three distinct styles, most recent first. Dotted, Ruled and Blank fill unused slots.
- **Search bar**: Spacious `42pt` rounded pill (`Search notes`, `surface.control`, `1px` hairline).
- **Core views**: `All Notes`, `Pinned`, and `Recent` (`46pt` rows with sliding `matchedGeometryEffect` selection pill and right-aligned tabular counts).
- **Folders**: Indented rows with the `folder` SF Symbol, folder name, and tabular count. Only the section header carries a `44x44 pt` `+` button.
- **Tags**: Horizontal-wrapping pills (`surface.control`, `#tag` in `13pt` SF Pro; selected state uses `accent.subtle` fill and `accent.text`).
- **Library canvas**: Grid or List toggle in the top-right pill.
  - **Grid (default)**: 3 to 4 columns in landscape, 2 to 3 columns in portrait, `16pt` gutter. Each card renders a live vector page-1 thumbnail inside a `12pt` radius with a `1px border.hairline` matching the note's paper finish, followed by at most 2 lines: Note Title (1 line) and metadata (`4 pages · 2h ago`).
  - **List**: Single calm row with a `36x46 pt` page preview, title, and trailing page count and date.
  - **Context actions**: Native long-press menu with Rename, Pin, Move, Tag, Duplicate, Export PDF, and Delete (with destructive confirmation).

### Rules

- Keep floating chrome `16pt` inside safe-area insets and preserve `44x44 pt` touch targets on every button.
- Cap library grid card captions at 2 lines total (1 line title, 1 line metadata).
- Verify layout behavior in Light and Dark appearances across Full Screen, Split View, Slide Over, and Stage Manager.

## Components

### Floating top pill row

Height `48pt` (`24pt` corner radius), split into Left and Right high-opacity Claude capsules (`surface.pill` + `1px border.hairline`):

- **Left capsule**: Sidebar toggle with a fill that follows drawer progress and active note title (tap to rename inline without a modal alert; max width `340pt`, compact `168pt`).
- **Right capsule**: `Undo`, `Redo`, hairline divider, page counter (`3 / 12`, `minWidth: 64pt`, tabular `15pt`), hairline divider, and overflow button (`•••`).
  - Tapping `3 / 12` opens the anchored `360pt` Page popover (`20pt` padding, `20pt` radius): `64×88pt` horizontal page thumbnail strip with `+` Add Page, `44pt`-tall paper swatches with a contrasting checkmark, and `44pt`-tall 3-column Template chips.
  - Tapping `•••` opens More Options (344 pt wide, 48 pt rows). Fit Page and Fit Width share one row beside the current zoom. Straightedge, Writing Strip and Focus Mode stay on the first panel. Writing & Pencil groups six preferences. Diagnostics holds input timing, recording, replay and benchmarks. Clear Page takes two taps.
  - Changing paper color starts one drop near the upper middle of the visible paper. The color spreads outward over 840 ms. A fine, textured edge and a faint shadow keep similar light papers distinguishable. Rules, handwriting and PDF content stay aligned as they change. All Pages uses one bloom across visible pages and leaves the gaps untouched. A second choice picks up from the current frame. Pencil contact ends the effect immediately. Reduce Motion uses a 140 ms crossfade.
- **Narrow adaptation (Portrait, Split View, Slide Over)**: Keep the Left capsule title at least `150pt` wide. Collapse Redo into a long-press on Undo and surface Pages & Redo inside the custom Overflow card when horizontal space is tight.

### Floating pen dock

The 58 pt dock starts at bottom center. Drag it to float within the editor or move near an edge to preview docking there. The grab point follows the finger as the controls turn. Releasing uses the previewed placement. Floating positions are saved relative to the available space above the Writing Strip. At 1140 pt and wider, the top dock fits between the title and page controls.

Single horizontal row (vertical when snapped to Left or Right):

1. **Tools (5 icons)**: `Pen`, `Pencil`, `Highlighter`, `Eraser`, `Lasso`. The dock and squeeze palette share five 24 pt drawings. The active tool sits in a sliding 42 pt circle. A press moves the drawing inside the fixed 44 pt target.
2. **Pinned pens** from the Pen Gallery follow the five tools. The dock collapses quick colors and sizes to the current selections to make space. Excess pins share a menu when space permits. The gallery remains accessible from Pen.
3. **Hairline divider**: `1px` vertical hairline, `22pt` tall (`border.subtle`).
4. **3 quick color dots**: `24pt` circular fill inside a `44×44 pt` hit area with a sliding `32pt` `accent.primary` active ring.
5. **3 quick stroke-size dots**: Scaled `5pt`, `8.5pt`, and `13pt` circles inside a `44×44 pt` hit area with a sliding `34pt` `accent.subtle` active circle (defaults: `0.4mm`, `0.8mm`, `1.5mm`).

**Tool selection and settings**

- A press highlights the control immediately. Releasing selects it. Squeeze shortcuts always apply the choice and close the palette.
- Tapping an already-active control opens a generous solid `surface.popover` (`300–360pt` wide, `20pt` corner radius) anchored directly to that trigger's exact `UnitPoint` origin. When triggers change, the outgoing card fades at its button while the next card opens at its own button.
- Touching the canvas with Apple Pencil dismisses any open popover directly on `touchesBegan` without swallowing ink input (no blocking SwiftUI dismiss backdrop).
  - **Pen / Pencil / Highlighter / Eraser popover (`332pt`)**: Pen offers Ballpoint and Fountain, width, Personalize, Pen Gallery and Pen Feel. Save, rename, replace, pin or delete pens in the gallery. Existing Brush and Fineliner settings still render. Pencil owns Graphite and Highlighter has its own opacity and snap controls.
  - **Eraser modes** — Standard is the default at 4.5 mm. It rubs a tip-sized gap through all touched ink with 2, 4.5 and 9 mm presets. Precision makes the same cut with finer 0.2, 1 and 4.5 mm presets. Stroke removes entire strokes. Layer Eraser cuts only the top stroke under the tip and protects the ink revealed until lift. Highlighter Only limits the choice to highlights. Each mode remembers its own three sizes and selection.
  - **Color dot popover (`320pt`)**: 4x2 adaptive ink swatch grid (`34pt` swatches / `48×48pt` hit targets) and full-width `Custom Ink` `ColorPicker` row.
  - **Size dot popover (`324pt`)**: The Pen and Pencil slider gives 0.2–1 mm the first 75% of the track and 1–6 mm the rest. Highlighter and Eraser retain linear scales.

**Distraction-free auto-fade**: When the nib writes within `24pt` of floating chrome or during strokes lasting longer than `1.2s`, pills fade to `0.22` opacity (or hide completely in Focus Mode) and stop intercepting touch input. A single finger tap on empty canvas or tapping any screen edge restores chrome.

### Apple Pencil and Pencil Pro gestures

| Capability | Behavior and feedback |
| --- | --- |
| 240Hz ink drawing | Zero-lag stroke under nib (`coalescedTouches` plus ephemeral `predictedTouches`). Palm is rejected unconditionally when Apple Pencil is active. |
| Hover preview (up to 12mm) | 120Hz hairline cursor showing exact stroke diameter and ink hue. Fountain Pen, chisel Highlighter, and tilted Pencil render a live-rotating angled nib ellipse tracking altitude, azimuth, and Pencil Pro barrel roll. Precision Eraser shows a dashed circle; Stroke Eraser subtly highlights the hovered target stroke. |
| Pencil Pro squeeze | Native haptic click plus a palette beside the nib with five tools, three quick colors for the active tool, and Undo. The 44 pt targets wrap into two rows in narrow windows. Dismisses immediately when ink touches glass or on a second squeeze. |
| Double-tap (Pencil 2 and Pro) | Honors system `UIPencilInteraction.preferredTapAction` (default toggles active tool and Eraser) with an icon swap and subtle haptic. |
| Barrel roll (Pencil Pro) | Rotates the Fountain Pen nib and the Highlighter hover cursor. The drawn marker stays perpendicular to travel to keep its width through turns. |
| Scribble-to-Erase | Rapid back-and-forth scribble over existing ink highlights intersected strokes in a muted terracotta wash (`#D97757` at 35%). Once the highlight appears, keep moving the nib to add each stroke it crosses. Pauses preserve the selection until lift or cancellation. On lift, strokes dissolve over `140ms` ease-out with a soft haptic tap and commit as one atomic Undo step. The scribble stroke never enters history. Toggleable in the overflow menu. |
| Hold-to-Snap shapes | Holding the nib still for `350ms` at stroke end morphs lines, arrows, circles, ellipses, rectangles, and triangles into clean geometry with a light haptic tick. Keep dragging before lift to scale or rotate. |
| Touch gestures | 1-finger pan scrolls the page when Pencil is paired. 1-finger double-tap fits the page to the viewport, or zooms in when the page already fits. 2-finger pinch zooms from `50%` to `500%` with a magnetic detent and soft haptic at `100%` fit-width. 2-finger tap triggers Undo. 3-finger tap triggers Redo (shows a subtle whisper toast only when the top pill is hidden). |

### Rules

- Keep the pen dock to one row or column. Never add a second toolbar tier.
- Anchor every popover to its trigger control and dismiss the Pencil Pro squeeze palette on the first ink contact.
- Never block ink input under auto-faded floating pills.

## Motion

Taps use an interruptible ease-out curve with control points (0.23, 1) and (0.32, 1). Direct manipulation follows the finger until release.

| Transition | Perceptual Spring / Curve | Notes |
| --- | --- | --- |
| Popover open | 200 ms ease-out | Scales from 0.975 around the trigger. Content changes at the same trigger crossfade over 110 ms. |
| Popover dismiss | 140 ms ease-out | Canvas input stays available throughout. |
| Active tool, swatch, segment, sidebar pill | `.spring(duration: 0.18, bounce: 0.0)` | Liquid `matchedGeometryEffect` slide |
| Button press down / release | 100 ms / 160 ms ease-out | Buttons scale to 0.97 by default. Menu and library rows tint in place. |
| Portrait sidebar interactive drawer | `.spring(duration: 0.28, bounce: 0.0)` | 1:1 finger tracking + `rubberband` + `d = 0.998` projection |
| Pencil Pro squeeze palette | `.spring(duration: 0.20, bounce: 0.06)` | 52 pt pill beside the nib, wrapping to two rows in narrow windows |
| Hold-to-Snap shape morph | `.spring(duration: 0.20, bounce: 0.0)` | Paired with light haptic tick |
| Pen dock edge flick and snap | `.spring(duration: 0.22, bounce: 0.0)` | Preserves drag velocity with `d = 0.998` projection |
| Scribble-to-Erase dissolve | `140ms` ease-out opacity fade | Runs on pen lift |

### Accessibility overrides

- **Reduce Motion**: Replace springs, positional travel, and `matchedGeometryEffect` slides with `110–160ms` `.easeOut` opacity cross-fades.
- **Reduce Transparency**: Replace 96% `surface.pill` fills with 100% opaque `surface.sidebar` and `border.hairline`.
- **Increase Contrast**: Boost `border.hairline` contrast (`1.5pt`) and ensure active rings remain visible without relying solely on fill tint.

### Rules

- Make every animation interruptible mid-flight and animate every popover from its trigger origin.
- Honor Reduce Motion and Reduce Transparency on every animated surface and translucent pill.
