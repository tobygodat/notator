# Design system: Notator

## Overview

Notator adapts Anthropic's warm literary parchment and olive-charcoal visual language to native iPadOS. Chrome stays quiet and tactile: warm neutrals, 1px hairline rings, editorial serif titles paired with clean sans-serif controls, translucent floating pills, and critically damped Apple Fluid springs.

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
| `surface.pill` | `#FFFFFF` at 84% + `.ultraThinMaterial` | `#2B2A27` at 86% + `.ultraThinMaterial` | Floating top pills and pen dock |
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
- Never stack translucent blur on top of blur. Floating pills use `.ultraThinMaterial` tinted with `surface.pill`, while popovers use solid `surface.popover`.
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
| Active note title (top pill) | New York | `.callout` (16pt) Medium | Single line, tail truncation; tap to rename inline |
| Card title (library) | New York | `.subheadline` (15pt) Medium | Max 1 line |
| Sidebar section and folder | SF Pro | `.subheadline` (15pt) Medium | 44pt minimum row height |
| Controls and popover labels | SF Pro | `.footnote` (13pt) Medium | SF Symbols `.medium` weight baseline-aligned |
| Page counter and metadata | SF Pro | `.caption` (12pt) Regular + `.monospacedDigit()` | `ink.secondary` |

### Rules

- Never hard-code fixed pixel text sizes in chrome. Bind every label to a Dynamic Type text style with an 11pt absolute floor and 17pt body baseline.
- Tighten tracking to `-0.015em` on large serif headers and keep body tracking at `0`.
- Apply `.monospacedDigit()` to every numeric indicator that can change live so pills never jitter horizontally.

## Layout

### Canvas viewport

The paper canvas runs edge-to-edge across the full viewport with safe-area bleed. Floating pills sit `12pt` inside safe-area insets. Every interactive control preserves a `44x44 pt` minimum touch target.

### Notebook library and collapsible sidebar

The workspace uses a native `NavigationSplitView` (`280pt` sidebar width in landscape) that adapts to a swipeable overlay drawer with `scrim.modal` in portrait. A left-edge swipe opens the sidebar from any note.

- **Sidebar header row**: `Notator` wordmark on the left and a circular terracotta `+` New Note button (`36pt` visible fill in `#D97757`, `44x44 pt` tap target) on the right. Long-pressing `+` opens a quick paper and template menu.
- **Search bar**: Compact rounded pill (`Search notes`, `surface.control`, `1px` hairline).
- **Core views**: `All Notes`, `Pinned`, and `Recent` with right-aligned tabular counts in `ink.secondary`.
- **Folders**: Indented rows with the `folder` SF Symbol, folder name, and tabular count. Only the section header carries a `+` button.
- **Tags**: Horizontal-wrapping pills (`surface.control`, `#tag` in `13pt` SF Pro; selected state uses `accent.subtle` fill and `accent.text`).
- **Library canvas**: Grid or List toggle in the top-right pill.
  - **Grid (default)**: 3 to 4 columns in landscape, 2 to 3 columns in portrait, `16pt` gutter. Each card renders a live vector page-1 thumbnail inside a `12pt` radius with a `1px border.hairline` matching the note's paper finish, followed by at most 2 lines: Note Title (1 line) and metadata (`4 pages · 2h ago`).
  - **List**: Single calm row with a `36x46 pt` page preview, title, and trailing page count and date.
  - **Context actions**: Native long-press menu with Rename, Pin, Move, Tag, Duplicate, Export PDF, and Delete (with destructive confirmation).

### Rules

- Keep floating chrome `12pt` inside safe-area insets and preserve `44x44 pt` touch targets on every button.
- Cap library grid card captions at 2 lines total (1 line title, 1 line metadata).
- Verify layout behavior in Light and Dark appearances across Full Screen, Split View, Slide Over, and Stage Manager.

## Components

### Floating top pill row

Height `44pt`, split into Left and Right translucent capsules (`surface.pill` + `1px border.hairline`):

- **Left capsule**: Sidebar toggle (`sidebar.left`) and active note title (tap to rename inline without a modal alert).
- **Right capsule**: `Undo`, `Redo`, hairline divider, page counter (`3 / 12`), hairline divider, and overflow button (`•••`).
  - Tapping `3 / 12` opens the compact Page popover: horizontal page thumbnail strip with `+` Add Page, 4-swatch Paper Finish selector, and Template picker.
  - Tapping `•••` opens a native SwiftUI `Menu`: Export PDF, Handwriting Smoothing, Scribble-to-Erase toggle, Draw with Finger toggle, Focus Mode, and Page Info.
- **Narrow adaptation (Portrait, Split View, Slide Over)**: Keep the Left capsule title at least `140pt` wide. Collapse Redo into a long-press on Undo and move the page counter into the overflow pill when horizontal space is tight.

### Floating pen dock

Height `52pt`, corner radius `26pt`, anchored bottom-center by default. Dragging the end margin snaps the dock to the Bottom, Left, Right, or Top edge (supporting left-handed writers) using Apple exponential momentum projection (`d = 0.998`).

Single horizontal row (vertical when snapped to Left or Right):

1. **Tools (5 icons)**: `Pen`, `Pencil`, `Highlighter`, `Eraser`, `Lasso`. The active tool sits inside an `accent.subtle` capsule with an `accent.primary` icon tint.
2. **Hairline divider**: `1px` vertical hairline, `20pt` tall (`border.subtle`).
3. **3 quick color dots**: `22pt` circular fill inside a `38` to `44pt` hit area. The active dot shows a `2pt` `accent.primary` outer ring separated by a `2pt` gap.
4. **3 quick stroke-size dots**: Scaled `4pt`, `7pt`, and `11pt` circles representing user presets (defaults: `0.4mm`, `0.8mm`, `1.5mm`).

**Tap-active-for-popover pattern**:

- Tapping an inactive tool, color dot, or size dot selects it on pointer-down with zero delay.
- Tapping an already-active control opens a compact solid `surface.popover` anchored to that control:
  - **Pen popover**: Segmented tip (`Ballpoint`, `Fountain`, `Fineliner`), Smoothing slider (`0%` to `100%`, default `30%`), Pressure Dynamics slider (`0%` to `100%`), and Clean Ink toggle.
  - **Pencil popover**: Tilt-to-Shade toggle and Texture softness slider.
  - **Highlighter popover**: Straight-Line Snap toggle (default on) and Opacity slider.
  - **Eraser popover**: `Stroke` or `Precision` segmented control, Auto-Deselect toggle, and Highlighter Only toggle.
  - **Color dot popover**: 4x2 adaptive ink swatch grid and native `ColorPicker` button.
  - **Size dot popover**: Continuous `0.2mm` to `6.0mm` slider with a live rendered curve preview.

**Distraction-free auto-fade**: When the nib writes within `24pt` of floating chrome or during strokes lasting longer than `1.2s`, pills fade to `0.22` opacity (or hide completely in Focus Mode) and stop intercepting touch input. A single finger tap on empty canvas or tapping any screen edge restores chrome.

### Apple Pencil and Pencil Pro gestures

| Capability | Behavior and feedback |
| --- | --- |
| 240Hz ink drawing | Zero-lag stroke under nib (`coalescedTouches` plus ephemeral `predictedTouches`). Palm is rejected unconditionally when Apple Pencil is active. |
| Hover preview (up to 12mm) | 120Hz hairline cursor showing exact stroke diameter and ink hue. Fountain Pen, chisel Highlighter, and tilted Pencil render a live-rotating angled nib ellipse tracking altitude, azimuth, and Pencil Pro barrel roll. Precision Eraser shows a dashed circle; Stroke Eraser subtly highlights the hovered target stroke. |
| Pencil Pro squeeze | Native haptic click plus a compact floating radial or pill palette anchored next to the nib (5 tools, 3 quick colors, Undo). Dismisses immediately when ink touches glass or on a second squeeze. |
| Double-tap (Pencil 2 and Pro) | Honors system `UIPencilInteraction.preferredTapAction` (default toggles active tool and Eraser) with an icon swap and subtle haptic. |
| Barrel roll (Pencil Pro) | Continuously rotates Fountain Pen nib angle and Highlighter chisel orientation with zero latency. |
| Scribble-to-Erase | Rapid back-and-forth scribble over existing ink highlights intersected strokes in a muted terracotta wash (`#D97757` at 35%). On lift, strokes dissolve over `140ms` ease-out with a soft haptic tap and commit as one atomic Undo step. The scribble stroke never enters history. Toggleable in the overflow menu. |
| Hold-to-Snap shapes | Holding the nib still for `350ms` at stroke end morphs lines, arrows, circles, ellipses, rectangles, and triangles into clean geometry with a light haptic tick. Keep dragging before lift to scale or rotate. |
| Touch gestures | 1-finger pan scrolls the page when Pencil is paired. 2-finger pinch zooms from `50%` to `500%` with a magnetic detent and soft haptic at `100%` fit-width. 2-finger tap triggers Undo. 3-finger tap triggers Redo (shows a subtle whisper toast only when the top pill is hidden). |

### Rules

- Keep the pen dock to one row or column. Never add a second toolbar tier.
- Anchor every popover to its trigger control and dismiss the Pencil Pro squeeze palette on the first ink contact.
- Never block ink input under auto-faded floating pills.

## Motion

All chrome motion follows Apple Fluid Interfaces springs and remains 100% interruptible mid-flight:

| Transition | Spring parameters | Notes |
| --- | --- | --- |
| Popovers, sidebar open/close, chrome restore | Critically damped (`damping: 1.0, response: 0.30`) | Popovers scale and fade from trigger `anchor` |
| Active tool or swatch selection | Critically damped (`damping: 1.0, response: 0.18`) | Immediate tactile feedback |
| Pencil Pro squeeze palette | `damping: 0.9, response: 0.24` | Anchored beside nib |
| Hold-to-Snap shape morph | Critically damped (`damping: 1.0, response: 0.22`) | Paired with light haptic tick |
| Pen dock edge flick and snap | Under-damped (`damping: 0.82, response: 0.35`) | Preserves drag velocity with `d = 0.998` projection |
| Scribble-to-Erase dissolve | `140ms` ease-out opacity fade | Runs on pen lift |
| Auto-fade restore | Critically damped (`180ms` response) | Restores from `0.22` to `1.0` |

### Accessibility overrides

- **Reduce Motion**: Replace springs and drawer slides with `180ms` opacity cross-fades and disable shape morph bounce.
- **Reduce Transparency**: Replace `.ultraThinMaterial` pill fills with solid `surface.sidebar` and `border.hairline`.
- **Increase Contrast**: Boost `border.hairline` contrast and ensure active rings remain visible without relying solely on fill tint.

### Rules

- Make every animation interruptible mid-flight and animate every popover from its trigger origin.
- Honor Reduce Motion and Reduce Transparency on every animated surface and translucent pill.
