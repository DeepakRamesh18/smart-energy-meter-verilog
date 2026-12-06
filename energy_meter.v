module energy_meter(
    input clk,
    input rst,

    // =========================================================
    // THREE PHASES (A = 0, B = 1, C = 2)
    //
    // Every per-phase signal below holds one copy per phase.
    //   - 1 bit per phase  -> a 3-bit bus   ([2:0])
    //   - 8 bits per phase -> a 24-bit bus  ([23:0]), phase i uses bits [i*8 +: 8]
    // Ports can't be arrays in plain Verilog, so multi-bit values are
    // flattened into one wide bus (same trick as the EV energy counters).
    // =========================================================

    // ---------------- measurement inputs ----------------
    input [2:0]  sample_valid,   // per phase: 1 for one tick when that phase has a fresh reading
    input [23:0] voltage,        // per phase: 8-bit ADC voltage reading
    input [23:0] current,        // per phase: 8-bit ADC current reading

    // ---------------- billing and tamper inputs ----------------
    input [2:0]  paid,           // per phase: one-tick pulse when that customer's payment clears
    input [2:0]  billing_btn,    // per phase: utility's manual "start a new bill" button
    input [2:0]  cover_sensor,   // per phase: 1 while that phase's cover is open
    input [2:0]  magnet_sensor,  // per phase: 1 while a magnet is detected near that phase
    input [2:0]  clear_valid,    // per phase: one-tick strobe "service_key is meant to be read now"
    input [23:0] service_key,    // per phase: key a service person enters to clear that phase's alarms

    // ---------------- outputs ----------------
    output reg [95:0] energy_total,              // per phase: 32-bit energy built up toward the next pulse
    output reg [2:0]  pulse,                     // per phase: one-tick blink per LIMIT units of energy
    output reg [47:0] billing_counter,           // per phase: 16-bit units used since that phase's last bill
    output reg [23:0] lifetime_energy_counter,   // per phase: 8-bit units ever measured
    output reg [23:0] wrap_count,                // per phase: 8-bit rollovers of the lifetime counter
    output reg [2:0]  tamper_active,             // per phase: 1 once tampering is detected, until cleared
    output reg [2:0]  phase_fail,                // per phase: 1 once that phase's voltage has been lost
    output reg [17:0] total_bill,                // all three phases' billing counters added together

    // ---------------- V4: whole-meter status outputs ----------------
    output reg [17:0] total_power,               // the three phases' latest power readings added together
    output reg [1:0]  phases_ok,                 // how many of the three phases are healthy (0 to 3)
    output reg [47:0] peak_demand,               // per phase: 16-bit highest power seen since that phase's last bill
    output reg        trip                       // 1 once total power exceeded OVERLOAD_LIMIT, until cleared
);

    // =========================================================
    // PARAMETERS
    //
    // All placeholders, same spirit as CHARGE_TIME in the EV project.
    // LIMIT:        accumulated energy that makes one pulse (one "unit").
    // SERVICE_KEYS: the secrets stored inside the chip, one 8-bit key per
    //               phase (phase A = A5, phase B = 5A, phase C = C3).
    // MIN_VOLTAGE:  a reading below this counts as "low" (noise means a lost
    //               phase won't read exactly 0).
    // N:            how many low readings IN A ROW before the phase is
    //               declared failed (one low reading could just be a glitch).
    // =========================================================

    parameter LIMIT        = 1000;
    parameter [23:0] SERVICE_KEYS = 24'hC35AA5;
    parameter MIN_VOLTAGE  = 20;
    parameter N            = 3;
    parameter OVERLOAD_LIMIT = 150000;   // total_power above this raises trip (placeholder number)

    wire [23:0] keys;
    assign keys = SERVICE_KEYS;   // lets us slice the stored keys with keys[i*8 +: 8]


    // =========================================================
    // PER-PHASE REGISTERS AND WORKING VALUES
    //
    // The real per-phase values live in these arrays (easy to loop over).
    // A flattening block at the bottom copies them into the wide output
    // ports, as in the EV project.
    // =========================================================

    reg [15:0] power       [0:2];   // voltage x current, per phase
    reg [31:0] new_sum     [0:2];   // what the energy total would become, per phase
    reg [31:0] energy      [0:2];   // the accumulator ("bucket"), per phase
    reg [15:0] billing     [0:2];   // billing counter, per phase
    reg [7:0]  lifetime    [0:2];   // lifetime counter, per phase
    reg [7:0]  wraps       [0:2];   // wrap count, per phase
    reg [3:0]  low_count   [0:2];   // consecutive low-voltage readings, per phase
    reg [15:0] last_power  [0:2];   // V4: latest REAL power reading, per phase
    reg [15:0] peak        [0:2];   // V4: highest power seen since last bill, per phase

    integer i;   // shared loop variable for every per-phase for-loop below


    // =========================================================
    // POWER AND NEW_SUM (combinational, per phase)
    //
    // WHAT: power = voltage x current, and new_sum = what that phase's
    //      energy total WOULD become if this sample were added.
    // WHY 16 BITS FOR POWER: 8 bits x 8 bits needs 16 bits (255 * 255 = 65025).
    // WHY COMBINATIONAL: no memory - recomputed from whatever is on the wires.
    // WHY new_sum: we compare it against LIMIT (not the old total), so the
    //      pulse fires on the same sample that crosses the limit.
    // WHY A LOOP IN always @(*): an assign can't use a loop variable, so the
    //      per-phase math lives in a combinational block (like session_done
    //      in the EV project).
    // =========================================================

    always @(*) begin
        for (i = 0; i < 3; i = i + 1) begin
            power[i]   = voltage[i*8 +: 8] * current[i*8 +: 8];
            new_sum[i] = energy[i] + power[i];
        end
    end


    // =========================================================
    // ACCUMULATOR + PULSE (clocked, per phase)
    //
    // WHAT: each phase keeps a running total of energy and blinks its
    //      pulse each time the total reaches LIMIT.
    // WHY CLOCKED: energy[i] must remember its value between ticks.
    // WHY sample_valid[i]: a phase's reading is only new when ITS valid bit
    //      is 1; without it the same reading would be added every tick.
    // WHY SUBTRACT LIMIT (not reset to 0): the energy past the limit is real,
    //      so keeping the remainder loses nothing.
    // WHY pulse[i] <= 0 AT THE TOP: that default keeps the pulse one tick long.
    //
    // Known limitation: if one sample's power exceeds LIMIT, the extra pulses
    // come out one per later sample. Revisit in V6.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1) begin
                energy[i] <= 0;
                pulse[i]  <= 0;
            end
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                pulse[i] <= 0;   // default every tick - only set to 1 below

                if (sample_valid[i]) begin

                    if (new_sum[i] >= LIMIT) begin
                        energy[i] <= new_sum[i] - LIMIT;
                        pulse[i]  <= 1;
                    end

                    else
                        energy[i] <= new_sum[i];

                end

            end
        end

    end


    // =========================================================
    // BILLING RESET (combinational, per phase)
    //
    // WHAT: bit i is 1 when phase i's payment clears OR its utility
    //      button is pressed.
    // WHY A WIRE, NOT A REGISTER: a register would copy paid one tick late,
    //      landing the reset on the wrong tick.
    // WHY | AND NOT ||: these are 3-bit buses; | combines them bit by bit,
    //      so each phase gets its own answer.
    // =========================================================

    wire [2:0] billing_rst;

    assign billing_rst = paid | billing_btn;


    // =========================================================
    // BILLING COUNTER (clocked, per phase)
    //
    // WHAT: counts whole units (pulses) used since that phase's last bill.
    // WHY: each phase is billed per whole unit; the partial energy in
    //      energy[i] carries into the next unit and survives a billing reset.
    // SAME-TICK RULE: if a pulse and a billing reset arrive on the same
    //      tick, the new bill starts at 1, not 0, so no unit is lost.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1)
                billing[i] <= 0;
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (billing_rst[i]) begin

                    if (pulse[i])
                        billing[i] <= 1;
                    else
                        billing[i] <= 0;

                end

                else if (pulse[i])
                    billing[i] <= billing[i] + 1;

            end
        end

    end


    // =========================================================
    // LIFETIME COUNTER + WRAP COUNT (clocked, per phase)
    //
    // WHAT: lifetime[i] counts every unit phase i has ever measured;
    //      wraps[i] counts how many times it rolled over.
    // WHY: billing is reset every cycle, so this is the meter's permanent
    //      memory, used to audit it. Same pattern as the EV project.
    // WHY THE ROLLOVER CHECK: lifetime is 8 bits and wraps at 255; wraps
    //      remembers each wrap so no history is lost.
    // NOTE: billing_rst does NOT touch these - only a full rst does.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1) begin
                lifetime[i] <= 0;
                wraps[i]    <= 0;
            end
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (pulse[i]) begin

                    if (lifetime[i] == {8{1'b1}}) begin
                        lifetime[i] <= 0;
                        wraps[i]    <= wraps[i] + 1;
                    end

                    else
                        lifetime[i] <= lifetime[i] + 1;

                end

            end
        end

    end


    // =========================================================
    // TAMPER LATCH (clocked, per phase)
    //
    // WHAT: bit i goes to 1 when phase i's cover opens or magnet is
    //      detected, and STAYS 1 until cleared.
    // WHY IT KEEPS MEASURING: nothing here stops the accumulators above.
    //      Stopping the meter would help the cheater, since measuring less
    //      means paying less. So it keeps counting and just raises a flag -
    //      that is also why no FSM is needed: there are no modes, only flags.
    // WHY clear_valid + KEY: only a service person should clear it, and a
    //      key sitting on the wires (or noise) can't clear it by accident.
    // PRIORITY: the set branch is first, so an alarm can't be cleared while
    //      the cover is still open.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1)
                tamper_active[i] <= 0;
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (cover_sensor[i] || magnet_sensor[i])
                    tamper_active[i] <= 1;

                else if (clear_valid[i] && (service_key[i*8 +: 8] == keys[i*8 +: 8]))
                    tamper_active[i] <= 0;

            end
        end

    end


    // =========================================================
    // PHASE LOSS DETECTION (clocked, per phase)
    //
    // WHAT: raises phase_fail[i] when phase i's voltage has been low for N
    //      readings in a row. A common cheat is disconnecting one phase wire.
    // WHY ONLY ON sample_valid: between readings the wires can hold stale or
    //      zero values, which must not be mistaken for a lost phase.
    // WHY "BELOW MIN_VOLTAGE", NOT "== 0": real wires are noisy.
    // WHY N IN A ROW: one low reading could be a glitch; low_count counts
    //      the streak and any good reading sets it back to 0 (same counting
    //      idea as charge_timer in the EV project).
    // WHY LATCHED + CLEAR FIRST: evidence of cheating stays until a service
    //      person clears it with the key. The clear is written first, so if a
    //      clear and a new failure land on the same tick, the failure wins.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1) begin
                low_count[i]  <= 0;
                phase_fail[i] <= 0;
            end
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (clear_valid[i] && (service_key[i*8 +: 8] == keys[i*8 +: 8]))
                    phase_fail[i] <= 0;

                if (sample_valid[i]) begin

                    if (voltage[i*8 +: 8] < MIN_VOLTAGE) begin

                        if (low_count[i] == N - 1)
                            phase_fail[i] <= 1;
                        else
                            low_count[i] <= low_count[i] + 1;

                    end

                    else
                        low_count[i] <= 0;

                end

            end
        end

    end


    // =========================================================
    // TOTAL BILL (combinational)
    //
    // WHAT: the three phases' billing counters added together - the
    //      utility's view of the whole meter box.
    // WHY 18 BITS: three 16-bit values added together can need up to 18 bits.
    // WHY COMBINATIONAL: a live fact about "right now", no memory needed
    //      (same idea as occupied_count in parking).
    // =========================================================

    always @(*) begin
        total_bill = billing[0] + billing[1] + billing[2];
    end


    // =========================================================
    // V4: LAST POWER (clocked, per phase)
    //
    // WHAT: remembers each phase's most recent REAL power reading.
    // WHY: the live `power` wire is only meaningful on a tick where
    //      sample_valid is 1; between samples the inputs can be stale or
    //      zero. Holding the last real value means the totals below are
    //      always built from real readings.
    // WHY NO ELSE: a clocked branch that assigns nothing HOLDS the value.
    //      That holding is the memory; an "else <= 0" would erase it.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1)
                last_power[i] <= 0;
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (sample_valid[i])
                    last_power[i] <= power[i];

            end
        end

    end


    // =========================================================
    // V4: TOTAL POWER (combinational)
    //
    // WHAT: the three phases' latest readings added together.
    // WHY 18 BITS: adding three 16-bit values can reach 3 x 65535 = 196605,
    //      which needs 18 bits. (A side-by-side 48-bit bus would be three
    //      separate values, not a sum.)
    // WHY COMBINATIONAL: a live fact about "right now" with no memory of
    //      its own - the memory is in last_power above.
    // =========================================================

    always @(*) begin
        total_power = last_power[0] + last_power[1] + last_power[2];
    end


    // =========================================================
    // V4: PHASES OK (combinational)
    //
    // WHAT: how many of the three phases are healthy, 0 to 3.
    // HOW: count the 1s in phase_fail with a sum of its bits (same pattern
    //      as bays_occupied_count in the EV project), then take 3 minus that.
    //      Plain "3 - phase_fail" would subtract the bus's numeric value
    //      (e.g. 3'b100 is 4), not the number of failed phases.
    // WHY: a status someone (a display, the utility, a later version) can
    //      read at a glance. In V4 the meter just reports it.
    // =========================================================

    always @(*) begin
        phases_ok = 3 - (phase_fail[0] + phase_fail[1] + phase_fail[2]);
    end


    // =========================================================
    // V4: PEAK DEMAND (clocked, per phase)
    //
    // WHAT: the highest power each phase has drawn since its last bill.
    // WHY: bills for bigger customers include a charge for the peak, not
    //      just total units, so the meter has to remember the maximum.
    // WHY RESET IS FIRST: if a billing reset and a bigger reading land on
    //      the same tick, the reset must win, or the peak would never clear.
    // WHY NO FINAL ELSE: a reading that is not bigger must leave the peak
    //      alone (hold), not erase it.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst) begin
            for (i = 0; i < 3; i = i + 1)
                peak[i] <= 0;
        end

        else begin
            for (i = 0; i < 3; i = i + 1) begin

                if (billing_rst[i])
                    peak[i] <= 0;

                else if (last_power[i] > peak[i])
                    peak[i] <= last_power[i];

            end
        end

    end


    // =========================================================
    // V4: OVERLOAD TRIP (clocked)
    //
    // WHAT: a latched flag that goes to 1 when total power is above
    //      OVERLOAD_LIMIT and stays 1 until a service person clears it.
    // WHY THE CHIP ONLY RAISES A SIGNAL: it can't cut power itself. A
    //      separate relay outside the chip watches this output and opens
    //      the supply. Once the load is cut the readings fall on their own,
    //      so the accumulators need no special "stop".
    // WHY THE METER KEEPS MEASURING: stopping the counting would not stop
    //      the current, it would only leave the units unbilled.
    // WHY CLEAR FIRST, SET SECOND: if the clear and a new overload land on
    //      the same tick, the overload wins (later assignment wins), so a
    //      still-overloaded meter can't be cleared by accident.
    // CLEAR: uses phase A's strobe and key for this meter-wide flag.
    // =========================================================

    always @(posedge clk or posedge rst) begin

        if (rst)
            trip <= 0;

        else begin

            if (clear_valid[0] && (service_key[7:0] == keys[7:0]))
                trip <= 0;

            if (total_power > OVERLOAD_LIMIT)
                trip <= 1;

        end

    end


    // =========================================================
    // OUTPUT FLATTENING
    //
    // The real per-phase values live in the arrays above. This block is the
    // only place that deals with the wide output ports, copying phase i's
    // slice into bits [i*32 +: 32] (or 16 / 8 wide for the others).
    // =========================================================

    always @(*) begin
        for (i = 0; i < 3; i = i + 1) begin
            energy_total[i*32 +: 32]         = energy[i];
            billing_counter[i*16 +: 16]      = billing[i];
            lifetime_energy_counter[i*8 +: 8] = lifetime[i];
            wrap_count[i*8 +: 8]             = wraps[i];
            peak_demand[i*16 +: 16]          = peak[i];
        end
    end

endmodule
