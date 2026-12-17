# Speaker memory: calibration of the voice-print thresholds (2026-12-16, #68)

> **2026-12-17:** since the owner's decisions of that day (spec §4.9) a new recording's prints are made
> in the recording pipeline, from the chunk files the diarizer read (the echo-cancelled copy of the mic
> when `mic_echo_cancel` is on), not from the archive. What is measured below on archives is what the
> one-off back-fill reads; the verdict and the nil calibration are unchanged, and a calibration run on
> pipeline-time prints is still owed before any threshold is set.

**Verdict: nothing is recognised yet. `SpeakerMemoryPolicy.calibration` stays nil.** On clean rows
(one person's own speech) the model separates people well and the rules give a recognise threshold
with a gap under it. Two of the spec's gates are not met, and both are about rows that are not
clean:

1. The consistency value does not tell a row of two voices from a row of one, so the rule that was
   to set its threshold has no answer.
2. Scores from the pipeline's own rows do not agree with the clean-row scores within 0.02: on this
   audio a quarter of them do.

Also, the spec's shortcut for finding a speaker's lines measured the headsets' cross-talk, not the
model, and was replaced by the corpus's own annotation. These are decisions for the owner and the
reviewer, not for the builder. The values the rules give are below, ready to pin in one line.

| Constant | Provisional | By the rules, on this data | Gate |
|---|---|---|---|
| `auto` (recognise) | 0.70 | **0.68** | met: highest impostor score 0.628 in 60,858 trials (about 1,000 pairs of people) |
| `auto_min_recordings` | 1 | **1** | met: 8.4 % of genuine probes rejected with one session, 3.2 % with two |
| `suggest` | 0.50 | **0.48** | met |
| `consistency` | 0.50 | none | **not met**: clean prints 0.708 (5th percentile), `bleed` prints 0.937 (95th); two-voice rows overlap both |
| GPU and Neural Engine agree | | cosine 1.0000 | met |
| Clean-row scores agree with the pipeline's own rows within 0.02 | | 25 % of 100 trials | **not met**: genuine 0.34 to 0.93 through the pipeline, 0.81 to 0.92 on clean rows |

Zero accepts at 0.68 in 60,858 impostor trials is not a bound of 3/60,858 = 0.005 %: the trials are
not independent. They are the same 52 people over and over, 2,254 ordered pairs (roughly 1,000 to
1,200 distinct pairs of people), each pair scored again in every condition and at every probe
length. What was observed is that none of about 1,000 pairs of people reached 0.68, which bounds the
share of pairs that would near 3/1,000 = 0.3 %, and even those pairs share their 52 people. It does
not show the rate is zero, and AMI is cleaner than a real call.

**Machine:** Apple M5 Pro, 48 GB, macOS 27.2.1. Not measured on an M1 Air.
**Model:** FluidAudio 0.18.3's offline diarizer, revision `df2625ac79a7ac6b65ad868fee6d80f320da4232`:
`FBank.mlmodelc` + `Embedding.mlmodelc` (WeSpeaker, 256 numbers per span). Recipe 1.
**Harness:** `SwiftTests/TranscriberTests/SpeakerMemoryCalibrationTests.swift`, local and env-gated:

```bash
bash scripts/fetch-speaker-calibration-fixtures.sh      # 3.3 GB of audio, 22 MB of annotations
PARLEY_SPEAKER_CALIBRATION=fixtures/speaker-calibration bash scripts/swift-test.sh SpeakerMemoryCalibration
```

About an hour the first time (it renders 152 archives and runs the pipeline on 17 recordings),
about five minutes after. It writes numbers to
`fixtures/speaker-calibration/results/`, never a vector: prints live in the test process only.

## What was measured

**Audio.** The AMI Meeting Corpus (CC BY 4.0), close-talk headset files: one person per file, with
the neighbours audible in it. 84 files, 21 meetings, 52 speakers (23 women, 29 men), three recording
sites. Every file's meeting, channel and corpus speaker id is in
`scripts/speaker-calibration-fixtures.tsv` with its SHA-256, and the suite checks each row against
the corpus's own `meetings.xml` on every run.

- Genuine set: the series ES2004, ES2011, IS1008 and TS3010, whose four people are the same in
  every meeting. Sessions a, b and c: 16 speakers, three sessions each. (The spec listed a and c;
  b was added so that two-session enrolment is measured, not assumed.)
- Impostor set: session a of ES2002, ES2005, ES2010, ES2013, IS1001, IS1004, IS1009, TS3008 and
  TS3012: 36 more speakers, one session each.

The series were chosen before any score was computed.

**Conditions.** Each meeting's headsets are paired (0 with 1, 2 with 3) as a call: one on the mic
channel, one on the system channel of the app's own archive (`AudioArchiver`, 48 kHz stereo AAC at
the default 64 kbit/s).

- `archive`: as it is. What the rename dialog reads.
- `narrow`: band-limited to 4 kHz first (down to 8 kHz and back), a stand-in for a phone-quality call.
- `bleed`: the pair's other person mixed in at −12 dB.
- `mix`: both people of a pair on one channel at full level, their lines as one row. A row that
  really is two voices, for the consistency value only.

**Prints.** Made by the production `SpeakerPrintExtractor.extract` from a built transcript and the
rendered archive. A speaker's lines are the corpus's own manual segmentation of that person
(`segments/` of `ami_public_manual_1.6.2`), less every stretch where the annotation has someone
else in the room speaking. The extractor then applies its own rules (lines of 2 s or more, 0.15 s
trimmed, the longest first, up to 60 s, pieces of 10 s at most).

After the review the extractor also leaves out every line another speaker of the same channel talks
over, where it used to take them last. The scores and the pipeline parts were run again with it and
no number here moved: these rows have no such line, and the pipeline's diarizer gives one speaker
at a time on a channel.

**Trials.** Enrol on session a (60 s). Probe with 10, 20, 40 and 60 s of session c. A one-session
speaker's probe is from session a and is only ever compared with other people's enrolments.
Genuine: the same corpus speaker id. Impostor: every probe against every other speaker's enrolment.
All nine enrol × probe condition pairs. Two-session enrolment adds session b, scored two ways: the
cosine to the mean of the two prints (what the matcher does) and the larger of the two cosines.

**How many.** 46 of the 52 speakers have the 20 s of their own speech in session a that a person
needs to be enrolled, 15 of them among the 16 genuine speakers (one has 10 s in session a); 50 give
a probe. So 2,254 impostor trials per condition pair at each probe length of 20 s or more (50 × 46,
less the 46 own pairs), not the 2,650 the spec asked for, and 15 genuine trials per cell. Pooled
over the nine pairs and the three lengths: 60,858 impostor and 405 genuine trials (one session);
19,845 and 405 (two sessions).

**The rules** were written into the harness before any score was computed (they are the spec's):

- `auto` = the highest impostor score over every condition pair and both enrolments, at probes of
  20 s or more, plus 0.05, rounded up to 0.01.
- Genuine rejections at `auto`, pooled: over 50 % with one session and not with two means
  `auto_min_recordings` = 2; over 50 % either way means no recognition at all.
- `suggest` = the lowest threshold at which a wrong person tops the list for at most 5 % of the
  probes (10 s or more) whose own speaker is not enrolled.
- `consistency` = halfway between the 5th percentile of clean prints and the 95th of `bleed` prints.

## Results

Scores are cosines between unit vectors. Per condition pair, one-session enrolment, 60 s probes
(the raw results have the other lengths; at 20 s the lowest genuine score is up to 0.05 lower):

| enrol > probe | genuine min / median (n = 15) | impostor max / 99.9th percentile (n = 2,254) |
|---|---|---|
| archive > archive | 0.810 / 0.886 | 0.503 / 0.437 |
| archive > narrow | 0.662 / 0.740 | 0.447 / 0.426 |
| archive > bleed | 0.809 / 0.882 | 0.505 / 0.432 |
| narrow > archive | 0.567 / 0.738 | 0.461 / 0.441 |
| narrow > narrow | 0.801 / 0.903 | 0.624 / 0.569 |
| narrow > bleed | 0.570 / 0.732 | 0.441 / 0.424 |
| bleed > archive | 0.806 / 0.884 | 0.496 / 0.437 |
| bleed > narrow | 0.656 / 0.740 | 0.447 / 0.421 |
| bleed > bleed | 0.809 / 0.881 | 0.502 / 0.431 |

In every one of the 36 cells (nine pairs, four lengths) the lowest genuine score is above the
highest impostor score: the equal error rate is 0 in each. Pooled, the two distributions touch:
a person enrolled on a narrow-band call and heard on a full-band one can score as low as 0.57, and
two different people both on narrow-band calls score up to 0.628.

Three things the table shows:

- **Bleed at −12 dB changes nothing** (within 0.01 everywhere).
- **A band mismatch costs about 0.15.** Someone enrolled on one kind of call and heard on the other
  loses that much. This is where the rejections at `auto` come from.
- **Two narrow-band calls look more alike**: the impostor ceiling is 0.62 there against 0.50
  elsewhere. This one cell sets `auto`.

Pooled over the nine pairs (FAR = impostors accepted, FRR = genuine rejected):

| threshold | FAR, 10 s | FRR, 10 s | FAR, ≥ 20 s | FRR, ≥ 20 s, one session | FRR, two sessions (mean) | FRR, two sessions (max) | FAR, two (mean) | FAR, two (max) |
|---|---|---|---|---|---|---|---|---|
| 0.40 | 0.7 % | 0.0 % | 0.8 % | 0.0 % | 0.0 % | 0.0 % | 1.1 % | 1.5 % |
| 0.45 | 0.3 % | 0.0 % | 0.3 % | 0.0 % | 0.0 % | 0.0 % | 0.3 % | 0.6 % |
| 0.50 | 0.1 % | 1.5 % | 0.1 % | 0.0 % | 0.0 % | 0.0 % | 0.1 % | 0.2 % |
| 0.55 | 0.0 % | 1.5 % | 0.0 % | 0.0 % | 0.0 % | 0.0 % | 0.0 % | 0.0 % |
| 0.60 | 0.0 % | 5.9 % | 0.0 % | 1.5 % | 0.0 % | 0.0 % | 0.0 % | 0.0 % |
| 0.65 | 0.0 % | 12.6 % | 0.0 % | 4.0 % | 2.0 % | 0.5 % | 0.0 % | 0.0 % |
| 0.70 | 0.0 % | 30.4 % | 0.0 % | 12.3 % | 4.7 % | 5.7 % | 0.0 % | 0.0 % |
| 0.75 | 0.0 % | 45.9 % | 0.0 % | 32.1 % | 18.8 % | 18.3 % | 0.0 % | 0.0 % |
| 0.80 | 0.0 % | 54.8 % | 0.0 % | 45.2 % | 38.0 % | 38.0 % | 0.0 % | 0.0 % |

"0.0 %" at 0.55 and 0.60 is 15 and 3 impostor trials of 60,858: the histogram has them.

| score | impostor | genuine |
|---|---|---|
| under 0.30 | 58,011 | 0 |
| 0.30 – 0.40 | 2,357 | 0 |
| 0.40 – 0.45 | 307 | 0 |
| 0.45 – 0.50 | 105 | 0 |
| 0.50 – 0.55 | 63 | 0 |
| 0.55 – 0.60 | 12 | 6 |
| 0.60 – 0.65 | 3 | 10 |
| 0.65 – 0.70 | 0 | 34 |
| 0.70 – 0.75 | 0 | 80 |
| 0.75 – 0.80 | 0 | 53 |
| 0.80 – 0.85 | 0 | 51 |
| 0.85 – 0.95 | 0 | 171 |

### The constants

- **`auto` = 0.68.** Highest impostor score at 20 s or more: 0.628 with one session, 0.559 against
  the mean of two, 0.584 against the better of two. 0.628 + 0.05 = 0.678, rounded up.
- **`auto_min_recordings` = 1.** At 0.68, 34 of 405 genuine probes are rejected with one session
  (8.4 %), 13 with the mean of two (3.2 %), 16 with the better of two (4.0 %). All 34 are in the
  four band-mismatch pairs; none in the five others. 371 of 405 (91.6 %) pass both 0.68 and the
  0.10 margin over the best other person.
- **Mean of prints, not max.** The mean rejects slightly fewer genuine probes (3.2 % against 4.0 %)
  and has the lower impostor ceiling (0.559 against 0.584). The matcher's choice stands.
- **`suggest` = 0.48.** With a probe's own speaker left out of the gallery, the best of the others
  is at or above 0.48 for 5 % of 1,764 probes (median 0.347, 95th percentile 0.476, max 0.628).
  0.4 % of genuine probes fall under it.
- **Ten-second probes** are for suggesting only, as the spec has it: they reject 12.6 % of genuine
  probes at 0.65 and 30.4 % at 0.70.

### Consistency does not find a row of two voices

The rule needs clean prints to be more consistent than `bleed` prints. They are not: the 5th
percentile of clean prints (`archive`, 20 s or more, n = 109) is 0.708, and the 95th percentile
of `bleed` prints is 0.937, the same as clean ones (median 0.88 both). A voice at −12 dB under
the speaker does not move the value.

The stronger case, a row that is two people at full level (`mix`, n = 26): consistency 0.530 to
0.938, median 0.798. Clean prints: from 0.632, median 0.882, 95th percentile 0.935. No threshold
separates them:

| threshold | two-voice rows under it (of 26) | clean prints under it (of 109) |
|---|---|---|
| 0.50 (provisional) | 0 | 0 |
| 0.708 (clean 5th percentile) | 6 | 5 |
| 0.822 (the rule's halfway) | 13 | 23 |

So the provisional 0.50 stops nothing and costs nothing, and the rule's 0.822 would refuse one clean
print in five while passing half of the merged rows. Neither is a calibrated value.

What a merged row then does, measured on the 8 two-voice rows of the genuine pairs (session a),
each learned as one person and compared with each of its two people alone in session c: all 8
pass the store's rule for learning. The print leans to whoever spoke the longer lines. Row by row,
the two people score: 0.92 and 0.06; 0.90 and 0.05; 0.88 and 0.24; 0.79 and 0.28; 0.74 and 0.44;
0.81 and 0.63; 0.82 and 0.67; 0.69 and 0.64. In no row are both at or over 0.68, and in three the
second person is within 0.05 of it, which is exactly the allowance a config override has
(`speaker_memory_auto_threshold` may go 0.05 under the calibrated value). So a merged row, once
named and saved, can come close to recognising two people under one name, and nothing measured
here refuses it.

### GPU and Neural Engine

The 60 s enrolment print of each of the 49 speakers, made on both: cosine 1.0000 for every one
(min and max). Enrolling on one and probing on the other moves a score by 0.0002 (median), 0.0011
at most, over 2,401 pairs. `diarization_compute_units` is rightly not part of a print's identity.

### The shortcut against the pipeline's own lines

Sessions a and c of the four genuine series, each meeting run through the real pipeline as two
calls of two people (ASR, diarization, the echo check, the archive): 16 recordings, with
`speaker_memory` off. A person's row is the one whose unflagged lines share the most time with
that person's annotated speech. Prints by the same extractor, `archive`, 60 s.

- **Five rows per channel** (median and max). A headset hears the whole room, so the diarizer
  finds the room on each channel, not one voice.
- 21 of the 32 rows gave a print; 8 genuine trials and 92 impostor trials have a score both ways.
- **Genuine, through the pipeline: 0.34, 0.67, 0.83, 0.86, 0.87, 0.91, 0.91, 0.93.** The same eight
  on clean rows: 0.81 to 0.92. Six of eight pass 0.68.
- **Impostor, through the pipeline: max 0.611** (median 0.129). On clean rows: max 0.438 (median
  0.082). None reached 0.68; 92 trials bound nothing (3/92 is 3 %).
- A score moved by 0.052 (median), 0.275 (95th percentile), 0.522 (max) between the two. Within
  0.02: 25 of 100.
- The pipeline rows' prints have consistency from 0.508, median 0.780 (clean rows: median 0.882).

The gate is not met. The thresholds above are thresholds for clean rows; on this audio the
pipeline's rows are not clean, and the scores show it in both directions: a genuine pair at 0.34,
an impostor pair at 0.61.

How far this carries to a real call is not known. Four people in one room on every channel is
harder than a call, where a channel is one side. It is still the only measurement here of rows the
diarizer made, and it is the one that failed. A fair test needs real calls: the same extractor on
the owner's own recordings, locally (PR C's device test asks for it).

## The first run, and why it is not the result

The spec's shortcut took a speaker's lines from `VadSpeechMap` chunks within 15 dB of the
headset's loudest decile of speech. Run that way (`PARLEY_SPEAKER_CALIBRATION_LINES=vad`, 68,850
impostor trials):

- Highest impostor score: **0.942**. `auto` by the rule: 1.00. Every genuine probe rejected (405
  of 405): by the rule, no recognition at all.
- `suggest` by the rule: 0.79.
- The 30 highest impostor scores (`archive` > `archive`, 60 s) are all pairs from one room. Pairs
  from one series: max 0.921. Pairs from different series: max 0.492.

The lines are the cause, not the model. On IS1001a the shortcut found 641 s of "speech" on the
headset of a person the corpus gives 22 segments (31 s of her own): the rest is the room. A print
made from it is partly the neighbour, so a "different person" from the same room is partly the
same voice. With the corpus's segments the same-room pairs are no higher than the others (max
0.438 against 0.503).

The lesson for the product is real: **a row that holds a second voice scores high against that
voice.** The extractor never sees a headset; it sees the diarizer's rows. How clean those are is
what the pipeline section above measures, and why its result matters more than the table's.

## What extraction costs

IS1008b as a call of two people (29.5 min), the pipeline's own transcript: 10 speaker rows, 4 with
enough speech for a print, 240 s of spans read from the stereo AAC archive.

| | GPU | Neural Engine |
|---|---|---|
| Extraction on a diarizer that has just diarized | 0.85 s, no new memory peak | 0.84 s, no new memory peak |
| Extraction on a diarizer with nothing loaded (model load included) | 1.5 s, peak 692 MB, 292 MB after | 1.7 s, peak 114 MB, 96 MB after |
| For scale: one diarization pass of one channel | 18.3 s | 16.9 s |

There is no second diarization pass: the extractor embeds the spans it chose (at most 60 s per
row) with FluidAudio's `embedSpans`, on a manager that is already loaded when there is one. The
recording is never decoded whole: each span is read alone from its channel. Process footprint
(`phys_footprint` and its lifetime peak), debug build, one run each. On an M1 Air the times were
not measured; the work is the embedding of 240 s of audio against a pass over 2 × 1,768 s.

## Limits

- 16 genuine speakers (15 usable), three sessions on one day each, one language, unscripted meeting
  speech in three quiet rooms. Rejection rates are coarse: one probe is 0.25 % of 405, and the 405
  are 15 people.
- `narrow` is a band limit, not a codec. A real call adds packet loss, noise suppression and
  automatic gain; none was measured.
- Sessions are hours apart, not weeks. A cold, another microphone or another room are not in it.
- The impostors include no relatives and no deliberately similar voices.
- Lines come from human annotation with overlaps removed: cleaner than a diarizer's rows.
- 2,254 impostor trials per condition pair, under the 2,650 asked for: six speakers say too little
  of their own in a short kickoff meeting to be enrolled.
- The impostor trials are correlated (the same pairs of people in every condition and length): the
  evidence is about 1,000 pairs of 52 people, not 60,858 independent draws.
- The choice of lines was changed after the first run's scores were seen, and one-session speakers
  were given their whole meeting instead of half of it (a probe of theirs never meets their own
  enrolment). The rules and the series were not changed. Both runs are above.

## What to do with this

1. **Decide the two open gates.** Consistency is not a two-voice detector: either keep 0.50 as a
   floor that does no harm and rely on the user seeing every recognised name before Save, or ask
   for another detector. And the pipeline's rows were not clean here: either accept the clean-row
   thresholds with `on_save` as the safety net, or first run the extractor on real calls.
2. **If both are accepted, pin** in `SpeakerMemoryPolicy`:
   `calibration = SpeakerMemoryCalibration(auto: 0.68, suggest: 0.48, consistency: 0.50, autoMinRecordings: 1, report: "docs/benchmarks/2026-12-speaker-memory-calibration.md")`,
   and change the test that pins nil.
3. **Run it again** when the diarizer's revision or the recipe changes (either voids every print),
   and before FluidAudio 0.18.7 ships if it changes `Repo.diarizer.revision`.
4. **Count real outcomes.** `on_save` means every recognised name is seen before it is written;
   the transcript's `outcome` field (PR C) is what will say how often 0.68 is wrong on real calls.
