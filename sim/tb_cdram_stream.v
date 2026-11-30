`timescale 1ns/1ps

// CD RAM path of pce_sdram_ctrl_3ch under HuC6280 bus timing: posted writes,
// the sequential read-ahead and its stream buffer must stay coherent with a
// reference memory while PicoRV32, ADPCM and firmware CD-window accesses
// compete for the same SDRAM channel. Also reports CPU wait states.
module tb_cdram_stream;
parameter CIDX = 6;          // small cache: many index conflicts
parameter STEPS = 6000;

reg clk = 0, clk_mem = 0, clk_sdram = 0, resetn = 0;
always #11.574 clk = ~clk;
always #5.787 clk_mem = ~clk_mem;
always @(clk_mem) clk_sdram <= #5.787 clk_mem;
reg [2:0] slot = 0;
reg clkref = 0;
always @(negedge clk) begin
    slot <= slot + 1'b1;
    clkref <= (slot == 3'd0);
end

wire [31:0] dq;
wire [10:0] addr;
wire [1:0] bank;
wire [3:0] dqm;
wire sclk, cke, cs_n, cas_n, ras_n, wen_n;
reg cd_rd = 0, cd_wr = 0;
reg [21:0] cd_addr = 0;
reg [7:0] cd_din = 0;
wire [7:0] cd_dout;
wire cd_rdy, init_done;
reg rv_valid = 0;
reg [22:0] rv_addr = 0;
reg [31:0] rv_wdata = 0;
reg [3:0] rv_wstrb = 0;
wire [31:0] rv_rdata;
wire rv_ready;
reg [16:0] adram_addr = 0;
reg [3:0] adram_din = 0;
reg adram_we = 0, adram_rd = 0, adram_clken = 0;
reg ld_active = 0;

pce_sdram_ctrl_3ch #(.CDRAM_CACHE_IDX(CIDX), .RV_READ_WRITE_GUARD(1)) mem (
    .clk(clk), .clk_mem(clk_mem), .clk_sdram(clk_sdram),
    .clkref(clkref), .refresh_window(1'b0), .resetn(resetn),
    .O_sdram_clk(sclk), .O_sdram_cke(cke), .O_sdram_cs_n(cs_n),
    .O_sdram_cas_n(cas_n), .O_sdram_ras_n(ras_n),
    .O_sdram_wen_n(wen_n), .IO_sdram_dq(dq), .O_sdram_addr(addr),
    .O_sdram_ba(bank), .O_sdram_dqm(dqm),
    .ld_wr(1'b0), .ld_addr(23'd0), .ld_data(8'd0),
    .ld_busy(), .ld_idle(), .ld_active(ld_active),
    .rom_rd(1'b0), .rom_a(22'd0), .rom_offset(23'd0),
    .rom_do(), .rom_rdy(),
    .vram_addr(16'd0), .vram_din(16'd0), .vram_dout(),
    .vram_rd(1'b0), .vram_we(1'b0),
    .vram1_addr(16'd0), .vram1_din(16'd0), .vram1_dout(),
    .vram1_rd(1'b0), .vram1_we(1'b0),
    .rv_valid(rv_valid), .rv_ready(rv_ready), .rv_addr(rv_addr),
    .rv_wdata(rv_wdata), .rv_wstrb(rv_wstrb), .rv_rdata(rv_rdata),
    .cdram_rd(cd_rd), .cdram_wr(cd_wr), .cdram_addr(cd_addr),
    .cdram_din(cd_din), .cdram_dout(cd_dout), .cdram_rdy(cd_rdy),
    .adram_addr(adram_addr), .adram_din(adram_din), .adram_dout(),
    .adram_we(adram_we), .adram_rd(adram_rd), .adram_clken(adram_clken),
    .init_done(init_done)
);

sdram_model sd (
    .DQ(dq), .A(addr), .BA(bank), .nCS(cs_n), .nWE(wen_n),
    .nRAS(ras_n), .nCAS(cas_n), .CLK(sclk), .CKE(cke),
    .DQM(dqm), .clk(clk_mem)
);

localparam [22:0] CDRAM_BASE = 23'h5B_0000;
localparam [22:0] RV_SCRATCH = 23'h40_0000;

integer errors = 0;
integer seed = 1, seed_rv = 2, seed_ad = 3;

// Reference memory. CPU addresses are generated with a[20:18] = 000 or 111
// in the Arcade Card window; the CD window ignores a[20:18] (aliases).
reg [7:0] refm [0:(1<<20)-1];
function [19:0] ridx;
    input [21:0] a;
    ridx = a[21] ? {2'b10, a[17:0]} : {1'b0, a[20], a[17:0]};
endfunction
integer i;
initial for (i = 0; i < (1<<20); i = i + 1) refm[i] = 8'h00;

// stats
integer rd_cycles = 0, rd_stalled = 0, rd_stall_clks = 0;
integer wr_cycles = 0, wr_stalled = 0, wr_stall_clks = 0;
integer last_stall;

// The posted write queue holds two entries and must never overflow.
integer pf_issued = 0, pf_killed = 0;
`ifndef BASELINE
always @(posedge clk) begin
    if (resetn && mem.cdc_new_wr && mem.cdw_valid && mem.cdw2_valid && !mem.cdw_take) begin
        $display("FAIL CD write queue overflow at %0t", $time);
        errors = errors + 1;
    end
    if (resetn && mem.cdp_take)
        pf_issued = pf_issued + 1;
    if (resetn && mem.cdc_done_pf && mem.cdp_kill)
        pf_killed = pf_killed + 1;
end
`endif

// One HuC6280 bus cycle. The address changes one clock after CPU_CE is
// registered; WAIT_N is sampled four clocks later (CPU_CLK_CNT = 5) and read
// data is latched on the clock after that.
localparam C_IDLE = 0, C_READ = 1, C_WRITE = 2;
reg        last_wr = 0;
reg [21:0] last_wr_addr;
task bus_cycle;
    input integer kind;
    input [21:0] a;
    input [7:0] d;
    integer k;
    reg [7:0] exp;
    begin
        // The HuC6280 only runs back-to-back write cycles for stack pushes
        // (SP--), so a second write to one address always follows another
        // cycle (opcode fetch, or the idle cycle of a read-modify-write).
        if (kind == C_WRITE && last_wr && last_wr_addr == a) begin
            @(negedge clk);
            cd_rd = 0;
            cd_wr = 0;
            repeat (5) @(negedge clk);
        end
        last_wr = kind == C_WRITE;
        last_wr_addr = a;
        @(negedge clk);
        cd_addr = a;
        cd_din  = d;
        cd_rd   = kind == C_READ;
        cd_wr   = kind == C_WRITE;
        if (kind == C_WRITE)
            refm[ridx(a)] = d;
        exp = refm[ridx(a)];
        repeat (4) @(negedge clk);
        k = 0;
        while (!cd_rdy) begin
            @(negedge clk);
            k = k + 1;
            if (k > 4000)
                $fatal(1, "CPU stalled on %h at %0t", a, $time);
        end
        @(negedge clk);
        last_stall = k;
        if (kind == C_READ) begin
            rd_cycles = rd_cycles + 1;
            if (k) begin
                rd_stalled = rd_stalled + 1;
                rd_stall_clks = rd_stall_clks + k;
            end
            if (cd_dout !== exp) begin
                $display("FAIL read %h: got %h, expected %h at %0t", a, cd_dout, exp, $time);
                errors = errors + 1;
            end
        end else if (kind == C_WRITE) begin
            wr_cycles = wr_cycles + 1;
            if (k) begin
                wr_stalled = wr_stalled + 1;
                wr_stall_clks = wr_stall_clks + k;
            end
        end
    end
endtask

task idle_cycle;
    begin
        bus_cycle(C_IDLE, $random(seed), 8'h00);
    end
endtask

// PicoRV32-style request: mem_valid held until mem_ready.
task automatic rv_access;
    input [22:0] a;
    input [31:0] wd;
    input [3:0] ws;
    output [31:0] rd;
    reg ok;
    integer t;
    begin
        @(negedge clk);
        rv_addr = a;
        rv_wdata = wd;
        rv_wstrb = ws;
        rv_valid = 1;
        ok = 0;
        t = 0;
        while (!ok) begin
            @(posedge clk);
            #1 ok = rv_ready;
            t = t + 1;
            if (t > 4000)
                $fatal(1, "PicoRV32 request %h stalled at %0t", a, $time);
        end
        rd = rv_rdata;
        rv_valid = 0;
    end
endtask

// background firmware traffic on its own scratch words
reg rv_bg = 0, rv_bg_busy = 0;
reg [31:0] rv_ref [0:255];
initial for (i = 0; i < 256; i = i + 1) rv_ref[i] = 32'd0;
initial begin : rv_bg_proc
    reg [31:0] d, rd;
    reg [7:0] w;
    reg [3:0] s;
    integer b;
    forever begin
        @(negedge clk);
        if (rv_bg) begin
            rv_bg_busy = 1;
            w = $random(seed_rv);
            if ({$random(seed_rv)} % 4 == 0) begin
                d = $random(seed_rv);
                s = $random(seed_rv);
                if (s == 0) s = 4'hf;
                rv_access(RV_SCRATCH + {w, 2'b00}, d, s, rd);
                for (b = 0; b < 4; b = b + 1)
                    if (s[b]) rv_ref[w][b*8 +: 8] = d[b*8 +: 8];
            end else begin
                rv_access(RV_SCRATCH + {w, 2'b00}, 32'd0, 4'd0, rd);
                if (rd !== rv_ref[w]) begin
                    $display("FAIL RV read %h: got %h, expected %h", w, rd, rv_ref[w]);
                    errors = errors + 1;
                end
            end
            rv_bg_busy = 0;
            repeat ({$random(seed_rv)} % 8) @(negedge clk);
        end
    end
end

task rv_pause;
    begin
        rv_bg = 0;
        @(posedge clk);
        wait (!rv_bg_busy);
    end
endtask

// background ADPCM nibble traffic (outside the checked memory)
reg ad_bg = 0;
initial begin : ad_bg_proc
    forever begin
        repeat (20 + {$random(seed_ad)} % 200) @(negedge clk);
        if (ad_bg) begin
            adram_addr = $random(seed_ad);
            if ({$random(seed_ad)} % 3 == 0) begin
                adram_addr[0] = 0;
                adram_din = $random(seed_ad);
                adram_we = 1;
                adram_clken = 1;
                @(negedge clk);
                adram_addr[0] = 1;
                adram_din = $random(seed_ad);
                @(negedge clk);
                adram_we = 0;
                adram_clken = 0;
            end else begin
                adram_rd = 1;
                @(negedge clk);
                adram_rd = 0;
            end
        end
    end
end

function [22:0] phys;
    input [21:0] a;
    phys = a[21] ? CDRAM_BASE + {5'd0, a[17:0]} : {2'b01, a[20:0]};
endfunction

task check_fw_word;
    input [21:0] a;
    input [31:0] got;
    reg [21:0] w;
    integer b;
    begin
        w = {a[21:2], 2'b00};
        for (b = 0; b < 4; b = b + 1)
            if (got[b*8 +: 8] !== refm[ridx(w + b)]) begin
                $display("FAIL firmware read %h+%0d: got %h, expected %h",
                         w, b, got[b*8 +: 8], refm[ridx(w + b)]);
                errors = errors + 1;
            end
    end
endtask

// A firmware read issued while a CPU write is still queued must see it.
task directed_fw_order;
    input [21:0] a;
    input [7:0] v;
    reg [31:0] rd;
    reg ok;
    integer k2;
    begin
        fork
            bus_cycle(C_WRITE, a, v);
            begin
                @(negedge clk);
                rv_addr = RV_SCRATCH + 23'h100;
                rv_wstrb = 0;
                rv_valid = 1;
                ok = 0;
                k2 = 0;
                while (!ok) begin
                    @(posedge clk);
                    #1 ok = rv_ready;
                    k2 = k2 + 1;
                end
                // back-to-back request for the word just written
                rv_addr = {phys(a)} & ~23'd3;
                ok = 0;
                while (!ok) begin
                    @(posedge clk);
                    #1 ok = rv_ready;
                    k2 = k2 + 1;
                    if (k2 > 4000)
                        $fatal(1, "PicoRV32 request %h stalled at %0t", rv_addr, $time);
                end
                rd = rv_rdata;
                rv_valid = 0;
            end
        join
        check_fw_word(a, rd);
    end
endtask

// The stream buffer keeps the last read-ahead word next to the cache. A CPU
// write racing the read-ahead (swept over every clock phase) or a later
// firmware write must not leave it stale once the cache line has gone.
task directed_stream_buffer;
    integer r;
    reg [21:0] base, w, x;
    reg [31:0] rd, wd;
    begin
        for (r = 0; r < 24; r = r + 1) begin
            base = 22'h208000 + 22'h400 * r;
            w = base + 4 + (r % 4);
            x = w ^ (22'h1 << (CIDX + 2));       // same cache index
            bus_cycle(C_READ, base, 8'h00);
            repeat (r) @(negedge clk);
            bus_cycle(C_WRITE, w, 8'h40 + r);
            bus_cycle(C_READ, w, 8'h00);
            bus_cycle(C_READ, x, 8'h00);
            bus_cycle(C_READ, w, 8'h00);

            base = base + 22'h40;
            w = base + 4;
            x = w ^ (22'h1 << (CIDX + 2));
            bus_cycle(C_READ, base, 8'h00);
            repeat (4 + r) @(negedge clk);
            wd = {8'h11, 8'h22, 8'h33, r[7:0]};
            rv_access(phys(w), wd, 4'b0001 << (r % 4), rd);
            refm[ridx(w + (r % 4))] = wd[(r % 4)*8 +: 8];
            bus_cycle(C_READ, w + (r % 4), 8'h00);
            bus_cycle(C_READ, x, 8'h00);
            bus_cycle(C_READ, w + (r % 4), 8'h00);
        end
    end
endtask

// address generator: a few hot regions in both windows, CD aliases
reg [17:0] hot_base [0:3];
initial begin
    hot_base[0] = 18'h00000;
    hot_base[1] = 18'h00100;
    hot_base[2] = 18'h10000;
    hot_base[3] = 18'h3ff80;
end
function [21:0] pick;
    input integer r0, r1, r2, r3;
    reg [17:0] off;
    reg [2:0] al;
    begin
        off = hot_base[r0 % 4] + (r1 % 128);
        al = r3;
        if (r2 % 2)
            pick = {1'b1, al, off};
        else
            pick = {1'b0, (r3 % 2) ? 3'b111 : 3'b000, off};
    end
endfunction
function [21:0] addr_add;
    input [21:0] a;
    input [17:0] n;
    addr_add = {a[21:18], a[17:0] + n};
endfunction

reg [21:0] a0, a1;
reg [31:0] rd, wd;
integer step, op, n, k, j;
integer p_rd_stalled, p_rd_clks, p_wr_stalled, p_wr_clks;

task perf_begin;
    begin
        p_rd_stalled = rd_stalled; p_rd_clks = rd_stall_clks;
        p_wr_stalled = wr_stalled; p_wr_clks = wr_stall_clks;
    end
endtask
task perf_end;
    input [8*40-1:0] name;
    begin
        $display("%0s: reads stalled %0d (%0d clk), writes stalled %0d (%0d clk)",
                 name, rd_stalled - p_rd_stalled, rd_stall_clks - p_rd_clks,
                 wr_stalled - p_wr_stalled, wr_stall_clks - p_wr_clks);
    end
endtask

integer seq_rd_stalls, iso_wr_stalls;

initial begin
    if ($value$plusargs("seed=%d", seed)) begin
        seed_rv = seed + 1;
        seed_ad = seed + 2;
    end
    #100;
    resetn = 1;
    wait (init_done);
    repeat (2 << CIDX) @(posedge clk);  // cache clear sweep

    // ---- wait-state profile (no competing traffic) ----
    perf_begin;
    for (k = 0; k < 64; k = k + 1)
        bus_cycle(C_READ, 22'h220000 + k, 8'h00);
    perf_end("64 sequential reads");
    seq_rd_stalls = rd_stalled - p_rd_stalled;

    perf_begin;
    for (k = 0; k < 64; k = k + 1) begin
        bus_cycle(C_READ, 22'h048000 + k, 8'h00);
        idle_cycle;
    end
    perf_end("64 sequential reads + idle");

    perf_begin;
    for (k = 0; k < 32; k = k + 1) begin
        bus_cycle(C_WRITE, 22'h221000 + 7 * k, k);
        idle_cycle;
        idle_cycle;
    end
    perf_end("32 isolated writes");
    iso_wr_stalls = wr_stalled - p_wr_stalled;

    perf_begin;
    for (k = 0; k < 16; k = k + 1)
        bus_cycle(C_WRITE, 22'h2221ff - k, k);
    perf_end("16 back-to-back writes");

    perf_begin;
    for (k = 0; k < 64; k = k + 1) begin
        bus_cycle(C_READ, 22'h223000 + k, 8'h00);
        bus_cycle(C_WRITE, 22'h224000 + k, refm[ridx(22'h223000 + k)]);
        for (j = 0; j < 4; j = j + 1) idle_cycle;
    end
    perf_end("64-byte TII copy");

    // ---- directed ordering checks ----
    directed_fw_order(22'h200040, 8'hA5);
    directed_fw_order(22'h300041, 8'h5A);
    directed_fw_order(22'h000082, 8'hC3);
    directed_stream_buffer;
    // a write into the word being read ahead kills that read-ahead
    for (k = 0; k < 8; k = k + 1) begin
        a0 = 22'h230000 + 64 * k;
        bus_cycle(C_READ, a0, 8'h00);
        for (j = 0; j < k % 4; j = j + 1) idle_cycle;
        bus_cycle(C_WRITE, a0 + 4 + (k % 4), 8'h80 + k);
        for (j = 0; j < 8; j = j + 1) bus_cycle(C_READ, a0 + j, 8'h00);
    end

    // ---- randomized coherence with competing traffic ----
    rv_bg = 1;
    ad_bg = 1;
    for (step = 0; step < STEPS; step = step + 1) begin
        op = {$random(seed)} % 100;
        a0 = pick($random(seed) & 32'h7fffffff, $random(seed) & 32'h7fffffff,
                  $random(seed) & 32'h7fffffff, $random(seed) & 32'h7fffffff);
        if (op < 25) begin                       // code / data stream
            n = 4 + {$random(seed)} % 24;
            for (k = 0; k < n; k = k + 1) begin
                bus_cycle(C_READ, addr_add(a0, k), 8'h00);
                if ({$random(seed)} % 4 == 0) idle_cycle;
            end
        end else if (op < 35) begin              // stream with writes ahead of it
            n = 4 + {$random(seed)} % 16;
            for (k = 0; k < n; k = k + 1) begin
                bus_cycle(C_READ, addr_add(a0, k), 8'h00);
                if ({$random(seed)} % 3 == 0)
                    bus_cycle(C_WRITE, addr_add(a0, k + 1 + {$random(seed)} % 8), $random(seed));
            end
        end else if (op < 47) begin
            bus_cycle(C_READ, a0, 8'h00);
        end else if (op < 59) begin
            bus_cycle(C_WRITE, a0, $random(seed));
        end else if (op < 66) begin              // stack pushes
            n = 2 + {$random(seed)} % 2;
            for (k = 0; k < n; k = k + 1)
                bus_cycle(C_WRITE, {a0[21:18], a0[17:0] - k[17:0]}, $random(seed));
        end else if (op < 72) begin              // read-modify-write
            bus_cycle(C_READ, a0, 8'h00);
            bus_cycle(C_READ, a0, 8'h00);
            bus_cycle(C_WRITE, a0, refm[ridx(a0)] + 8'd1);
        end else if (op < 80) begin              // write, then read it back
            bus_cycle(C_WRITE, a0, $random(seed));
            for (j = 0; j < {$random(seed)} % 3; j = j + 1) idle_cycle;
            bus_cycle(C_READ, a0, 8'h00);
            if ({$random(seed)} % 2) bus_cycle(C_READ, a0 ^ 22'h1, 8'h00);
        end else if (op < 88) begin              // block transfer
            a1 = pick($random(seed) & 32'h7fffffff, $random(seed) & 32'h7fffffff,
                      $random(seed) & 32'h7fffffff, $random(seed) & 32'h7fffffff);
            n = 2 + {$random(seed)} % 16;
            for (k = 0; k < n; k = k + 1) begin
                bus_cycle(C_READ, addr_add(a0, k), 8'h00);
                bus_cycle(C_WRITE, addr_add(a1, k), refm[ridx(addr_add(a0, k))]);
                for (j = 0; j < {$random(seed)} % 5; j = j + 1) idle_cycle;
            end
        end else if (op < 94) begin
            n = 1 + {$random(seed)} % 10;
            for (k = 0; k < n; k = k + 1) idle_cycle;
        end else if (op < 98) begin              // firmware access to CD RAM
            a0[21] = 1'b1;
            bus_cycle(C_WRITE, a0, $random(seed));
            rv_pause;
            rv_access(phys(a0) & ~23'd3, 32'd0, 4'd0, rd);
            check_fw_word(a0, rd);
            a1 = {a0[21:2], 2'b00};
            j = $random(seed);
            if (j[3:0] == 0) j[3:0] = 4'hf;
            wd = $random(seed);
            rv_access(phys(a1), wd, j[3:0], rd);
            for (k = 0; k < 4; k = k + 1)
                if (j[k]) refm[ridx(a1 + k)] = wd[k*8 +: 8];
            rv_bg = 1;
        end else begin                           // reload: cache flush
            rv_pause;
            @(negedge clk);
            ld_active = 1;
            repeat (20) @(negedge clk);
            ld_active = 0;
            repeat (2 << CIDX) @(posedge clk);
            rv_bg = 1;
        end
    end
    rv_pause;
    ad_bg = 0;

    // final sweep of every hot location through the CPU path
    for (k = 0; k < 4; k = k + 1)
        for (j = 0; j < 128; j = j + 1) begin
            bus_cycle(C_READ, {1'b1, 3'b010, hot_base[k] + j[17:0]}, 8'h00);
            bus_cycle(C_READ, {1'b0, 3'b000, hot_base[k] + j[17:0]}, 8'h00);
            bus_cycle(C_READ, {1'b0, 3'b111, hot_base[k] + j[17:0]}, 8'h00);
        end

    $display("reads %0d (stalled %0d, %0d clk), writes %0d (stalled %0d, %0d clk)",
             rd_cycles, rd_stalled, rd_stall_clks, wr_cycles, wr_stalled, wr_stall_clks);
    $display("read-ahead: %0d issued, %0d killed", pf_issued, pf_killed);
`ifndef BASELINE
    if (seq_rd_stalls > 2) begin
        $display("FAIL sequential reads stalled %0d times", seq_rd_stalls);
        errors = errors + 1;
    end
    if (iso_wr_stalls != 0) begin
        $display("FAIL isolated writes stalled %0d times", iso_wr_stalls);
        errors = errors + 1;
    end
`endif
    $display("CD RAM stream: %0d errors", errors);
    if (errors) $fatal(1, "CD RAM stream mismatch");
    $display("\n*** tb_cdram_stream PASSED ***");
    $finish;
end

initial begin
    #100000000;
    $fatal(1, "CD RAM stream timeout");
end
endmodule
