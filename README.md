# Smart Energy Meter (Verilog)

A three-phase digital energy meter built in Verilog HDL. It receives voltage and current
samples (as an ADC would deliver them), turns them into energy pulses, and keeps billing,
lifetime, tamper, phase-loss, and overload status. This project is mostly datapath logic
(multiply, accumulate, compare) with a little control logic around it, with no FSM.

## Features

- **Power and energy.** Each phase multiplies its voltage and current samples into a power
  value, accumulates it, and produces a one-tick pulse each time a fixed amount of energy
  (`LIMIT`) has built up. The accumulator keeps the remainder after each pulse, so no
  energy is lost.
- **Fresh-sample handling.** A per-phase `sample_valid` strobe makes sure each ADC reading
  is counted once, even though the clock runs much faster than the ADC.
- **Billing and lifetime counters per phase.** A billing counter that a payment or utility
  button resets (a pulse that arrives on the same tick as the reset is not lost), and a
  lifetime counter with a wrap counter that is never reset by billing.
- **Tamper latch per phase.** A cover or magnet sensor sets a flag that stays set. The meter
  keeps measuring while tampered. Only that phase's service key, together with a clear
  strobe, clears it.
- **Phase-loss detection.** A phase is declared failed after several low-voltage readings in
  a row (one glitch is ignored, and readings that are not valid are ignored).
- **Whole-meter status.** Total power, how many phases are healthy, peak demand per phase, a
  total bill, and a latched overload trip that only a service key clears.

## Design evolution

| Version | Addition |
|---|---|
| 1 | One phase: multiply voltage by current, accumulate, pulse per unit of energy |
| 2 | Billing counter, lifetime counter with wrap count, tamper latch with service key |
| 3 | Three independent phases using arrays and loops, per-phase keys, phase-loss detection |
| 4 | Derived status: total power, phases OK, peak demand, overload trip |

Tariffs (time-of-day pricing) and further edge cases were planned as later versions and are
not built.

## Files

- `energy_meter.v` - the meter module
- `energy_meter_tb.v` - a self-checking testbench

## Simulation

Requires [Icarus Verilog](https://github.com/steveicarus/iverilog).

```bash
iverilog -o sim energy_meter.v energy_meter_tb.v
vvp sim
```

The testbench prints a PASS or FAIL line for each check and `ALL TESTS PASSED` at the end.

## What was verified

- Phases count their own units independently, and `total_bill` is their sum
- Two phases pulsing on the same tick each count their own unit
- A billing reset clears one phase without touching its lifetime counter
- A tamper flag stays latched, and only that phase's own key clears it
- Phase loss needs consecutive low readings, and not-valid readings are ignored
- The overload trip latches and only clears with the right key
- Peak demand rises and holds on a lower reading
- The 8-bit lifetime counter rolls over into the wrap counter

## Known limitations

- If a single sample's power is larger than `LIMIT`, the remainder is still over the limit
  after one subtraction, so the extra pulses come out one per later sample.
- The overload trip is cleared with phase A's key and strobe, not a separate meter-wide key.
- After a billing reset, the peak reloads the phase's latest reading on the next tick (the
  load is still drawing it), so it does not stay at 0.
- The schedule values, keys, and thresholds are placeholder parameters.
- The service keys are stored as plain parameters and the clear is not rate-limited.

## Why the code is written this way

Each block in the code has a comment banner with `WHAT` and `WHY`. The main reasons, so they
are easy to remember when you open the code again:

- **There is no FSM.** The meter has no modes, only flags (tamper, phase fail, trip), so
  flags and counters are enough.
- **Per-phase values are arrays, and the ports are flattened buses.** Phase `i` of a wide bus
  is `[i*8 +: 8]` (or 16 or 32 wide). One flattening block at the bottom copies the arrays into
  the ports. `keys` is a wire only so the stored keys can be sliced the same way.
- **`power` is 16 bits and the sums are 18 bits.** 8 bits times 8 bits needs 16 bits
  (255 x 255 = 65025), and three 16-bit values added together can need 18.
- **Pulses come from `new_sum`, not the old total.** Comparing what the total would become with
  `LIMIT` makes the pulse fire on the same sample that crosses the limit.
- **`sample_valid` gates every reading.** The clock is much faster than the ADC, so without it
  the same reading would be added on every tick.
- **The accumulator subtracts `LIMIT` instead of resetting to 0.** The energy past the limit is
  real, so keeping the remainder loses nothing. `pulse` defaults to 0 every tick, which keeps it
  one tick long.
- **`billing_rst` is a wire and uses `|`.** A register would copy `paid` one tick late. `|`
  combines the 3-bit buses bit by bit (`||` would give one answer for all phases).
- **A pulse and a billing reset on the same tick start the new bill at 1.** No unit is lost.
- **Billing reset never touches the lifetime counter.** It is the meter's permanent record, and
  only a full reset clears it. `wraps` remembers each rollover of the 8-bit counter.
- **The tamper latch keeps measuring.** Stopping the meter would help the cheater, since
  measuring less means paying less. The set branch comes first, so an alarm cannot be cleared
  while the cover is still open. Clearing needs the strobe AND the right key.
- **Phase loss needs `N` low readings in a row, only on `sample_valid`.** One low reading could
  be a glitch, and between readings the wires can hold stale or zero values. It checks
  "below `MIN_VOLTAGE`", not `== 0`, because real wires are noisy.
- **The clear is written before the set.** If a clear and a new failure (or overload) land on
  the same tick, the failure wins, so a bad meter cannot be cleared by accident.
- **`last_power` has no `else`.** A clocked branch that assigns nothing holds its value, and
  that holding is the memory. An `else <= 0` would erase it.
- **`phases_ok = 3 - (sum of the phase_fail bits)`.** Plain `3 - phase_fail` would subtract the
  bus's numeric value (3'b100 is 4), not the number of failed phases.
- **`peak` resets first and has no final `else`.** A billing reset must win over a bigger
  reading on the same tick, and a smaller reading must leave the peak alone.
- **`trip` only raises a signal.** The chip cannot cut power itself. A relay outside the chip
  watches this output. The meter keeps measuring, because stopping the count would not stop the
  current, it would only leave the units unbilled.

## Note

This was an individual project. I used AI tools (Claude) to help me with errors, Verilog
syntax, debugging, assembling parts of the code, and writing the testbench. The design
decisions (keeping the meter measuring during tamper, separate keys per phase, how phase
loss is detected, and what counts as a billing unit) were worked out by me version by
version.
