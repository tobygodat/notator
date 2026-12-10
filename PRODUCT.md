# Product

## Users

People who take handwritten notes on an iPad with an Apple Pencil every day: students, engineers, researchers, and thinkers who spend hours writing, sketching diagrams, and organizing multi-page notebooks. They care about how the pen responds on glass, how long their iPad battery lasts, and how fast a notebook opens.

## Purpose

Give iPad Apple Pencil writers a calm, instant digital notebook. Opening a note takes milliseconds, writing tracks the nib at 240Hz input and 120Hz display refresh, and the app stays quiet in RAM and battery while the user thinks.

## Positioning

Notator sits between GoodNotes and Noteful:

- **Versus GoodNotes**: GoodNotes delivers responsive ink and helpful gestures such as Scribble-to-Erase and Hold-to-Snap, but adds heavy memory usage, background AI and OCR daemons, busy multi-row toolbars, and noticeable battery drain. Notator matches the handwriting feel and gesture ergonomics while removing background bloat and keeping total memory under 80 MB.
- **Versus Noteful**: Noteful proves an iPad handwriting app can stay light on RAM, battery, and UI clutter. Notator targets the same resource discipline while adding a custom Metal ink engine with live handwriting smoothing, Pencil Pro barrel roll and squeeze controls, zero-ML Scribble-to-Erase, and warm editorial typography.
- **Versus Apple Notes and Freeform**: System apps lock writers into PencilKit, which prevents custom brush physics, custom smoothing curves, and live canvas-wide Scribble-to-Erase. Notator owns its ink pipeline so every tool feels tuned for long-form handwriting.

## Principles

- **Operate mode first.** The paper owns the screen. Chrome stays out of the way and fades when the nib approaches it.
- **Sparse UI invariant.** Every writing control lives on one floating top pill row or one floating pen dock. Never place explainer lines under headers, onboarding banners, or stacked toolbars on the canvas. Put secondary settings behind a single tap on the active tool or a long press.
- **Zero idle tax.** When the user pauses to read or think, GPU and CPU work drop to zero. No background OCR, cloud sync polling, or telemetry runs without explicit user action.
- **Native iPadOS citizen.** Use real iPadOS navigation, dynamic type, system gestures, haptics, Pencil interactions, and multitasking instead of custom-drawn desktop widgets.
- **Local-first durability.** Notes live in local SQLite WAL storage with compact vector encoding so 200-page notebooks open without loading the entire library into memory.
- **Predictable undo.** Multi-stroke erasures, Scribble-to-Erase dissolves, and Hold-to-Snap geometry conversions each record as a single atomic undo step.

## Accessibility

Notator maintains these baseline standards across Light and Dark appearances and all iPadOS multitasking modes (Full Screen, Split View, Slide Over, Stage Manager):

- **Touch targets**: Minimum 44x44 pt hit area on every interactive control.
- **Dynamic Type**: All UI text uses native Dynamic Type styles with an 11 pt floor and 17 pt body baseline. No hard-coded pixel text sizes in chrome.
- **Contrast**: Minimum 4.5:1 AA contrast for interactive text and labels, including terracotta link text (`accent.text`).
- **System motion and transparency settings**: Honor Reduce Motion (replace springs with opacity cross-fades), Reduce Transparency (replace translucent pills with solid backgrounds and crisp hairlines), Increase Contrast, and Differentiate Without Color (pair color states with rings or checkmarks).
- **Assistive tech**: Expose VoiceOver labels and traits on all navigation, library, toolbar, and popover controls, and respect safe-area insets on every iPad screen size.
