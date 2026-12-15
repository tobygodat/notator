# Pen preview replay

Run `ios/Tests/PenTipReplay/run.sh` on macOS or Linux with Swift 6. Linux uses Swift SIMD vector arithmetic for the four Apple SIMD helpers. The executable compiles the production Swift scheduling window, counters, forecast and ribbon writer with the app's seeded handwriting generator. It checks resource and layer miss counters, skipped and missing presentation accounting, pressure drops, stale data, stops, reversals, recovery, zoom and unchanged measured geometry. No app launch or device is required.

Each synthetic stroke uses 240 Hz samples in pairs. Starting with the second move, the forecast sees only the delivered prefix. Scoring compares the latest real position and the extension endpoint to the interpolated future position, clamped at lift. The input age is fixed at 7.184 ms. The default analysis horizon of 16.385 ms comes from the previous .36 handwriting median. The script also checks 8.33 ms, 25.14 ms and 3× zoom. A turn means the future displacement and last incoming step have cosine below 0.8. Worse means error increased by more than 0.01 screen points.

At 1× with the 16.385 ms horizon, seed 618619 generated 22 strokes with 3,794 samples. The table gives screen point errors at p50 and p95.

| Slice | Attempts | Measured endpoint | With extension | Worse |
| --- | ---: | ---: | ---: | ---: |
| All | 1,849 | 3.684 / 8.121 | 1.704 / 7.348 | 52 |
| Turns | 151 | 3.461 / 7.633 | 3.999 / 7.633 | 50 |
| Near lift | 36 | 0.502 / 1.355 | 0.502 / 1.355 | 0 |
| Second seed 937571, all | 1,852 | 3.686 / 8.081 | 1.813 / 7.312 | 63 |

The extension follows smooth arcs, shortens after abrupt turns and tapers when the distance since the last reversal approaches that of the preceding pass. Reach is capped at 4.5 screen points. A sudden future turn can still overshoot. The replay does not model drawable availability, layer clipping, hidden frames, competing canvas ink or optical scanout.

## Candidate comparison

The two branches started at the same commit and local iOS source snapshot. Astra scored 3/5 on physical scheduling opportunity, 3/5 on tracking, 4/5 on input and rendering safety, and 4/5 on maintainability and tests. Neon scored 4/5, 3/5, 2/5 and 3/5 respectively. Build .37 kept Astra’s isolated Metal commands and single coalescing query. It adopted Neon’s scene scheduling and curved prediction. Moving a visible layer with old content, speculative first contact before UIKit routes the touch, and changing the ordinary canvas predictor were excluded.

The last replay check uses six additional seeds and 11,230 movements, two physical samples per frame, no OS prediction, and a fixed target four samples ahead (16.667 ms). It includes cold moves and clamps at lift. A reversal here means a negative dot product between the incoming two-sample step and the next four-sample displacement, excluding strokes ending in that interval. The comparison used the same held-out samples for each candidate. The script reproduces the final row using the current touch before coalescing. The candidate columns use the median and p95 rounded to two decimals.

| Preview | Median error (pt) | p95 (pt) | Worse than raw by over 1 pt |
| --- | ---: | ---: | ---: |
| Latest physical position | 3.68 | 8.16 | 0 |
| Astra | 1.83 | 6.93 | 315 |
| Neon | 1.06 | 5.97 | 398 |
| Combined, coalescing first | 1.68 | 7.39 | 154 |
| Early release | 1.79 | 7.49 | 174 |

On 514 reversal frames, median error increased from 3.93 to 4.95 points with early release. These distances say nothing about whether the app meets a physical display deadline.

## Device validation

For an authorized iPad run, use Pen on the main canvas and UIUpdateLink. The Xcode project enables `NOTATOR_PEN_PREVIEW`. Add `NOTATOR_LOCAL_ONLY` only for a private build without iCloud entitlements. Record loops and natural writing separately. Compare Reduce Latency off and on. Check `pipeline.previewDispatch` for resource misses, hidden or recentered layers and preview presentation timing. The main canvas still handles every stroke. Compare the unchanged physical series with .36, including first contact, p95, skipped and missing frames and the strict hit count divided by all continuous attempts. Reject truncated runs.
On iPad14,5, the .37 handwriting run measured 23.391 ms median and 25.122 ms p95, with 558/1,418 continuous attempts below 16.67 ms and zero below 8.33 ms. The .36 repeat measured 16.385 ms median and 25.137 ms p95, with 698/1,214 attempts below 16.67 ms. The .37 preview submitted 1,021 times. Zero scheduled callbacks were observed before arrival and zero coalesced samples were fresher. No low latency phases ran in 2,291 updates. These are observations from separate runs, with different stroke trajectories.

On 867 presented previews with a bracketing pair of real contacts, median endpoint error fell from 3.30 to 1.70 points. Build .38 keeps the forecast and returns to .36’s view-bound, same-update preparation. The comparison tests the scheduling changes as a group. It cannot establish which individual change caused the regression.


## Preview timeout

On the same iPad, .38 measured 24.487 ms median and 25.228 ms p95. Only 5 of 940 total frames had a confirmed preview and only 4 previews presented. None of the 932 continuous attempts met either threshold. This run did not time individual expired waits.

The .38 watchdog expired 4 ms after preparation started. In an earlier .26 hardware trace, the median interval from the first update timestamp to view delivery was 5.643 ms. Applying the two timeout checks to the same 1,422 intervals allowed 7 through at 4 ms and all 1,422 at 12 ms. This is a proxy since the newer preview reads events before view delivery. It does not establish a physical latency for .39.

Build .39 uses a 12 ms watchdog and records `pipeline.previewArrivals` during the usual recording. Compare `releasedFrom4To12Ms` with `from4To12Ms` to check how often the wider window released a draw. Check `previewDispatch.presented`, `continuousUnder8_33Ms` and the full continuous attempt count separately.

The .39 iPad recording confirmed 639 of 659 measured arrivals were in the 4–12 ms window. Of those, 623 released a preview draw. There were zero expired arrivals. Across all timestamps, the preview presented on 563 of 604 confirmed submissions. It beat the canvas on 354 paired frames. In the 511 matched spatial comparisons, median error fell from 3.39 to 2.07 screen points.

The .39 continuous median remained 23.927 ms, with p95 25.422 ms. Of 854 attempts, 290 were under 16.67 ms and none under 8.33 ms. There were 141 preparation misses for a drawable or command. Even recovering all 141 as distinct fast presentations would only bring the hit rate below 16.67 ms to 50.5% with the same denominator and other results held fixed. The timeout accounts for preview availability, not the full gap to .36. Keep .36 as the physical reference.


## Build 2612.14.40 verification

On the main canvas, select Pen. Enable **Reduce Latency** under **More Options → Writing & Pencil** and **Low-Latency Input (A/B)** under **More Options → Diagnostics**. Choose **Record Pencil Latency** in Diagnostics. Write normally for 15 seconds and tap **Finish**.

The physical .40 recording lasted 19.60 seconds with no truncation. Of 1,343 continuous attempts, 1,263 presented. Median latency was 23.989 ms and p95 was 25.416 ms. 398 attempts were below 16.67 ms and none below 8.33 ms. Of 273 retries, 76 prepared and 46 submitted and presented. None of the 46 met either threshold. On 818 spatial comparisons, median error fell from 2.46 to 1.45 screen points. This build also included the TOB-625 interaction changes, so separate runs cannot isolate the retry.

The release removes the retry and restores .36’s early event ordering, drawable prefetch across strokes and UIUpdateLink request checks. It retains per-slot synchronization, prediction and physical confirmation. The release has no physical measurement yet. Check the report build, timestamp, hardware support and truncation before comparing. Divide strict threshold counts by all continuous attempts. Keep prediction error separate.
