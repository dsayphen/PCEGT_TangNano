`timescale 1ns/1ps

// Example: iverilog -g2012 -s tb_hucard_reader -o sim/tb_hucard_reader.vvp
//            rtl/tang/hucard_reader.v sim/tb_hucard_reader.sv
//          vvp sim/tb_hucard_reader.vvp
module hucard_slot_model (
    input wire plugged, card, ser, sclk, rclk, ld,
    output wire qh
);
    reg [23:0] shift595 = 24'h5aa5c3;
    reg [23:0] pins;
    reg [7:0] shift165 = 8'hff;
    reg [1:0] bank = 0;
    wire [19:0] a = pins[19:0];
    wire [2:0] region = a[19] ? (3'd1 + {1'b0, bank}) : 3'd0;

    function automatic [7:0] rom(input [21:0] physical);
        if (physical < 9) rom = 8'h31 + physical[3:0]; // "123456789"
        else if (physical == 'h1fe || physical == 'h1ff) rom = 8'hff;
        else rom = 8'h96 ^ physical[7:0] ^ physical[15:8] ^ {2'b0, physical[21:16]};
    endfunction

    wire [7:0] bus;
    assign #240 bus = (card && pins[23:20] == 4'b1100) ? rom({region, a[18:0]}) : 8'hff;
    assign #55 qh = plugged ? shift165[7] : 1'bz;
    always @(posedge sclk) if (plugged) shift595 <= {shift595[22:0], ser};
    always @(posedge rclk) if (plugged) pins <= shift595;
    always @(posedge pins[22])
        if (card && pins[20] == 0 && a[19:2] == (20'h01ff0 >> 2))
            bank <= a[1:0];

    // Asynchronous transparent parallel load; DS is tied to ground.
    always @(negedge ld or posedge sclk)
        if (plugged) shift165 <= !ld ? bus : {shift165[6:0], 1'b0};
    always @(bus) if (plugged && !ld) shift165 <= bus;
endmodule

module tb_hucard_reader;
    localparam realtime T = 23.148; // ns, 43.2 MHz
    localparam [23:0] SAFE = 24'hffffff;
    reg clk = 0, resetn = 1, start = 0, ready = 1;
    reg [1:0] op = 0;
    reg [19:0] addr = 0, length = 0;
    reg reverse_bits = 0, crc_reset = 0;
    wire busy, slot_present, all_ff, valid, ser, sclk, rclk, ld;
    tri1 qh; // FPGA-side cable pull-up.
    wire [7:0] last_byte, data;
    wire [31:0] crc;
    reg plugged = 1, card = 1;
    hucard_reader dut (.*);
    hucard_slot_model slot (.*);
    always #(T/2) clk = !clk;

    reg [23:0] frames[$];
    reg [7:0] bytes_expected[$];
    reg [23:0] serial_word, previous, wanted;
    integer edges, loads, cycle = 0, handshakes, first_byte, last_transfer, started;
    reg [31:0] expected_crc = 0, stalled_crc;
    reg expected_ff, stalled = 0;
    reg [7:0] stalled_byte;
    realtime rise_at, fall_at, latch_at, load_at, release_at, ser_at;

    always @(ser) ser_at = $realtime;
    always @(posedge sclk) if (resetn) begin
        if (!busy || rclk !== 0 || ld !== 1 || frames.size() == 0)
            $fatal(1, "unexpected shift");
        if ($realtime - rise_at < 4*T-0.01 || $realtime - fall_at < 2*T-0.01 ||
            $realtime - ser_at < T-0.01 || $realtime - release_at < T-0.01)
            $fatal(1, "CLK period, low time or serial/load setup too short");
        rise_at = $realtime;
        serial_word = {serial_word[22:0], ser};
        edges = edges + 1;
    end
    always @(negedge sclk) if (resetn) begin
        if ($realtime - rise_at < 2*T-0.01) $fatal(1, "short CLK high pulse");
        fall_at = $realtime;
    end
    always @(negedge ld) if (resetn) begin
        if (!busy || sclk !== 0 || rclk !== 0 || previous[23:20] !== 4'hc ||
            $realtime - latch_at < 250 || loads != 0)
            $fatal(1, "invalid parallel load at %t", $time);
        load_at = $realtime;
        loads = loads + 1;
    end
    always @(posedge ld) if (resetn) begin
        if ($realtime - load_at < 2*T-0.01 || sclk !== 0) $fatal(1, "invalid LD pulse");
        release_at = $realtime;
    end
    always @(posedge rclk) if (resetn) begin
        if (frames.size() == 0) $fatal(1, "unsolicited 595 latch");
        wanted = frames.pop_front();
        if (!busy || edges != 24 || serial_word !== wanted || ld !== 1 || sclk !== 0 ||
            $realtime - fall_at < T-0.01)
            $fatal(1, "latch got %h (%0d clocks), expected %h", serial_word, edges, wanted);
        if (loads != (previous[23:20] == 4'hc ? 1 : 0))
            $fatal(1, "expected exactly one capture for each selected read address");
        // Check the physical setup and hold of both CE and address around WR.
        if (serial_word[22] == 0 || previous[22] == 0) begin
            if (previous[20] || serial_word[20] || previous[19:0] !== serial_word[19:0] ||
                $realtime - latch_at < 250)
                $fatal(1, "WR strobe without CE/address setup, width or hold");
        end
        edges = 0;
        loads = 0;
        previous = serial_word;
        latch_at = $realtime;
    end
    always @(negedge rclk) if (resetn && $realtime - latch_at < 2*T-0.01)
        $fatal(1, "short RCLK pulse");

    function automatic [7:0] flip(input [7:0] b);
        integer i;
        for (i = 0; i < 8; i = i + 1) flip[i] = b[7-i];
    endfunction
    function automatic [31:0] append_crc(input [31:0] final_crc, input [7:0] b);
        reg [31:0] c;
        integer i;
        c = ~final_crc ^ {24'd0, b};
        for (i = 0; i < 8; i = i + 1) c = (c >> 1) ^ (c[0] ? 32'hedb88320 : 0);
        append_crc = ~c;
    endfunction

    reg [7:0] expected;
    always @(posedge clk) begin
        cycle = cycle + 1;
        if (resetn) begin
            if (stalled && (valid !== 1 || data !== stalled_byte || crc !== stalled_crc))
                $fatal(1, "valid/data/CRC changed under backpressure");
            stalled = valid && !ready;
            stalled_byte = data;
            stalled_crc = crc;
            if (valid && ready) begin
                if (!busy || bytes_expected.size() == 0) $fatal(1, "unexpected byte");
                expected = bytes_expected.pop_front();
                expected_crc = append_crc(expected_crc, expected);
                expected_ff = expected_ff && expected == 8'hff;
                if (data !== expected || last_byte !== expected || crc !== expected_crc ||
                    all_ff !== expected_ff)
                    $fatal(1, "byte %0d: got %02x CRC %08x, expected %02x CRC %08x",
                           handshakes, data, crc, expected, expected_crc);
                if (!handshakes) first_byte = cycle;
                last_transfer = cycle;
                handshakes = handshakes + 1;
            end
        end
    end

    task automatic idle;
        while (busy) @(negedge clk);
        if (frames.size() || bytes_expected.size() || valid !== 0 || ld !== 1 ||
            rclk !== 0 || sclk !== 0 || previous !== SAFE ||
            (plugged && slot.pins !== SAFE)) $fatal(1, "command did not finish safe");
    endtask

    task automatic wake;
        resetn = 0;
        #1;
        if (busy !== 1 || ld !== 1 || rclk !== 0 || sclk !== 0 || valid !== 0)
            $fatal(1, "reset is not asynchronous");
        frames.delete(); bytes_expected.delete(); frames.push_back(SAFE);
        previous = SAFE; edges = 0; loads = 0; stalled = 0; expected_crc = 0;
        rise_at = -1000; fall_at = -1000; release_at = -1000;
        #(T-1); // Total reset pulse: exactly one system clock, not edge-aligned.
        resetn = 1;
        idle();
        if (slot_present !== 0 || crc !== 0) $fatal(1, "startup performed a probe or CRC");
    endtask

    task automatic command(input [1:0] code);
        @(negedge clk);
        op = code; start = 1; started = cycle;
        @(negedge clk);
        start = 0;
        if (busy !== (code != 3)) $fatal(1, "busy after command %0d", code);
    endtask
    task automatic probe;
        frames.push_back(SAFE);
        command(0); idle();
        if (slot_present !== plugged || crc !== expected_crc) $fatal(1, "probe result");
    endtask
    task automatic bank_write(input [1:0] bank);
        addr = 20'h01ff0 + bank;
        frames.push_back({4'he, addr}); frames.push_back({4'ha, addr});
        frames.push_back({4'he, addr}); frames.push_back(SAFE);
        command(2); idle();
        if (slot.bank !== bank || crc !== expected_crc) $fatal(1, "mapper write %0d", bank);
    endtask
    task automatic read_card(input [19:0] base, input integer count, input [1:0] bank,
                             input bit rev, fresh, pauses);
        reg [19:0] cpu;
        reg [21:0] physical;
        reg [7:0] b;
        integer i;
        addr = base; length = count; reverse_bits = rev; crc_reset = fresh;
        if (fresh) expected_crc = 0;
        expected_ff = 1; handshakes = 0;
        for (i = 0; i < count; i = i + 1) begin
            cpu = base + i;
            frames.push_back({4'hc, cpu});
            physical = {2'd0, cpu} + (cpu >= 'h80000 ? bank * 22'h80000 : 0);
            b = (plugged && card) ? slot.rom(physical) : 8'hff;
            bytes_expected.push_back(rev ? flip(b) : b);
        end
        frames.push_back(SAFE);
        ready = !pauses;
        command(1);
        if (pauses) for (i = 0; i < count; i = i + 1) begin
            wait(valid); repeat (150 + (i % 3) * 17) @(negedge clk);
            if (!busy || (i == count-1 && previous !== SAFE))
                $fatal(1, "stalled final byte did not leave bus safe/busy");
            ready = 1; @(negedge clk); ready = 0;
        end
        idle();
        if (handshakes != count) $fatal(1, "wrong handshake count");
        if (count == 64)
            $display("64-byte read: %0d cycles, steady %.2f cycles/byte",
                     cycle-started, (last_transfer-first_byte)/(count-1.0));
        if (count == 1 && base == 0)
            $display("1-byte read: %0d cycles", cycle-started);
        ready = 1;
    endtask

    integer i;
    initial begin
        #2; wake();
        probe();
        read_card(0, 1, 0, 0, 1, 0);
        if (crc !== 32'h83dcefb7) $fatal(1, "zlib(1)");
        probe(); bank_write(0);
        read_card(1, 8, 0, 0, 0, 1);
        if (crc !== 32'hcbf43926) $fatal(1, "chained zlib(123456789)");
        read_card(0, 9, 0, 1, 1, 0);
        if (crc !== 32'h1898913f) $fatal(1, "zlib(bit-reversed 123456789)");
        read_card('h1fe, 4, 0, 0, 1, 0); // FF prefix then non-FF
        for (i = 0; i < 4; i = i + 1) begin
            bank_write(i[1:0]);
            read_card('h7fffe, 5, i[1:0], i[0], 0, 0); // crosses fixed/banked windows
        end
        read_card('hffffe, 5, 3, 0, 1, 0); // 20-bit bus wraps
        read_card('h54321, 64, 3, 0, 1, 0);

        card = 0; probe(); read_card('haaaaa, 3, 0, 0, 1, 0);
        if (!all_ff || !slot_present) $fatal(1, "empty slot");
        plugged = 0; probe(); read_card('h12345, 1, 0, 0, 1, 1);
        if (!all_ff || slot_present) $fatal(1, "absent slot");
        plugged = 1; card = 1; slot.shift165 = 8'hff; #100; probe();
        command(3); repeat (30) @(negedge clk); idle();

        // Abort asynchronously in an active load and again with valid stalled.
        addr = 20'h00005; length = 20'hfffff; ready = 0;
        frames.push_back({4'hc, addr}); frames.push_back({4'hc, 20'h00006});
        command(1);
        @(negedge ld); #3; wake();
        length = 20'h10001; // Truncating length to 16 bits would end at the first byte.
        frames.push_back({4'hc, addr}); frames.push_back({4'hc, 20'h00006});
        frames.push_back({4'hc, 20'h00007});
        command(1); wait(valid); #3; wake();
        read_card(0, 9, 3, 0, 1, 0);
        if (crc !== 32'hcbf43926) $fatal(1, "read after abort");
        $display("PASS tb_hucard_reader (sys %.3f ns, serial %.3f ns)", T, 4*T);
        $finish;
    end
    initial #3_000_000 $fatal(1, "timeout");
endmodule
