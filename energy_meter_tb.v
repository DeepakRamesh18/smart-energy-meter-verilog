`timescale 1ns/1ps

// Self-checking testbench for the three-phase energy_meter.
// Small parameter values keep the simulation short:
//   LIMIT = 10 (so power 10 makes exactly one pulse), MIN_VOLTAGE = 4, OVERLOAD_LIMIT = 25.
// Service keys: phase A = A5, phase B = 5A, phase C = C3.

module energy_meter_tb;

    reg clk, rst;
    reg [2:0]  sample_valid, paid, billing_btn, cover_sensor, magnet_sensor, clear_valid;
    reg [23:0] voltage, current, service_key;

    wire [95:0] energy_total;
    wire [2:0]  pulse, tamper_active, phase_fail;
    wire [47:0] billing_counter, peak_demand;
    wire [23:0] lifetime_energy_counter, wrap_count;
    wire [17:0] total_bill, total_power;
    wire [1:0]  phases_ok;
    wire        trip;

    energy_meter #(.LIMIT(10), .MIN_VOLTAGE(4), .OVERLOAD_LIMIT(25)) DUT (
        .clk(clk), .rst(rst), .sample_valid(sample_valid), .voltage(voltage), .current(current),
        .paid(paid), .billing_btn(billing_btn), .cover_sensor(cover_sensor), .magnet_sensor(magnet_sensor),
        .clear_valid(clear_valid), .service_key(service_key),
        .energy_total(energy_total), .pulse(pulse), .billing_counter(billing_counter),
        .lifetime_energy_counter(lifetime_energy_counter), .wrap_count(wrap_count),
        .tamper_active(tamper_active), .phase_fail(phase_fail), .total_bill(total_bill),
        .total_power(total_power), .phases_ok(phases_ok), .peak_demand(peak_demand), .trip(trip)
    );

    initial begin clk = 0; forever #1 clk = ~clk; end

    integer fails;

    task check(input ok, input [1023:0] what);
        begin
            if (ok) $display("PASS: %0s", what);
            else begin $display("FAIL: %0s", what); fails = fails + 1; end
        end
    endtask

    task tick(input integer n);
        begin repeat (n) @(negedge clk); end
    endtask

    // one fresh reading on the phases in `mask`: power = v * i
    task sample(input [2:0] mask, input [7:0] v, input [7:0] i);
        begin
            @(negedge clk);
            voltage = {v, v, v}; current = {i, i, i}; sample_valid = mask;
            @(negedge clk);
            sample_valid = 0;
            @(negedge clk);
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); rst = 1;
            sample_valid = 0; paid = 0; billing_btn = 0; cover_sensor = 0; magnet_sensor = 0;
            clear_valid = 0; voltage = 0; current = 0;
            @(negedge clk); rst = 0;
            tick(2);
        end
    endtask

    // pulse the clear strobe on the phases in `mask` with a given key on every phase slot
    task clear_with(input [2:0] mask, input [7:0] key_a, input [7:0] key_b, input [7:0] key_c);
        begin
            service_key = {key_c, key_b, key_a};
            @(negedge clk); clear_valid = mask;
            @(negedge clk); clear_valid = 0;
            tick(2);
        end
    endtask

    initial begin
        fails = 0;
        rst = 1; sample_valid = 0; paid = 0; billing_btn = 0; cover_sensor = 0; magnet_sensor = 0;
        clear_valid = 0; voltage = 0; current = 0; service_key = 0;
        #3; rst = 0;
        tick(3);

        // ---- billing: phases count their own units ----
        sample(3'b001, 10, 1); sample(3'b001, 10, 1); sample(3'b001, 10, 1);
        check(billing_counter[15:0] === 3 && billing_counter[31:16] === 0 && billing_counter[47:32] === 0,
              "phase A used 3 units; phases B and C are untouched");
        check(total_bill === 3, "total_bill is the sum of the three phases (3)");

        sample(3'b110, 10, 1);
        check(billing_counter[31:16] === 1 && billing_counter[47:32] === 1,
              "phases B and C pulsed on the same tick and each counted its own unit");
        check(total_bill === 5, "total_bill is 5 after B and C each used a unit");
        check(lifetime_energy_counter[7:0] === 3 && lifetime_energy_counter[15:8] === 1,
              "lifetime counters match (A=3, B=1)");

        @(negedge clk); billing_btn = 3'b001; @(negedge clk); billing_btn = 0; tick(2);
        check(billing_counter[15:0] === 0 && total_bill === 2, "a billing reset cleared phase A only");
        check(lifetime_energy_counter[7:0] === 3, "the billing reset did not touch the lifetime counter");

        // ---- tamper: per phase, latched, cleared only by that phase's own key ----
        @(negedge clk); cover_sensor = 3'b010; @(negedge clk); cover_sensor = 0; tick(2);
        check(tamper_active === 3'b010, "opening phase B's cover set only B's tamper flag");
        check(tamper_active[1] === 1, "the tamper flag stays latched after the cover closes");
        clear_with(3'b010, 8'hA5, 8'hA5, 8'hA5);
        check(tamper_active === 3'b010, "phase A's key does not clear phase B's tamper");
        clear_with(3'b010, 8'hA5, 8'h5A, 8'hC3);
        check(tamper_active === 3'b000, "phase B's own key cleared its tamper");

        // ---- phase loss: needs N low readings in a row, ignores readings that are not valid ----
        do_reset;
        sample(3'b100, 2, 1); sample(3'b100, 2, 1);
        sample(3'b100, 30, 1);
        sample(3'b100, 2, 1); sample(3'b100, 2, 1);
        check(phase_fail === 3'b000, "two low readings, a good one, then two more low ones: no failure yet");
        sample(3'b100, 2, 1);
        check(phase_fail === 3'b100, "three low readings in a row failed phase C");
        check(phases_ok === 2, "phases_ok dropped to 2");
        voltage = 24'd0; tick(10);
        check(phase_fail === 3'b100, "readings that are not valid were ignored (phase C still failed, A and B fine)");
        clear_with(3'b100, 8'hA5, 8'h5A, 8'hC3);
        check(phase_fail === 3'b000, "phase C's own key cleared the failure");

        // ---- total power, peak demand, and the overload trip ----
        do_reset;
        sample(3'b001, 10, 1);
        check(total_power === 10 && trip === 0, "total power is 10, no trip");
        sample(3'b010, 10, 1);
        check(total_power === 20 && trip === 0, "total power is 20, still no trip");
        sample(3'b100, 10, 1);
        check(total_power === 30 && trip === 1, "total power is 30 (over the limit of 25): trip is set");
        sample(3'b111, 5, 1);
        check(total_power === 15 && trip === 1, "total power fell to 15 but trip stays latched");
        clear_with(3'b001, 8'h11, 8'h5A, 8'hC3);
        check(trip === 1, "a wrong key does not clear the trip");
        clear_with(3'b001, 8'hA5, 8'h5A, 8'hC3);
        check(trip === 0, "the right key cleared the trip");

        do_reset;
        sample(3'b001, 10, 3);
        check(peak_demand[15:0] === 30, "phase A's peak rose to 30");
        sample(3'b001, 10, 1);
        check(peak_demand[15:0] === 30, "a lower reading did not lower the peak");

        // ---- lifetime counter rolls over into wrap_count ----
        do_reset;
        repeat (256) sample(3'b001, 10, 1);
        check(lifetime_energy_counter[7:0] === 0 && wrap_count[7:0] === 1,
              "256 units rolled the 8-bit lifetime counter over and wrap_count became 1");

        if (fails == 0) $display("ALL TESTS PASSED");
        else            $display("%0d TEST(S) FAILED", fails);
        $finish;
    end

endmodule
