# Channel level matching

Status: implemented. Checked against simulated rooms and recorded sweeps, not
yet on a DSPi.

Companion to `automated_room_correction_spec.md`. This replaces the earlier
draft, which measured levels with a separate noise burst per channel and
compared the subwoofer with the speakers across different bands.

Code: `ChannelLevels.swift` (the arithmetic), `CrossoverPlan.swift` (ranges and
the suggested frequency), `CorrectionVerify.swift` (the check afterwards).

## 1. The idea

Levels come from the correction sweeps themselves. There is no separate level
pass. Each channel's corrected response is its measured average over all
microphone positions plus its designed correction, trim included, so the level
covers every seat and contains exactly what the filters do.

Channels are only compared at frequencies they both play. The microphone's own
response is then the same in both readings and cancels, as does the unknown
gain of the microphone chain. **No calibration file is needed** for matching.

That holds only while the chain does not change, so the microphone gain is
checked from the first sweep to verification, and the session stops with a
reason if it moves.

## 2. Order of the wizard

1. **Setup, Level Check.** The level check finds the level and length each
   channel's sweep needs. They can differ between channels, because the
   analysis divides both out.
2. **Measurements**, with crossovers off. After the first position, a speaker
   or subwoofer more than 3 dB below the others is named, because the fix is
   its own volume control and turning that invalidates every sweep taken before
   it. Speakers are compared as measured. For the subwoofer, what flattening
   will cost it is estimated from the weakest third of an octave in its range,
   because following the target without boost means coming down to that. Against
   real fits of 12 random simulated responses this read 2.9 dB low on average,
   7.6 dB at worst, and never high. Comparing the raw levels instead was 7.2 dB
   low on average.
3. **Crossover.** Suggested from where the speakers and subwoofer play well.
4. **Target, Results.** Filters are fitted over the range each channel will
   play plus a margin, then levels are matched.
5. **Apply and Verify**, with crossovers on.

## 3. What is compared where

All levels are mean power per octave, taken relative to the shared target
curve, so a subwoofer lands at the bass level the target asks for.

- **Speakers** are compared over 200 Hz to 4 kHz: above the room's modes and
  below where directivity dominates. A driver that plays little of that range
  uses the two octaves of its own range nearest to it.
- **Subwoofers** are matched to each other over the range they share, then
  moved together to meet the speakers where both play, within 30 to 250 Hz.
- **Less than half an octave shared:** bass has to be compared with midrange.
  The microphone's response is then part of the answer, and Results says so.

### Why the overlap is right here

The earlier draft rejected the overlap for reasons that hold for uncorrected
speakers playing through their crossovers. Neither condition applies now:

- crossovers are off, so neither side is on a crossover slope;
- each output is swept alone, so no acoustic sum or phase is involved;
- the comparison uses the corrected responses, with the modes flattened, and
  is averaged over all positions.

In input mode a sweep plays everything a channel feeds, bass management
included, so those channels are matched as whole systems. Only a discrete
subwoofer input is matched separately.

An input that reaches only subwoofers is an LFE channel, meant to carry 10 dB
more than the others. The gain on it is left out of the comparison, so matching
does not take that away.

## 4. Which way gain moves

One gain per channel, written once: output gain in output mode, input preamp in
input mode. It is the sum of the correction's trim and the match.

- Everything comes **down to the quietest**, subwoofers included. Raising a
  channel would push its correction past the ceiling the fit kept it under.
  Results reports the output lost, and names any channel more than 3 dB low.
- The speakers come down for a weak subwoofer because lost volume can be turned
  back up on the amplifier, while thin bass stays thin. Setup suggests setting
  the subwoofer's own volume a little high so that this is rarely needed.
- Several subwoofers playing the same signal are assumed to add in phase, 6 dB
  for a pair, because bass wavelengths are longer than the room.
- The subwoofer level control moves the subwoofer from the matched level and
  starts at 0 dB. Raising it past what the subwoofer has left also brings the
  speakers down.
- Matching can be turned off. Channels then all come down by the deepest loss
  among them, which keeps the balance the user already had.
- Input preamps are written per channel even when L and R are linked. The link
  would otherwise copy one channel's gain onto the other.

### Level and the fit

The optimizer ignores a channel's overall level, since a gain restores it. It
only avoids wasted level through the peak of the correction. For a channel
corrected over less than five octaves, that peak is now taken inside the
corrected range and weighted four times as heavily. Before, a subwoofer's
filters could turn all of its bass down by 10 to 20 dB, because the correction
still peaked at 0 dB far above the range it plays.

## 5. Verification

One sweep per channel at the main position, after applying and with crossovers
on. Each is compared with that channel's own sweep from the first position,
plus the filters, gain and crossover, whose effects are known exactly.

- Within **0.5 dB** for every channel: pass.
- Up to 2 dB: one small final adjustment is offered, then verified once more.
- Beyond 2 dB something physical has changed. It says so and offers no
  adjustment.

The crossover's effect is included in the comparison, so no channel has to be
left out of the check.

## 6. Not covered

Arrival time and delay between channels.
