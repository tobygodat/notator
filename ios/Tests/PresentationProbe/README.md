# Can the tip reach the preceding refresh?

This standalone iPad app tests a necessary timing condition for the next Notator renderer experiment. It has a separate bundle ID, links no Notator code, opens no notebooks and accepts no Pencil input. The result measures a synthetic GPU dependency. A success warrants a real Pen trial. It cannot establish Pencil latency.

## Why this test

The private .36 handwriting run on iPad14,5 measured a 16.385 ms median from the newest real sample to Metal presentation. Median sample age at app delivery was 7.184 ms. The 95th percentile was already 9.003 ms there. A strict 8.33 ms target for 95% of frames would require earlier or fresher delivery even with instantaneous rendering.

Moving every valid frame exactly one measured period earlier would put the median at 8.047 ms and p95 around 16.80 ms. This is arithmetic only. Even under that model, at least 608 of 1,214 attempts must beat 8.33 ms for a majority. Only 698 were below 16.67 ms, so at least 87% of that group would need to advance a refresh if all other frames stayed unchanged.

The separate loop run had 1,162 preview releases. Arrival to release took 5.21 µs at the median. Subtracting one period from the UI completion deadline leaves 0.561 / 0.724 / 0.819 ms at p05 / p50 / p95 after release. The deadline is a scheduling hint. Its relationship to a real presentation must be tested. In the earlier .26 small-layer diagnostic, none of 877 presented post-gesture releases in modes 0–3 landed a refresh early. The old diagnostic used a different commit schedule. The loop CSV lacks touch and presentation times, so it cannot reconstruct per-frame latency.

Reproduce the calculations with `python3 analyze.py --archive PATH --bound26 PATH/bound26.csv`. The archive contains `pencil36.json`, `timing36.csv` and `pencil36b.json`. The .26 argument is optional.

## Run in isolation

Copy this directory to a temporary build directory and run `xcodegen generate` there. The PresentationProbe scheme hosts a Simulator smoke test. It runs 44 trials and requires every command to release and complete without reporting a hardware presentation. An unsigned compile uses `xcodebuild -scheme PresentationProbe -configuration Release -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build`.

For an approved hardware run, sign the separate target and run in Release, full screen, on a 120 Hz iPad. Keep the window size fixed. The app runs 1,760 trials automatically, about 45 seconds at 120 Hz. It drains callbacks for 500 ms and writes a unique JSON file in its own Documents directory. Backgrounding ends the run early. Check the trial count, dimensions, cadence and missing callbacks before interpreting any result. Repeat after a cooldown to detect thermal effects or order bias.

Run `python3 analyze.py --probe PATH/TO/probe-….json`. Each block randomizes the requested signal lead from 0.4 to 12 ms. The scissored ink pass consumes a new horizontal position from shared memory only after the signal. Each trial gets an independent event. Spacing the trials three callbacks apart reduces queue contention. This is deliberately easier than sustained handwriting.

| Block | Surface | Work scheduled before the signal |
| --- | --- | --- |
| clear | Opaque full screen | No background pass. Clear and draw together after release. |
| opaque | Opaque full screen | Clear and store the page, then load it and draw the tip after release. |
| overlap | Same as opaque with a translucent bar | Same page and tip passes. |
| tip | Small transparent layer | Clear and draw the tip together, similar to the .36 layer. |

The target edge is projected two intervals from CADisplayLink.timestamp. Use actual signal times to bin trials. A hit requires ordered command, signal, GPU completion and presentation times, a 120 Hz interval, release before the target, and presentation within 0.35 ms of it. The tolerance is for identifying a refresh. It never changes the 8.33 ms Pencil threshold. The script also reports elapsed signal-to-presentation time directly, independently of the projection. Inspect phase residuals first. Large or systematic offsets, poor 10–12 ms controls, or too few samples near 0.56–0.82 ms make a negative result inconclusive.

## Decide before rewriting the renderer

- If the tip control already wins, try committing the existing preview a refresh earlier with a bounded wait and a fresh per-flight event. Avoid a full-screen rewrite.
- If the opaque page wins repeatedly near 0.72 ms and the tip loses, test one presentation surface in Notator. Render the paper, tiles and existing stroke to that drawable before delivery. Store it, wait, reload and draw only the new tip in a small scissor. Avoid a full-frame copy after delivery. Invalidate on camera, page or style changes. Require a real repeat at full cadence before drawing conclusions about composition.
- If only clear wins, measure the extra load/store cost. If all modes miss despite good controls, prioritize sample freshness and actually delivered UIKit phases. A missed synthetic window does not establish a universal iPadOS limit.
- For the final check, record loops and natural handwriting separately. Count strict sub-8.33 ms hits over all continuous attempts, retain skipped and missing frames, reject truncated runs, and report p95 and first contact. Preserve the original sample timestamps even when testing predicted tips. Evaluate prediction with spatial error at turns and stops, separately from physical latency.

## Physical result on December 14, 2026

Two runs on iPad14,5 completed 1,760 trials each. The first used a dispatch timer and produced only three releases in the target window. The repeat used a dedicated worker with a timed sleep and a bounded final poll. All 1,760 intervals in the repeat were at 120 Hz. The table uses actual release times 0.56–0.82 ms before the projected refresh. Controls requested 10 or 12 ms of lead.

| Surface | Presented on target | GPU finished by target among valid presentations | Median release to display | Control hits |
| --- | ---: | ---: | ---: | ---: |
| Clear | 0/34 | 10/33 | 9.078 ms | 75/80 |
| Opaque page | 0/28 | 28/28 | 9.082 ms | 80/80 |
| Page with overlay | 0/32 | 32/32 | 9.078 ms | 80/80 |
| Transparent tip | 0/26 | 26/26 | 9.080 ms | 79/80 |

One clear trial in this window was skipped. Across the repeat there were eight skipped presentations, zero missing callbacks and zero releases presented within 0.82 ms. The opaque page finished GPU work in a median 0.464 ms in the critical window, yet its presentation still took about one more refresh. The single-surface design showed no advantage here. Prioritize input delivery and presentation scheduling before a renderer rewrite. This isolated CADisplayLink experiment used synthetic positions and measures Metal presentation. It does not establish a platform latency floor or a new physical Pencil measurement.
