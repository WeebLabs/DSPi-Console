# Room Correction: measurement modes

Status: agreed design

Last updated: 2026-12-29

Authoritative detail for what a measurement session drives, what it bypasses,
and what it leaves alone. Section 4.3 of `automated_room_correction_spec.md`
summarizes this and points here; if the two disagree, this file is correct.

## 1. The constraint everything follows from

**Host playback can only drive inputs.** The DSPi presents itself to CoreAudio
as an output device whose channels are the DSPi's USB *inputs*. A sweep always
enters at an input and emerges wherever the matrix, crossovers and bass
management send it. There is no way to inject at an output.

An earlier draft fixed measurement to physical outputs with a separately chosen
destination. That was wrong twice: it treated an input feeding several outputs
as a disqualifier, which refused the entire bass-managed surround case, and it
could not be built as written, since a nine-output device cannot be addressed
through an eight-channel playback path.

## 2. Two modes, one decision

What is measured and where the filters go are a single choice. They cannot be
picked independently.

### Input mode: measuring a system

Drive one input channel. Measure the complete acoustic result of that program
channel, across however many drivers reproduce it. Correct that input's PEQ
bank.

This is the right mode for a multi-way speaker with a DSPi output per driver,
and for correcting a bass-managed channel as one system. Bass management splits front left into a high-passed L speaker and a
low-passed subwoofer; driving input L and measuring both together is exactly
the response that channel's correction should be built from. Fan-out is the
point, not an obstacle.

An input is measurable whenever it reaches something audible.

### Output mode: measuring one speaker

Force a known path from one input to one target output, and measure that
speaker alone. Correct that output's PEQ bank.

This is the suggested mode whenever each output feeds one complete speaker or
subwoofer, surround layouts included, because levels and the crossover can then
be set from what each one can do alone. It also suits systems where outputs feed
different things: speakers on one pair and headphones on another, where an input-side
correction would leak across both.

A multi-way speaker cannot be meaningfully corrected in this mode, because it
measures individual drivers rather than their summed acoustic result. That is a
property of the mode, not a defect.

## 3. What each mode touches

| | Input mode | Output mode |
|---|---|---|
| Input PEQ of the driven channel | bypassed | bypassed |
| Other input PEQ banks | untouched | untouched |
| Matrix routing | untouched | forced: one input to one output |
| Matrix gain and invert | untouched | forced to unity, non-inverted |
| Output PEQ of the measured channel | **untouched** | bypassed |
| Crossovers | untouched | off while measuring, see section 5 |
| Output trim and delay | untouched | untouched |
| Loudness, leveller, psybass, crossfeed, upmixer | disabled | disabled |

### Why output PEQ is treated differently in the two modes

In input mode the output PEQ must stay active. The correction lands on the
input, and the output PEQ is still there when the user listens, so a
measurement taken without it would produce a correction wrong by exactly
whatever that output PEQ does.

In output mode the output PEQ is bypassed, because the correction *replaces*
that bank. What was measured without is precisely what is being substituted
for, so the two are consistent.

### Why crossovers come off in output mode

An earlier version of this document kept them on, because a crossover is
restored after the session and a response measured without it is not what the
speaker will play. That objection no longer holds: the crossover is a known
filter, so its effect is added exactly afterwards, both when choosing the range
to correct and when verifying.

Measuring without it shows what each speaker can really do, which is what a
crossover frequency has to be chosen from, and lets a subwoofer be matched to
the speakers where both play.

The safety argument stands. Sweeping a tweeter without its high-pass can
destroy it, so an output marked **Tweeter or midrange** keeps its crossover, and
a full-range sweep through one that has no crossover is refused.

## 4. Stepping through outputs

Output mode measures **one output at a time**, reconfiguring the single forced
path between sweeps.

The correction core never needs simultaneous excitation: a fit takes one
channel's measurements across N positions and looks at nothing else. So there is
no reason to hold several paths open, and one at a time buys three things:

- it works regardless of the configured CoreAudio channel count, so a
  stereo-configured device can still measure nine outputs;
- there is no ambiguity about which input drives what;
- there is no batching logic when outputs outnumber addressable inputs.

The cost is reprogramming one matrix cell between sweeps, which is a handful of
USB writes against a sweep of several seconds.

## 5. Crossovers at Setup and afterwards

At Setup, output mode only:

- Shown only if a selected output has an active crossover, and names each one:
  "LR4 high-pass at 80 Hz".
- The choice is per output and defaults to **Turn it off**.
- A driver output shows a lock instead of a choice.
- Turning off a high-pass states where the sweep starts, and says to keep it on
  if the output drives a tweeter or a midrange driver.
- Mode, speaker types and crossover choices lock once a position exists, since
  they describe what was measured.

After Measurements, the Crossover step offers to keep the user's crossovers or
set one frequency for the speakers and subwoofer, with a suggestion taken from
where each plays well. Nothing is written until Apply.

## 6. Level check

In output mode the level check runs **inside the forced measurement
configuration**, not against the user's normal routing.

A level validated on a different path does not describe what will play. This is
also why every channel starts from a quiet test sweep of its own, and why trim is
left alone rather than zeroed: trim at 0 dB is unity, so
"zeroing" a tweeter trimmed to -15 dB hands back 15 dB, and any gain change made
after the level check invalidates it.

## 7. Reporting

After a session, tell the user what was restored.

For output mode, also report anything that was active during the measurement and
affected the result, so they can decide whether to change it and measure again.

Results says which crossover an output will play through, because its graph is
drawn without it. Apply lists every crossover that will change.

## 8. Consequences for state handling

Output mode owns considerably more device state than input mode: matrix routing,
matrix gain, matrix invert, input PEQ bypass and output PEQ bypass, changing
between sweeps rather than once per session.

- The recovery journal (spec section 8) already captures all of it.
- Restoration must put **routing back first**, before anything that depends on
  it.
- The "Restore Pre-Measurement Settings" offer becomes prominent rather than a
  quiet option, because an interrupted output-mode session leaves the matrix
  rewired.
- `DevicePreparing` needs a per-sweep configure and restore step, not only a
  session-wide prepare and restore.

## 9. Out of scope, deliberately

Raw driver measurement, meaning measuring a driver with its protection filters
bypassed, belongs to a future driver-correction feature rather than to room
correction. That feature would need its own safeguards: an explicit declaration
that the outputs are full-range, per-output sweep band limits derived from the
existing crossover, and a refusal to sweep below an output's high-pass corner.

Room correction must not acquire that capability as a side effect.
