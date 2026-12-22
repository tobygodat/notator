# Design rules: Notator

Colors, type, sizes and springs live in `ios/Sources/NotatorApp/Theme/NotatorTokens.swift`. This file holds the rules the code can't explain. `PRODUCT.md` has the principles and accessibility baseline.

## Chrome

- The paper owns the screen. Keep writing chrome on one floating top pill row and one floating pen dock. Never add a second toolbar tier.
- Never place explainer subtitles under headers or promotional banners anywhere in the app.
- Never put live Gaussian blur (`.ultraThinMaterial`) over the 120Hz Metal canvas. Pills are 96% opaque with a hairline border. Popovers are solid.
- Show depth with hairline borders and soft elevation, not heavy shadows.
- Never block ink under chrome that has faded. Pencil touches near the left edge go to the canvas, not the sidebar drawer.
- Pencil contact dismisses any open popover or squeeze palette and still draws. Never add a backdrop that swallows the first stroke.
- Tapping an inactive tool selects it on pointer-down. Tapping the active one opens its popover, anchored to that control.

## Color

- Use warm yellow-brown neutrals on every chrome surface. Never use cool blue-gray or pure `#000000`.
- Use the accent family only for primary actions, active states and sliders. Use `accentText` for small text, because the primary accent misses 4.5:1.
- Paper finish is independent of the app's Light or Dark appearance. Ink swatches adapt when drawn on dark paper.
- Overlapping highlighter strokes never self-darken.
- Pair color states with rings or checkmarks for Differentiate Without Color and Increase Contrast.

## Type

- New York is for the wordmark, screen titles and note titles. SF Pro is for controls, menus and metadata.
- Bind every label to a Dynamic Type style. The floor is 11pt and body is 17pt.
- Use `.monospacedDigit()` on any number that changes live, so pills never jitter.

## Library

- Cap grid card captions at two lines: title, then metadata.
- Check layouts in Light and Dark across Full Screen, Split View, Slide Over and Stage Manager.

## Pencil and touch

- Reject the palm whenever Apple Pencil is active.
- Double-tap follows the system `preferredTapAction`.
- Barrel roll turns the Fountain nib. The drawn highlighter stays perpendicular to travel, so it keeps its width through turns.
- A Scribble-to-Erase gesture never enters history. Its erasures commit on lift as one undo step.

## Motion

- Every animation can be interrupted mid-flight. Popovers grow from their trigger, and exits are faster than entries.
- Reduce Motion replaces springs and travel with short cross-fades.
- Reduce Transparency makes pills fully opaque.
