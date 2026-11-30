// Three-channel SDRAM scheduler for the Tang Nano 20K PC Engine port.
//
// The 8 MiB memory is partitioned by physical SDRAM bank:
//   banks 0-1: HuCard ROM and loader writes
//   bank 2:    PicoRV32 firmware/data, ADPCM RAM, CD scratch RAM
//   VDC1 VRAM: last 64 KiB of bank 2 by default, bank 1 in SGX
//   bank 3:    VDC0 VRAM (last 64 KiB, 0x7f0000-0x7fffff)
//
// The fixed eight-cycle schedule is derived from SNESTang's Nano 20K
// controller. At 86.4 MHz it completes one VRAM access per fastest PCE pixel
// period. VDC1 has priority over PicoRV32 on their shared channel.

module pce_sdram_ctrl_3ch #(
    parameter FREQ = 86_400_000,
    // log2 of the CD RAM cache line count (one 32-bit word per line);
    // 12 = 16 KiB data in 10 BSRAM blocks, below 8 uses distributed RAM
    parameter CDRAM_CACHE_IDX = 12,
    // SGX cannot tolerate urgent refresh stealing a VDC fetch slot.
    parameter SGX_REFRESH_GUARD = 0,
    parameter RV_PRIORITY = 0,
    parameter FIXED_READ_CAPTURE = 0,
    parameter RV_READ_WRITE_GUARD = FIXED_READ_CAPTURE,
    parameter [1:0] VDC1_BANK = 2'd2
) (
    input  wire        clk,
    input  wire        clk_mem,
    input  wire        clk_sdram,
    input  wire        clkref,
    input  wire        refresh_window,
    input  wire        resetn,

    output wire        O_sdram_clk,
    output wire        O_sdram_cke,
    output wire        O_sdram_cs_n,
    output wire        O_sdram_cas_n,
    output wire        O_sdram_ras_n,
    output wire        O_sdram_wen_n,
    inout  wire [31:0] IO_sdram_dq,
    output wire [10:0] O_sdram_addr,
    output wire [1:0]  O_sdram_ba,
    output wire [3:0]  O_sdram_dqm,
    input  wire        ld_wr,
    input  wire [22:0] ld_addr,
    input  wire [7:0]  ld_data,
    output wire        ld_busy,
    output wire        ld_idle,
    input  wire        ld_active,

    input  wire        rom_rd,
    input  wire [21:0] rom_a,
    input  wire [22:0] rom_offset,
    output wire [7:0]  rom_do,
    output wire        rom_rdy,
    input  wire [15:0] vram_addr,
    input  wire [15:0] vram_din,
    output wire [15:0] vram_dout,
    input  wire        vram_rd,
    input  wire        vram_we,

    input  wire [15:0] vram1_addr,
    input  wire [15:0] vram1_din,
    output wire [15:0] vram1_dout,
    input  wire        vram1_rd,
    input  wire        vram1_we,

    input  wire        rv_valid,
    output reg         rv_ready,
    input  wire [22:0] rv_addr,
    input  wire [31:0] rv_wdata,
    input  wire [3:0]  rv_wstrb,
    output reg  [31:0] rv_rdata,

    // CD-ROM^2 scratch RAM shares the PicoRV32 channel; the CPU-side request
    // is prioritized while firmware accesses wait for the same SDRAM slot.
    input  wire        cdram_rd,
    input  wire        cdram_wr,
    input  wire [21:0] cdram_addr,
    input  wire [7:0]  cdram_din,
    output wire [7:0]  cdram_dout,
    output wire        cdram_rdy,

    input  wire [16:0] adram_addr,
    input  wire [3:0]  adram_din,
    output wire [3:0] adram_dout,
    input  wire        adram_we,
    input  wire        adram_rd,
    input  wire        adram_clken,

    output reg         init_done,

    // Largest pending refresh debt since reset.
    output wire [7:0]  refresh_gap_dbg,
    output wire [15:0] rv_scheduler_dbg,
    output wire [15:0] loader_host_dbg,
    output wire [63:0] rv_capture_dbg,
    output wire [127:0] rv_bus_dbg
);

wire [7:0] refresh_gap_mem;
wire [15:0] scheduler_dbg_mem;
reg [15:0] scheduler_dbg_sync0;
reg [15:0] scheduler_dbg_sync1;
always @(posedge clk) begin
    scheduler_dbg_sync0 <= scheduler_dbg_mem;
    scheduler_dbg_sync1 <= scheduler_dbg_sync0;
end
assign rv_scheduler_dbg = scheduler_dbg_sync1;
wire [5:0] host_phase_dbg_mem;
reg [5:0] host_phase_dbg_sync0;
reg [5:0] host_phase_dbg_sync1;
always @(posedge clk) begin
    host_phase_dbg_sync0 <= host_phase_dbg_mem;
    host_phase_dbg_sync1 <= host_phase_dbg_sync0;
end
assign loader_host_dbg = {host_phase_dbg_sync1, host_kind, host_busy,
                          wr_pending, host_we, host_req, host_ack_sync[1],
                          ld_active, ld_wr, ld_idle};
reg  [7:0] refresh_gap_sync0;
reg  [7:0] refresh_gap_sync1;
always @(posedge clk) begin
    refresh_gap_sync0 <= refresh_gap_mem;
    refresh_gap_sync1 <= refresh_gap_sync0;
end
assign refresh_gap_dbg = refresh_gap_sync1;

// -------------------------------------------------------------------------
// 16-bit host port: loader writes and cached HuCard reads
// -------------------------------------------------------------------------
wire init_done_mem;
reg [1:0] init_done_mem_sync;
always @(posedge clk) begin
    if (!resetn)
        init_done_mem_sync <= 2'b00;
    else
        init_done_mem_sync <= {init_done_mem_sync[0], init_done_mem};
end

// Console requests are registered first: the CPU address decode feeding them
// is too long to also reach the cache compare within one clk_sys cycle, and
// the CPU only samples WAIT_N five clocks after changing its address.
reg         rom_rd_q;
reg  [21:0] rom_a_q;
reg         cdram_rd_q, cdram_wr_q;
reg  [21:0] cdram_addr_q;
reg  [7:0]  cdram_din_q;
always @(posedge clk) begin
    rom_a_q      <= rom_a;
    cdram_addr_q <= cdram_addr;
    cdram_din_q  <= cdram_din;
    if (!resetn) begin
        rom_rd_q   <= 1'b0;
        cdram_rd_q <= 1'b0;
        cdram_wr_q <= 1'b0;
    end else begin
        rom_rd_q   <= rom_rd;
        cdram_rd_q <= cdram_rd;
        cdram_wr_q <= cdram_wr;
    end
end

wire [22:0] rom_addr_eff = {1'b0, rom_a_q} + rom_offset;

reg         host_req;
wire        host_ack;
reg  [22:0] host_addr;
reg  [15:0] host_din;
reg  [1:0]  host_ds;
reg         host_we;
wire [15:0] host_dout;

reg [1:0] host_ack_sync;
reg       host_ack_seen;
wire      host_busy = host_req != host_ack_sync[1];

localparam HOST_NONE   = 2'd0;
localparam HOST_LOADER = 2'd1;
localparam HOST_ROM    = 2'd2;
reg [1:0] host_kind;

reg         wr_pending;
reg  [22:0] wr_addr;
reg  [7:0]  wr_data;

reg         rom_pending;
reg  [22:0] rom_addr_r;
reg  [7:0]  rom_do_r;

// HuCard read cache: ROM_LINES direct-mapped lines of one 32-bit SDRAM word
// (the host read returns all 32 bits). The previous single 16-bit word made
// every second sequential opcode byte a miss of ~9 CPU wait clocks; with a
// whole word per fill plus a next-line prefetch issued on idle host slots,
// straight-line code and table reads run almost wait-free.
localparam ROM_IDX_W = 3;
localparam ROM_LINES = 1 << ROM_IDX_W;
localparam ROM_TAG_W = 21 - ROM_IDX_W;
wire [31:0] host_dout32;
reg  [ROM_LINES-1:0] rc_valid;
reg  [ROM_TAG_W-1:0] rc_tag  [0:ROM_LINES-1];
reg  [31:0]          rc_data [0:ROM_LINES-1];

wire [20:0] rom_line     = rom_addr_eff[22:2];
wire [ROM_IDX_W-1:0] rom_idx = rom_line[ROM_IDX_W-1:0];
wire [31:0] rom_word     = rc_data[rom_idx];
wire cache_hit = rc_valid[rom_idx] && rc_tag[rom_idx] == rom_line[20:ROM_IDX_W];
wire [7:0] cache_byte    = rom_word >> {rom_addr_eff[1:0], 3'b000};

// pending demand read: the line may have been filled meanwhile (prefetch)
wire [20:0] pend_line    = rom_addr_r[22:2];
wire [ROM_IDX_W-1:0] pend_idx = pend_line[ROM_IDX_W-1:0];
wire [31:0] pend_word    = rc_data[pend_idx];
wire pend_hit = rc_valid[pend_idx] && rc_tag[pend_idx] == pend_line[20:ROM_IDX_W];

reg  [20:0] fill_line;    // line address of the read in flight
reg         fill_kill;    // a reload started while it was in flight
reg  [20:0] pf_line;      // next line to prefetch
reg         pf_want;
wire [ROM_IDX_W-1:0] pf_idx = pf_line[ROM_IDX_W-1:0];
wire pf_present = rc_valid[pf_idx] && rc_tag[pf_idx] == pf_line[20:ROM_IDX_W];

assign rom_do  = rom_do_r;
assign rom_rdy = ~rom_pending;
assign ld_busy = wr_pending;
assign ld_idle = !ld_wr && !wr_pending &&
                 !(host_busy && host_kind == HOST_LOADER);

always @(posedge clk) begin
    if (!resetn) begin
        host_req      <= 1'b0;
        host_ack_sync <= 2'b00;
        host_ack_seen <= 1'b0;
        host_addr     <= 23'd0;
        host_din      <= 16'd0;
        host_ds       <= 2'b00;
        host_we       <= 1'b0;
        host_kind     <= HOST_NONE;
        wr_pending    <= 1'b0;
        rom_pending   <= 1'b0;
        rom_addr_r    <= 23'h7fffff;
        rom_do_r      <= 8'hff;
        rc_valid      <= {ROM_LINES{1'b0}};
        fill_line     <= 21'd0;
        fill_kill     <= 1'b0;
        pf_line       <= 21'd0;
        pf_want       <= 1'b0;
        init_done     <= 1'b0;
    end else begin
        host_ack_sync <= {host_ack_sync[0], host_ack};
        init_done     <= init_done_mem_sync[1];

        if (ld_wr && !wr_pending) begin
            wr_pending <= 1'b1;
            wr_addr    <= ld_addr;
            wr_data    <= ld_data;
        end

        // A reload in progress invalidates everything the ROM read path
        // knows about. Clearing the cache alone is not enough: rom_addr_r
        // is only reset to its sentinel at power-on, so if the very first
        // address the CPU fetches after the reloaded game's reset happens to
        // equal the last address read by the *previous* game (very likely
        // for bank-switched HuCards such as SF2, whose reset/IRQ vectors sit
        // at bank-relative addresses that can coincide across loads), the
        // `rom_addr_r != rom_addr_eff` guard below stays false and the CPU
        // silently gets served the stale `rom_do_r` byte instead of ever
        // issuing a fresh SDRAM read. Forcing rom_addr_r back to its
        // impossible sentinel (and dropping any pending request left over
        // from the previous game) guarantees the first post-reload access
        // always misses and re-fetches. A read in flight during the reload
        // never becomes a valid line (fill_kill).
        if (ld_active) begin
            rc_valid    <= {ROM_LINES{1'b0}};
            rom_addr_r  <= 23'h7fffff;
            rom_pending <= 1'b0;
            pf_want     <= 1'b0;
            fill_kill   <= 1'b1;
        end

        if (rom_rd_q && !rom_pending && rom_addr_r != rom_addr_eff) begin
            rom_addr_r <= rom_addr_eff;
            if (cache_hit)
                rom_do_r <= cache_byte;
            else
                rom_pending <= 1'b1;
            if (!ld_active) begin
                pf_line <= rom_line + 21'd1;
                pf_want <= 1'b1;
            end
        end else if (rom_pending && pend_hit) begin
            // filled meanwhile by a prefetch
            rom_do_r    <= pend_word >> {rom_addr_r[1:0], 3'b000};
            rom_pending <= 1'b0;
        end else if (pf_want && pf_present) begin
            pf_want <= 1'b0;
        end

        if (host_ack_sync[1] != host_ack_seen) begin
            host_ack_seen <= host_ack_sync[1];
            if (host_kind == HOST_ROM) begin
                if (!fill_kill && !ld_active)
                    rc_valid[fill_line[ROM_IDX_W-1:0]] <= 1'b1;
                if (rom_pending && pend_line == fill_line && !fill_kill) begin
                    rom_do_r    <= host_dout32 >> {rom_addr_r[1:0], 3'b000};
                    rom_pending <= 1'b0;
                end
            end
            host_kind <= HOST_NONE;
        end

        if (init_done && !host_busy) begin
            if (wr_pending) begin
                host_addr  <= wr_addr;
                host_din   <= {wr_data, wr_data};
                host_ds    <= wr_addr[0] ? 2'b10 : 2'b01;
                host_we    <= 1'b1;
                host_kind  <= HOST_LOADER;
                host_req   <= ~host_req;
                wr_pending <= 1'b0;
            end else if (host_kind == HOST_NONE &&
                         ((rom_pending && !pend_hit) ||
                          (pf_want && !pf_present && !ld_active))) begin
                // demand miss first, otherwise prefetch the next line
                if (rom_pending && !pend_hit) begin
                    fill_line <= pend_line;
                    host_addr <= {pend_line, 2'b00};
                    rc_valid[pend_idx] <= 1'b0;
                end else begin
                    fill_line <= pf_line;
                    host_addr <= {pf_line, 2'b00};
                    rc_valid[pf_idx] <= 1'b0;
                    pf_want   <= 1'b0;
                end
                fill_kill <= ld_active;
                host_din  <= 16'd0;
                host_ds   <= 2'b11;
                host_we   <= 1'b0;
                host_kind <= HOST_ROM;
                host_req  <= ~host_req;
            end
        end
    end
end
// line storage (no reset: guarded by rc_valid)
always @(posedge clk) begin
    if (host_ack_sync[1] != host_ack_seen && host_kind == HOST_ROM) begin
        rc_tag[fill_line[ROM_IDX_W-1:0]]  <= fill_line[20:ROM_IDX_W];
        rc_data[fill_line[ROM_IDX_W-1:0]] <= host_dout32;
    end
end

// -------------------------------------------------------------------------
// PicoRV32: one native 32-bit SDRAM transaction per bus request.
// -------------------------------------------------------------------------
localparam [22:0] CDRAM_BASE = 23'h5B_0000;  // reserved upper 256 KiB of bank 2
localparam [22:0] ADRAM_BASE = 23'h5A_0000;  // 64 KiB before CD scratch RAM

// CD RAM requests (see the CD RAM cache section below). CPU writes are posted
// to a two-entry queue and only stall when it is full; reads stall only on a
// miss that the cache, the stream buffer and the read-ahead cannot cover.
reg         cdr_pending;   // demand read miss waiting for its SDRAM word
reg         cdr_merge;     // ... carried by the read-ahead already in flight
reg  [21:0] cdram_addr_r;  // last CPU read address
reg  [7:0]  cdram_dout_r;
reg         cdw_valid, cdw2_valid;
reg  [21:0] cdw_addr, cdw2_addr;
reg  [7:0]  cdw_data, cdw2_data;
reg         cdp_queued;    // sequential read-ahead waiting for a free slot
reg         cdp_busy;      // read-ahead in flight
reg         cdp_kill;      // in-flight read-ahead overtaken by a CPU write
reg  [19:0] cdp_key;
wire        cdram_complete;
wire [31:0] cdram_complete_dout;

assign cdram_dout = cdram_dout_r;
assign cdram_rdy  = !cdr_pending && !cdw2_valid;

// CD RAM word key: bit 19 selects the CD-ROM^2 window, the rest is the SDRAM
// word, so both CPU-side aliases of a word share one key.
function [19:0] cdc_key;
    input [21:0] a;
    cdc_key = a[21] ? {1'b1, 3'b000, a[17:2]} : {1'b0, a[20:2]};
endfunction

function [22:0] cdc_word_addr;
    input [19:0] k;
    cdc_word_addr = k[19] ? CDRAM_BASE + {5'd0, k[15:0], 2'b00} :
                            {2'b01, k[18:0], 2'b00};
endfunction

function [19:0] cdc_next;
    input [19:0] k;
    cdc_next = k[19] ? {4'b1000, k[15:0] + 16'd1} : {1'b0, k[18:0] + 19'd1};
endfunction

function [7:0] cdc_byte;
    input [31:0] w;
    input [1:0]  sel;
    case (sel)
        2'd0:    cdc_byte = w[7:0];
        2'd1:    cdc_byte = w[15:8];
        2'd2:    cdc_byte = w[23:16];
        default: cdc_byte = w[31:24];
    endcase
endfunction

reg  [3:0]  adram_high_nibble;
reg         adram_wr_pending, adram_wr_queued;
reg  [15:0] adram_wr_addr, adram_queued_addr;
reg  [7:0]  adram_wr_byte, adram_queued_byte;
reg         adram_rd_pending;
reg  [13:0] adram_rd_tag;
reg         adram_cache_valid;
reg  [13:0] adram_cache_tag;
reg  [31:0] adram_cache_word;
wire        adram_cache_hit = adram_cache_valid &&
                              adram_cache_tag == adram_addr[16:3];
wire [2:0] adram_nibble_index = {adram_addr[2:1], ~adram_addr[0]};
assign adram_dout = adram_cache_hit ?
                    (adram_cache_word >> {adram_nibble_index, 2'b00}) : 4'd0;
wire adram_take_write = rv_state == RV_IDLE && init_done && adram_wr_pending;
wire adram_complete = rv_source_ad && rv_state == RV_WAIT &&
                      rv_mem_ack_sync[1] == rv_mem_req;

always @(posedge clk) begin
    if (!resetn) begin
        adram_high_nibble <= 4'd0;
        adram_wr_pending <= 1'b0;
        adram_wr_queued <= 1'b0;
        adram_wr_addr <= 16'd0;
        adram_queued_addr <= 16'd0;
        adram_wr_byte <= 8'd0;
        adram_queued_byte <= 8'd0;
        adram_rd_pending <= 1'b0;
        adram_rd_tag <= 14'd0;
        adram_cache_valid <= 1'b0;
        adram_cache_tag <= 14'd0;
        adram_cache_word <= 32'd0;
    end else begin
        if (adram_complete && !rv_mem_we) begin
            adram_cache_word <= rv_mem_dout;
            adram_cache_tag <= adram_rd_tag;
            adram_cache_valid <= 1'b1;
            adram_rd_pending <= 1'b0;
        end
        if (adram_complete && rv_mem_we)
            adram_cache_valid <= 1'b0;
        if (adram_rd && !adram_rd_pending && !adram_cache_hit) begin
            adram_rd_tag <= adram_addr[16:3];
            adram_rd_pending <= 1'b1;
        end

        if (adram_we && adram_clken && !adram_addr[0]) begin
            adram_high_nibble <= adram_din;
        end
        if (adram_take_write) begin
            if (adram_wr_queued) begin
                adram_wr_addr <= adram_queued_addr;
                adram_wr_byte <= adram_queued_byte;
                adram_wr_queued <= 1'b0;
            end else begin
                adram_wr_pending <= 1'b0;
            end
        end
        if (adram_we && adram_clken && adram_addr[0]) begin
            adram_cache_valid <= 1'b0;
            if (!adram_wr_pending || (adram_take_write && !adram_wr_queued)) begin
                adram_wr_pending <= 1'b1;
                adram_wr_addr <= adram_addr[16:1];
                adram_wr_byte <= {adram_high_nibble, adram_din};
            end else if (!adram_wr_queued || adram_take_write) begin
                adram_wr_queued <= 1'b1;
                adram_queued_addr <= adram_addr[16:1];
                adram_queued_byte <= {adram_high_nibble, adram_din};
            end
        end
    end
end

reg         rv_mem_req;
wire        rv_mem_ack;
reg  [22:0] rv_mem_addr;
reg  [31:0] rv_mem_din;
reg  [3:0]  rv_mem_ds;
reg         rv_mem_we;
wire [31:0] rv_mem_dout;
reg  [1:0]  rv_mem_ack_sync;
reg  [1:0]  rv_state;
reg         rv_source_cd;  // latches which requester owns the in-flight transfer
reg         rv_source_ad;
reg         rv_cd_pf;      // ... and whether a CD read is the read-ahead

assign cdram_complete = rv_source_cd && (rv_state == RV_WAIT) &&
                        (rv_mem_ack_sync[1] == rv_mem_req);
assign cdram_complete_dout = rv_mem_dout;

localparam RV_IDLE  = 2'd0;
localparam RV_WAIT  = 2'd1;
localparam RV_REPLY = 2'd2;

// Slot priority: ADPCM write, posted CD write, PicoRV32, CD demand read,
// ADPCM read, CD read-ahead. Posted CD writes go before PicoRV32 so firmware
// never observes CD RAM older than what the CPU has already written.
wire rv_slot  = rv_state == RV_IDLE && init_done && !adram_take_write;
wire cdw_take = rv_slot && cdw_valid;
wire rv_take  = rv_slot && !cdw_valid && rv_valid;
wire cdr_take = rv_slot && !cdw_valid && !rv_valid &&
                cdr_pending && !cdr_merge;
wire cdp_take = rv_slot && !cdw_valid && !rv_valid &&
                !(cdr_pending && !cdr_merge) && !adram_rd_pending && cdp_queued;
wire [19:0] cdc_key_r = cdc_key(cdram_addr_r);

always @(posedge clk) begin
    if (!resetn) begin
        rv_mem_req      <= 1'b0;
        rv_mem_ack_sync <= 2'b00;
        rv_mem_addr     <= 23'd0;
        rv_mem_din      <= 32'd0;
        rv_mem_ds       <= 4'd0;
        rv_mem_we       <= 1'b0;
        rv_rdata        <= 32'd0;
        rv_ready        <= 1'b0;
        rv_state        <= RV_IDLE;
        rv_source_cd    <= 1'b0;
        rv_source_ad    <= 1'b0;
        rv_cd_pf        <= 1'b0;
    end else begin
        rv_mem_ack_sync <= {rv_mem_ack_sync[0], rv_mem_ack};
        rv_ready <= 1'b0;

        case (rv_state)
            RV_IDLE: if (adram_take_write) begin
                rv_mem_addr  <= ADRAM_BASE + {7'd0, adram_wr_addr};
                rv_mem_din   <= {4{adram_wr_byte}};
                rv_mem_ds    <= 4'b0001 << adram_wr_addr[1:0];
                rv_mem_we    <= 1'b1;
                rv_mem_req   <= ~rv_mem_req;
                rv_state     <= RV_WAIT;
                rv_source_ad <= 1'b1;
                rv_source_cd <= 1'b0;
            end else if (cdw_take) begin
                rv_mem_addr  <= cdw_addr[21] ?
                                CDRAM_BASE + {5'd0, cdw_addr[17:0]} :
                                {2'b01, cdw_addr[20:0]};
                rv_mem_din   <= {4{cdw_data}};
                rv_mem_ds    <= 4'b0001 << cdw_addr[1:0];
                rv_mem_we    <= 1'b1;
                rv_mem_req   <= ~rv_mem_req;
                rv_state     <= RV_WAIT;
                rv_source_cd <= 1'b1;
                rv_source_ad <= 1'b0;
                rv_cd_pf     <= 1'b0;
            // PicoRV32 drops mem_valid between requests, so it cannot starve
            // the console; the reverse would stall SD reads and CD audio feed.
            end else if (rv_take) begin
                rv_mem_addr  <= {rv_addr[22:2], 2'b00};
                rv_mem_din   <= rv_wdata;
                rv_mem_ds    <= rv_wstrb;
                rv_mem_we    <= |rv_wstrb;
                rv_mem_req   <= ~rv_mem_req;
                rv_state     <= RV_WAIT;
                rv_source_cd <= 1'b0;
                rv_source_ad <= 1'b0;
            // CD reads fetch the whole SDRAM word for the cache line.
            end else if (cdr_take || cdp_take) begin
                rv_mem_addr  <= cdc_word_addr(cdr_take ? cdc_key_r : cdp_key);
                rv_mem_ds    <= 4'b1111;
                rv_mem_we    <= 1'b0;
                rv_mem_req   <= ~rv_mem_req;
                rv_state     <= RV_WAIT;
                rv_source_cd <= 1'b1;
                rv_source_ad <= 1'b0;
                rv_cd_pf     <= !cdr_take;
            end else if (init_done && adram_rd_pending) begin
                rv_mem_addr  <= ADRAM_BASE + {7'd0, adram_rd_tag, 2'b00};
                rv_mem_ds    <= 4'b1111;
                rv_mem_we    <= 1'b0;
                rv_mem_req   <= ~rv_mem_req;
                rv_state     <= RV_WAIT;
                rv_source_ad <= 1'b1;
                rv_source_cd <= 1'b0;
            end

            RV_WAIT: if (rv_mem_ack_sync[1] == rv_mem_req) begin
                if (rv_source_ad || rv_source_cd) begin
                    // CD and ADPCM completions are consumed through the
                    // combinational cdram_complete/adram_complete pulses.
                end else begin
                    if (!rv_mem_we)
                        rv_rdata <= rv_mem_dout;
                    rv_ready <= 1'b1;
                end
                rv_state <= RV_REPLY;
            end

            // PicoRV32 may keep mem_valid high for a back-to-back request.
            // The ready pulse marks the boundary, so accept the next request
            // on the following clock without waiting for mem_valid to fall.
            RV_REPLY: rv_state <= RV_IDLE;
            default: rv_state <= RV_IDLE;
        endcase
    end
end

// -------------------------------------------------------------------------
// CD RAM cache. Real CD-ROM^2 scratch RAM is plain SRAM; without a cache the
// CPU falls behind on the shared SDRAM channel and its vblank-timed VRAM
// writes spill into the active display. Direct-mapped, write-through, no
// write-allocate, keyed by the SDRAM word so CPU-side aliases stay coherent.
// The synchronous RAM lookup costs one clock: the decision lands 2 clocks
// after the CPU address change, still ahead of its WAIT_N sample at 5.
//
// SRAM never stalls the CPU, so the SDRAM round trip is hidden as far as
// coherence allows:
//  - writes are posted (two-entry queue; the CPU only waits when both are
//    taken) and update a cached line in place;
//  - a demand miss also queues a read-ahead of the next word, which fills
//    the cache and a one-word stream buffer. Consuming the buffered word
//    chains the next read-ahead, so straight-line code and sequential data
//    run from CD RAM without wait states after the first miss.
// Ordering: the PicoRV32 channel is serial and queued writes go out before
// any CD read, so a read can only return stale data if it was issued before
// a write to its word; that read-ahead is killed instead of filling.
// -------------------------------------------------------------------------
localparam CDC_IDX = CDRAM_CACHE_IDX;
localparam CDC_TAG = 20 - CDRAM_CACHE_IDX;
localparam [CDC_IDX-1:0] CDC_LAST = {CDC_IDX{1'b1}};

reg  [21:0] cdram_addr_q2, cdram_addr_q3;
reg  [7:0]  cdram_din_q2;
reg         cdram_rd_q2, cdram_rd_q3, cdram_wr_q2, cdram_wr_q3;
wire [19:0] cdc_key_q  = cdc_key(cdram_addr_q);
wire [19:0] cdc_key_q2 = cdc_key(cdram_addr_q2);
wire [CDC_IDX-1:0] cdc_rd_idx = cdc_key_q[CDC_IDX-1:0];

reg                cdc_clr_busy;
reg  [CDC_IDX-1:0] cdc_clr_idx;
// The lookup RAMs are read-first: a write in the lookup clock is invisible.
// Tag writes are forwarded so a CPU write right after a fill still hits.
reg                cdc_clr_bad, cdc_data_bad, cdc_tag_fwd;
reg  [CDC_TAG:0]   cdc_tag_fwd_data;
wire [CDC_TAG:0]   cdc_tag_q;
wire [31:0]        cdc_data_q;
wire [CDC_TAG:0]   cdc_tag_eff = cdc_tag_fwd ? cdc_tag_fwd_data : cdc_tag_q;

wire cdc_tag_match = !cdc_clr_bad && cdc_tag_eff[CDC_TAG] &&
                     cdc_tag_eff[CDC_TAG-1:0] == cdc_key_q2[19:CDC_IDX];
wire cdc_hit = cdc_tag_match && !cdc_tag_fwd && !cdc_data_bad;

// stream buffer: the last read-ahead word
reg         cdb_valid, cdb_used;
reg  [19:0] cdb_key;
reg  [31:0] cdb_data;
wire cdb_hit = cdb_valid && cdb_key == cdc_key_q2;

// New write: write-strobe rising edge, or an address change while it stays
// high (back-to-back pushes). New read: address change, mirroring the ROM
// channel, since the PCE CPU can hold the same read cycle for several clocks.
wire cdc_new_wr = cdram_wr_q2 &&
                  (!cdram_wr_q3 || cdram_addr_q2 != cdram_addr_q3);
wire cdc_new_rd = !cdr_pending && !cdc_new_wr && cdram_rd_q2 &&
                  (!cdram_rd_q3 || cdram_addr_q2 != cdram_addr_r);
wire cdc_wr_hit = cdc_new_wr && cdc_tag_match;

wire cdc_done    = cdram_complete && !rv_mem_we;
wire cdc_done_rd = cdc_done && !rv_cd_pf;
wire cdc_done_pf = cdc_done && rv_cd_pf;
wire cdp_match_q2 = cdp_busy && !cdp_kill && cdp_key == cdc_key_q2;
// the read-ahead word is (or will be) used right away: chain the next one
wire cdp_chain = (cdr_pending && cdr_merge) || (cdc_new_rd && cdp_match_q2);

// Firmware writes into the CD RAM window (save states, clears) bypass the CPU
// path, so drop the matching line when the RV request is accepted.
wire [22:0] cdc_rv_off = rv_addr - CDRAM_BASE;
wire [19:0] cdc_rv_key = {1'b1, 3'b000, cdc_rv_off[17:2]};
wire cdc_rv_inval = rv_take && (|rv_wstrb) && cdc_rv_off < 23'h04_0000;

// A CPU write owns the data port in its decision clock; demand fills cannot
// collide with one (the CPU is stalled), a read-ahead fill is dropped.
wire cdc_fill = !cdc_new_wr && !cdc_clr_busy && !cdc_rv_inval &&
                (cdc_done_rd || (cdc_done_pf && !cdp_kill));
wire [19:0] cdc_fill_key = rv_cd_pf ? cdp_key : cdc_key_r;

wire               cdc_tag_we    = cdc_clr_busy || cdc_rv_inval || cdc_fill;
wire [CDC_IDX-1:0] cdc_tag_waddr = cdc_clr_busy ? cdc_clr_idx :
                                   cdc_rv_inval ? cdc_rv_key[CDC_IDX-1:0] :
                                                  cdc_fill_key[CDC_IDX-1:0];
wire [CDC_TAG:0]   cdc_tag_wdata = cdc_fill ? {1'b1, cdc_fill_key[19:CDC_IDX]} :
                                              {(CDC_TAG+1){1'b0}};

wire [3:0]         cdc_data_we    = cdc_fill   ? 4'b1111 :
                                    cdc_wr_hit ? (4'b0001 << cdram_addr_q2[1:0]) :
                                                 4'b0000;
wire [CDC_IDX-1:0] cdc_data_waddr = cdc_fill ? cdc_fill_key[CDC_IDX-1:0] :
                                               cdc_key_q2[CDC_IDX-1:0];
wire [31:0]        cdc_data_wdata = cdc_fill ? cdram_complete_dout :
                                               {4{cdram_din_q2}};

pce_sdram_cdc_ram #(.AW(CDC_IDX), .DW(CDC_TAG + 1)) u_cdc_tag (
    .clk(clk), .we(cdc_tag_we), .waddr(cdc_tag_waddr), .wdata(cdc_tag_wdata),
    .raddr(cdc_rd_idx), .q(cdc_tag_q)
);

genvar cdc_lane;
generate
    for (cdc_lane = 0; cdc_lane < 4; cdc_lane = cdc_lane + 1) begin : g_cdc_data
        pce_sdram_cdc_ram #(.AW(CDC_IDX), .DW(8)) u_ram (
            .clk(clk), .we(cdc_data_we[cdc_lane]), .waddr(cdc_data_waddr),
            .wdata(cdc_data_wdata[cdc_lane*8 +: 8]),
            .raddr(cdc_rd_idx), .q(cdc_data_q[cdc_lane*8 +: 8])
        );
    end
endgenerate

always @(posedge clk) begin
    cdram_addr_q2    <= cdram_addr_q;
    cdram_addr_q3    <= cdram_addr_q2;
    cdram_din_q2     <= cdram_din_q;
    cdc_clr_bad      <= cdc_clr_busy;
    cdc_tag_fwd      <= cdc_tag_we && cdc_tag_waddr == cdc_rd_idx;
    cdc_tag_fwd_data <= cdc_tag_wdata;
    cdc_data_bad     <= (|cdc_data_we) && cdc_data_waddr == cdc_rd_idx;
    if (cdc_done_pf) begin
        cdb_key  <= cdp_key;
        cdb_data <= cdram_complete_dout;
    end
    if (!resetn) begin
        cdram_rd_q2  <= 1'b0;
        cdram_rd_q3  <= 1'b0;
        cdram_wr_q2  <= 1'b0;
        cdram_wr_q3  <= 1'b0;
        cdr_pending  <= 1'b0;
        cdr_merge    <= 1'b0;
        cdram_addr_r <= 22'd0;
        cdram_dout_r <= 8'hff;
        cdw_valid    <= 1'b0;
        cdw2_valid   <= 1'b0;
        cdw_addr     <= 22'd0;
        cdw2_addr    <= 22'd0;
        cdw_data     <= 8'd0;
        cdw2_data    <= 8'd0;
        cdp_queued   <= 1'b0;
        cdp_busy     <= 1'b0;
        cdp_kill     <= 1'b0;
        cdp_key      <= 20'd0;
        cdb_valid    <= 1'b0;
        cdb_used     <= 1'b0;
        cdc_clr_busy <= 1'b1;
        cdc_clr_idx  <= {CDC_IDX{1'b0}};
    end else begin
        cdram_rd_q2 <= cdram_rd_q;
        cdram_rd_q3 <= cdram_rd_q2;
        cdram_wr_q2 <= cdram_wr_q;
        cdram_wr_q3 <= cdram_wr_q2;

        // a reload may rewrite the Arcade Card area behind the cache
        if (ld_active) begin
            cdc_clr_busy <= 1'b1;
            cdc_clr_idx  <= {CDC_IDX{1'b0}};
        end else if (cdc_clr_busy) begin
            cdc_clr_idx <= cdc_clr_idx + 1'b1;
            if (cdc_clr_idx == CDC_LAST)
                cdc_clr_busy <= 1'b0;
        end

        // posted writes: the head entry is dispatched, the tail moves up
        if (cdw_take) begin
            cdw_valid  <= cdw2_valid;
            cdw_addr   <= cdw2_addr;
            cdw_data   <= cdw2_data;
            cdw2_valid <= 1'b0;
        end
        if (cdc_new_wr) begin
            if (!cdw_valid || (cdw_take && !cdw2_valid)) begin
                cdw_valid <= 1'b1;
                cdw_addr  <= cdram_addr_q2;
                cdw_data  <= cdram_din_q2;
            end else begin
                cdw2_valid <= 1'b1;
                cdw2_addr  <= cdram_addr_q2;
                cdw2_data  <= cdram_din_q2;
            end
        end

        // demand reads
        if (cdc_done_rd) begin
            cdr_pending  <= 1'b0;
            cdram_dout_r <= cdc_byte(cdram_complete_dout, cdram_addr_r[1:0]);
        end
        if (cdc_done_pf && cdr_pending && cdr_merge) begin
            cdr_merge <= 1'b0;
            if (!cdp_kill) begin
                cdr_pending  <= 1'b0;
                cdram_dout_r <= cdc_byte(cdram_complete_dout, cdram_addr_r[1:0]);
            end
        end
        if (cdc_new_rd) begin
            cdram_addr_r <= cdram_addr_q2;
            if (cdc_hit)
                cdram_dout_r <= cdc_byte(cdc_data_q, cdram_addr_q2[1:0]);
            else if (cdb_hit)
                cdram_dout_r <= cdc_byte(cdb_data, cdram_addr_q2[1:0]);
            else if (cdp_match_q2 && cdc_done_pf)
                cdram_dout_r <= cdc_byte(cdram_complete_dout, cdram_addr_q2[1:0]);
            else begin
                cdr_pending <= 1'b1;
                cdr_merge   <= cdp_match_q2;
            end
        end

        // sequential read-ahead
        if (cdr_take) begin
            cdp_key    <= cdc_next(cdc_key_r);
            cdp_queued <= 1'b1;
        end
        if (cdp_take) begin
            cdp_queued <= 1'b0;
            cdp_busy   <= 1'b1;
            cdp_kill   <= 1'b0;
        end
        if (cdc_done_pf) begin
            cdp_busy <= 1'b0;
            if (cdp_chain && !cdp_kill) begin
                cdp_key    <= cdc_next(cdp_key);
                cdp_queued <= 1'b1;
            end
        end
        if (cdc_new_rd && cdb_hit && !cdb_used && !cdp_busy && !cdp_take) begin
            cdp_key    <= cdc_next(cdb_key);
            cdp_queued <= 1'b1;
        end
        if (cdc_new_wr && (cdp_busy || cdp_take) && cdc_key_q2 == cdp_key)
            cdp_kill <= 1'b1;
        if (ld_active) begin
            cdp_queued <= 1'b0;
            if (cdp_busy || cdp_take)
                cdp_kill <= 1'b1;
        end

        // stream buffer
        if (cdc_done_pf) begin
            cdb_valid <= !cdp_kill && !ld_active && !cdc_clr_busy &&
                         !(cdc_new_wr && cdc_key_q2 == cdp_key);
            cdb_used  <= cdp_chain;
        end else begin
            if (cdc_new_rd && cdb_hit && !cdp_busy && !cdp_take)
                cdb_used <= 1'b1;
            if ((cdc_new_wr && cdc_key_q2 == cdb_key) || cdc_rv_inval ||
                cdc_clr_busy || ld_active)
                cdb_valid <= 1'b0;
        end
    end
end

// -------------------------------------------------------------------------
// VDC0 bridge. The VDC changes its memory slot on clkref; the request remains
// stable until the bank-3 slot accepts it. Address bit 15 is outside the
// physical 32K-word VRAM and reads as zero: such reads are still issued (as a
// read of addr[14:0]) with a zero flag that travels with the request, so the
// zero lands exactly in the slot that asked for it. Masking the output with
// the *current* VDC address instead zeroed (or failed to zero) the data of
// the neighbouring slot, since the VDC captures after it has moved on.
// -------------------------------------------------------------------------
reg         vram_req;
wire        vram_ack;
reg  [14:0] vram_addr_r;
reg  [15:0] vram_din_r;
reg         vram_we_r;
reg         vram_zero_r;
wire [15:0] vram_dout_mem;
reg  [15:0] vram_addr_seen;
reg         vram_rd_d;
reg         vram_we_d;

assign vram_dout = vram_dout_mem;

// The bridges run in the clk_sys domain (same clock as the VDC): the raw VDC
// outputs (RAM_A/RD/WE go through the BG address adders and slot decode) need
// a full 23 ns clk_sys period to settle; sampling them with clk_mem gave only
// 11.57 ns and failed timing by up to 10 ns (see timing report), producing
// wrong addresses and glitched SDRAM commands. The registered request is then
// seen by the clk_mem controller on the next clk_mem edge.
always @(posedge clk) begin
    if (!resetn) begin
        vram_req       <= 1'b0;
        vram_addr_r    <= 15'd0;
        vram_din_r     <= 16'd0;
        vram_we_r      <= 1'b0;
        vram_zero_r    <= 1'b0;
        vram_addr_seen <= 16'hffff;
        vram_rd_d      <= 1'b0;
        vram_we_d      <= 1'b0;
    end else begin
        vram_rd_d <= vram_rd;
        vram_we_d <= vram_we;

        if (!(vram_we && vram_addr[15]) &&
            ((vram_we && (!vram_we_d || vram_addr != vram_addr_seen)) ||
             (vram_rd && (!vram_rd_d || vram_addr != vram_addr_seen)))) begin
            vram_addr_r    <= vram_addr[14:0];
            vram_din_r     <= vram_din;
            vram_we_r      <= vram_we;
            vram_zero_r    <= vram_addr[15];
            vram_addr_seen <= vram_addr;
            vram_req       <= ~vram_req;
        end
    end
end

reg         vram1_req;
wire        vram1_ack;
reg  [14:0] vram1_addr_r;
reg  [15:0] vram1_din_r;
reg         vram1_we_r;
reg         vram1_zero_r;
wire [15:0] vram1_dout_mem;
reg  [15:0] vram1_addr_seen;
reg         vram1_rd_d;
reg         vram1_we_d;

assign vram1_dout = vram1_dout_mem;

always @(posedge clk) begin
    if (!resetn) begin
        vram1_req       <= 1'b0;
        vram1_addr_r    <= 15'd0;
        vram1_din_r     <= 16'd0;
        vram1_we_r      <= 1'b0;
        vram1_zero_r    <= 1'b0;
        vram1_addr_seen <= 16'hffff;
        vram1_rd_d      <= 1'b0;
        vram1_we_d      <= 1'b0;
    end else begin
        vram1_rd_d <= vram1_rd;
        vram1_we_d <= vram1_we;

        if (!(vram1_we && vram1_addr[15]) &&
            ((vram1_we && (!vram1_we_d || vram1_addr != vram1_addr_seen)) ||
             (vram1_rd && (!vram1_rd_d || vram1_addr != vram1_addr_seen)))) begin
            vram1_addr_r    <= vram1_addr[14:0];
            vram1_din_r     <= vram1_din;
            vram1_we_r      <= vram1_we;
            vram1_zero_r    <= vram1_addr[15];
            vram1_addr_seen <= vram1_addr;
            vram1_req       <= ~vram1_req;
        end
    end
end

// Registered (clk_sys) activity of the current VDC slot, for the refresh guard.
reg vram_act_r;
reg vram1_act_r;
always @(posedge clk) begin
    if (!resetn) begin
        vram_act_r  <= 1'b0;
        vram1_act_r <= 1'b0;
    end else begin
        vram_act_r  <= vram_rd  | vram_we;
        vram1_act_r <= vram1_rd | vram1_we;
    end
end

pce_sdram_interleaved #(
    .FREQ(FREQ),
    .SGX_REFRESH_GUARD(SGX_REFRESH_GUARD),
    .RV_PRIORITY(RV_PRIORITY),
    .FIXED_READ_CAPTURE(FIXED_READ_CAPTURE),
    .RV_READ_WRITE_GUARD(RV_READ_WRITE_GUARD),
    .VDC1_BANK(VDC1_BANK)
) memory (
    .SDRAM_DQ(IO_sdram_dq),
    .SDRAM_A(O_sdram_addr),
    .SDRAM_DQM(O_sdram_dqm),
    .SDRAM_BA(O_sdram_ba),
    .SDRAM_nCS(O_sdram_cs_n),
    .SDRAM_nWE(O_sdram_wen_n),
    .SDRAM_nRAS(O_sdram_ras_n),
    .SDRAM_nCAS(O_sdram_cas_n),
    .SDRAM_CLK(O_sdram_clk),
    .SDRAM_CKE(O_sdram_cke),
    .clk(clk_mem),
    .clk_sdram(clk_sdram),
    .clkref(clkref),
    .refresh_window(refresh_window),
    .resetn(resetn),
    .host_addr(host_addr),
    .host_din(host_din),
    .host_ds(host_ds),
    .host_dout(host_dout),
    .host_dout32(host_dout32),
    .host_req(host_req),
    .host_ack(host_ack),
    .host_we(host_we),
    .rv_addr(rv_mem_addr),
    .rv_din(rv_mem_din),
    .rv_ds(rv_mem_ds),
    .rv_dout(rv_mem_dout),
    .rv_req(rv_mem_req),
    .rv_ack(rv_mem_ack),
    .rv_we(rv_mem_we),
    .vram_addr(vram_addr_r),
    .vram_din(vram_din_r),
    .vram_dout(vram_dout_mem),
    .vram_req(vram_req),
    .vram_ack(vram_ack),
    .vram_we(vram_we_r),
    .vram_zero(vram_zero_r),
    .vram_active(vram_act_r),
    .vram1_addr(vram1_addr_r),
    .vram1_din(vram1_din_r),
    .vram1_dout(vram1_dout_mem),
    .vram1_req(vram1_req),
    .vram1_ack(vram1_ack),
    .vram1_we(vram1_we_r),
    .vram1_zero(vram1_zero_r),
    .vram1_active(vram1_act_r),
    .init_done(init_done_mem),
    .scheduler_dbg(scheduler_dbg_mem),
    .host_phase_dbg(host_phase_dbg_mem),
    .rv_capture_dbg(rv_capture_dbg),
    .rv_bus_dbg(rv_bus_dbg),
    .refresh_gap_max_o(refresh_gap_mem)
);

endmodule


module pce_sdram_interleaved #(
    parameter FREQ = 86_400_000,
    parameter SGX_REFRESH_GUARD = 0,
    parameter RV_PRIORITY = 0,
    parameter FIXED_READ_CAPTURE = 0,
    parameter RV_READ_WRITE_GUARD = FIXED_READ_CAPTURE,
    parameter [1:0] VDC1_BANK = 2'd2
) (
    inout  wire [31:0] SDRAM_DQ,
    output wire [10:0] SDRAM_A,
    output reg  [3:0]  SDRAM_DQM,
    output reg  [1:0]  SDRAM_BA,
    output wire        SDRAM_nCS,
    output wire        SDRAM_nWE,
    output wire        SDRAM_nRAS,
    output wire        SDRAM_nCAS,
    output wire        SDRAM_CLK,
    output wire        SDRAM_CKE,
    input  wire        clk,
    input  wire        clk_sdram,
    input  wire        clkref,
    input  wire        refresh_window,
    input  wire        resetn,

    input  wire [22:0] host_addr,
    input  wire [15:0] host_din,
    input  wire [1:0]  host_ds,
    output reg  [15:0] host_dout,
    output reg  [31:0] host_dout32,
    input  wire        host_req,
    output reg         host_ack,
    input  wire        host_we,

    input  wire [22:0] rv_addr,
    input  wire [31:0] rv_din,
    input  wire [3:0]  rv_ds,
    output reg  [31:0] rv_dout,
    input  wire        rv_req,
    output reg         rv_ack,
    input  wire        rv_we,

    input  wire [14:0] vram_addr,
    input  wire [15:0] vram_din,
    output reg  [15:0] vram_dout,
    input  wire        vram_req,
    output reg         vram_ack,
    input  wire        vram_we,
    input  wire        vram_zero,
    input  wire        vram_active,

    input  wire [14:0] vram1_addr,
    input  wire [15:0] vram1_din,
    output reg  [15:0] vram1_dout,
    input  wire        vram1_req,
    output reg         vram1_ack,
    input  wire        vram1_we,
    input  wire        vram1_zero,
    input  wire        vram1_active,
    output wire [7:0]  refresh_gap_max_o,
    output wire [15:0] scheduler_dbg,
    output wire [5:0] host_phase_dbg,
    output wire [63:0] rv_capture_dbg,
    output reg [127:0] rv_bus_dbg,
    output reg         init_done
);

localparam CMD_NOP          = 4'b1111;
localparam CMD_SET_MODE     = 4'b0000;
localparam CMD_ACTIVATE     = 4'b0011;
localparam CMD_WRITE        = 4'b0100;
localparam CMD_READ         = 4'b0101;
localparam CMD_REFRESH      = 4'b0001;
localparam CMD_PRECHARGE    = 4'b0010;
localparam [10:0] MODE_REG  = {4'b0000, 3'd2, 1'b0, 3'b000};
localparam integer CFG_DELAY = FREQ / 5000;

reg [3:0]  cmd;
reg [10:0] addr_out;
reg        dq_oen;
reg [31:0] dq_out;
wire [31:0] dq_in = SDRAM_DQ;

assign SDRAM_DQ = dq_oen ? 32'bz : dq_out;
assign SDRAM_A = addr_out;
assign {SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = cmd;
assign SDRAM_CLK = clk_sdram;
assign SDRAM_CKE = 1'b1;

reg [$clog2(CFG_DELAY)-1:0] cfg_delay;
reg [4:0] init_cycle;
reg       configuring;
reg [2:0] cycle;
reg       clkref_r;

reg        refresh_block;
reg [3:0]  refresh_hold;   // clk_mem edges the bus stays blocked after a refresh
reg        slot_first;     // first pass of a dot slot: only here may an ACT be issued
reg [15:0] refresh_cnt;
reg [3:0]  refresh_due;
wire       need_refresh = (refresh_due != 4'd0);
wire       refresh_urgent = (refresh_due >= 4'd12);
reg  [7:0] refresh_gap_max;
assign refresh_gap_max_o = refresh_gap_max;
reg [1:0]  rw_sync = 2'b00; // refresh_window (core in reset) into clk_mem
wire       in_reset_window = rw_sync[1];

// Distributed, on-demand refresh (SNESTang model): instead of concentrating
// all refresh commands into the vblank window (refresh_window), where they
// directly compete with the VDC0 SATB/sprite burst fetch right at the start
// of vblank, spread single refresh commands across the whole frame and only
// issue one when the bus is genuinely idle (no channel active and no VRAM0/
// VRAM1 request freshly pending, and no active VDC0 read window). This mirrors
// nand2mario/snestang's
// sdram_nano.v, which refreshes off a free-running cycle counter instead of
// a vblank-gated burst. 64ms/8192 rows -> ~7.8us between refreshes.
reg [22:0] addr_latch [0:2];
reg [15:0] din_latch  [0:2];
reg        vram_zero_latch;
reg        vram1_zero_latch;
reg [1:0]  ds_latch   [0:2];
reg [31:0] rv_din_latch;
reg [3:0]  rv_ds_latch;
reg [2:0]  oe_latch;
reg [2:0]  we_latch;
reg [2:0]  active;
reg [1:0]  channel1_port;
reg        host_cas_done;
assign host_phase_dbg = {active[0], we_latch[0], host_cas_done,
                         host_req, host_ack, vram_pending};
reg [1:0] channel1_capture_delay;
reg [1:0] vram_capture_delay;
reg       channel1_req_latch;
reg [22:0] rv_capture_addr;
reg [31:0] dq_previous;
reg [31:0] dq_previous2;
reg [11:0] command_history;
reg [5:0] bank_history;
assign rv_capture_dbg = {9'd0, rv_capture_addr, rv_dout};
assign scheduler_dbg = {refresh_due, cycle, active, channel1_port,
                        rv_req, rv_ack, refresh_block, init_done};

localparam CHANNEL1_NONE  = 2'd0;
localparam CHANNEL1_RV    = 2'd1;
localparam CHANNEL1_VRAM1 = 2'd2;

// Distributed, on-demand refresh (SNESTang model): instead of concentrating
// all refresh commands into the vblank window (refresh_window), where they
// directly compete with the VDC0 SATB/sprite burst fetch right at the start
// of vblank, spread single refresh commands across the whole frame and only
// issue one when the bus is genuinely idle (no channel active and no VRAM0/
// VRAM1 request freshly pending). This mirrors nand2mario/snestang's
// sdram_nano.v, which refreshes off a free-running cycle counter instead of
// a vblank-gated burst. 64ms/8192 rows -> ~7.8us between refreshes.
localparam integer RFRSH_CYCLES = FREQ / 128_000;
wire       vram_pending  = (vram_req  != vram_ack);
wire       vram1_pending = (vram1_req != vram1_ack);
wire       refresh_vram_idle = !vram_pending && !vram1_pending;
wire       refresh_allowed = in_reset_window || refresh_vram_idle ||
                             (refresh_urgent && !SGX_REFRESH_GUARD);
always @(posedge clk)
    rw_sync <= {rw_sync[0], refresh_window};
// Decided at cycle 1 of the first pass, when the registered activity flags of
// the new VDC slot are valid (vram_active/vram1_active are clk_sys registers).
// While the core is held in reset (menu, ROM load) the VDCs sit in a constant CPU
// slot with RAM_RD stuck high, so 'both VDCs idle' is never true and the SDRAM
// would never be refreshed: rows that the softcore does not touch for a few
// seconds (its own idle code and stack frames, i.e. what it runs right after a
// long load) then decay. In that window the VDC condition is dropped.
//
// Channel 1's busy flag must only block refresh when it was actually claimed
// by VDC1: that transaction is cycle-locked to the pixel clock and cannot
// absorb an extra delay. PicoRV32/CD-RAM traffic on the same channel already
// tolerates arbitrary extra latency (its req/ack toggle just waits longer),
// so letting refresh preempt it is safe. A CD game reading/writing its
// scratch RAM on nearly every dot would otherwise keep channel 1 "busy" for
// this check continuously and starve refresh entirely (seen as widespread,
// snow-like VRAM corruption during play that instantly resolves when the CPU
// is halted and traffic stops).
wire       chan1_busy_vdc1 = active[1] && (channel1_port == CHANNEL1_VRAM1);
// vram_active/vram1_active are just RAM_RD, which the HuC6270 leaves asserted
// through its CPU slots as well, so requiring them low never let a refresh
// through during active display and the SDRAM decayed. vram_pending is the
// exact question: a request is queued for this dot or it is not. Sampled at
// cycle 1, where the bridge has already registered the address the VDC put up
// on this dot's clkref edge, so a refresh taken here delays nothing.
//
// refresh_urgent stays as a last resort. It does steal a dot from the VDC
// (visible as sprite/tile glitches), so it must remain the exception.
wire       refresh_now   = need_refresh && !refresh_block && slot_first &&
                            !active[0] && !chan1_busy_vdc1 && !active[2] &&
                            !(FIXED_READ_CAPTURE != 0 && active[1]) &&
                            refresh_allowed;

always @(posedge clk) begin
    if (!resetn) begin
        cmd           <= CMD_NOP;
        addr_out      <= 11'd0;
        SDRAM_DQM     <= 4'b1111;
        SDRAM_BA      <= 2'b00;
        dq_oen        <= 1'b1;
        dq_out        <= 32'd0;
        cfg_delay     <= 0;
        init_cycle    <= 0;
        configuring   <= 1'b0;
        init_done     <= 1'b0;
        cycle         <= 3'd0;
        clkref_r      <= 1'b0;
        refresh_block <= 1'b0;
        refresh_hold  <= 4'd0;
        slot_first    <= 1'b0;
        refresh_cnt   <= 16'd0;
        refresh_due   <= 4'd0;
        refresh_gap_max <= 8'd0;
        host_ack      <= 1'b0;
        rv_ack        <= 1'b0;
        vram_ack      <= 1'b0;
        vram1_ack     <= 1'b0;
        host_dout     <= 16'd0;
        host_dout32   <= 32'd0;
        rv_dout       <= 32'd0;
        vram_dout     <= 16'd0;
        vram1_dout    <= 16'd0;
        oe_latch      <= 3'b000;
        we_latch      <= 3'b000;
        active        <= 3'b000;
        channel1_port <= CHANNEL1_NONE;
        host_cas_done <= 1'b0;
        channel1_capture_delay <= 2'd0;
        vram_capture_delay <= 2'd0;
        channel1_req_latch <= 1'b0;
        rv_capture_addr <= 23'd0;
        dq_previous <= 0;
        dq_previous2 <= 0;
        command_history <= 12'hfff;
        bank_history <= 0;
        rv_bus_dbg <= 0;
    end else begin
        dq_previous <= dq_in;
        dq_previous2 <= dq_previous;
        command_history <= {command_history[7:0], cmd};
        bank_history <= {bank_history[3:0], SDRAM_BA};
        cmd       <= CMD_NOP;
        SDRAM_DQM <= 4'b1111;
        dq_oen    <= 1'b1;
        clkref_r  <= clkref;

        if (!init_done && !configuring) begin
            if (cfg_delay == CFG_DELAY-1) begin
                configuring <= 1'b1;
                init_cycle  <= 0;
            end else begin
                cfg_delay <= cfg_delay + 1'b1;
            end
        end else if (configuring) begin
            init_cycle <= init_cycle + 1'b1;
            case (init_cycle)
                0: begin
                    cmd <= CMD_PRECHARGE;
                    addr_out[10] <= 1'b1;
                    SDRAM_BA <= 2'b00;
                end
                2:  cmd <= CMD_REFRESH;
                8:  cmd <= CMD_REFRESH;
                14: begin
                    cmd <= CMD_SET_MODE;
                    addr_out <= MODE_REG;
                    SDRAM_BA <= 2'b00;
                end
                16: begin
                    configuring <= 1'b0;
                    init_done   <= 1'b1;
                    cycle       <= 3'd0;
                end
                default: ;
            endcase
        end else if (init_done) begin
            // The phase counter resyncs to clkref every dot clock unless a
            // refresh command is actually in flight (refresh_block). Refresh
            // itself is now distributed across the whole frame based on
            // refresh_cnt (see note above), not concentrated into vblank, so
            // it no longer collides systematically with the VDC0 SATB/sprite
            // burst fetch at the start of vblank (confirmed in
            // sim/tb_sprite_stream.v).
            // Phase. The VDC drives its memory address right after the clkref
            // edge U; the clk_sys bridge registers the request at U+2 and the
            // controller sees it from U+3. Loading 6 puts cycle 1 (VDC1 ACT) at
            // U+3 and cycle 2 (VDC0 ACT) at U+4, so both reads complete inside
            // the same dot for dot periods of 12 and 16 clk_mem edges (7.16 and
            // 5.37 MHz). The HuC6260 only ever lengthens a dot (once per line).
            // The resync is unconditional: the refresh block is now a counter,
            // independent of the phase.
            if (clkref && !clkref_r)
                cycle <= 3'd6;
            else
                cycle <= cycle + 3'd1;

            // First pass of a dot slot (until cycle 4): the only window where an
            // ACT may start, so its CAS and capture always complete before the
            // next resync. Refresh is also only decided here.
            if (cycle == 3'd4)
                slot_first <= 1'b0;
            if (clkref && !clkref_r)
                slot_first <= 1'b1;

            // Bus blocked for 8 clk_mem edges after a refresh command (tRFC).
            if (refresh_hold != 4'd0) begin
                refresh_hold <= refresh_hold - 4'd1;
                if (refresh_hold == 4'd1)
                    refresh_block <= 1'b0;
            end

            if (refresh_cnt == RFRSH_CYCLES - 1)
                refresh_cnt <= 16'd0;
            else
                refresh_cnt <= refresh_cnt + 16'd1;

            if (refresh_cnt == RFRSH_CYCLES - 1) begin
                if (!(cycle == 3'd1 && refresh_now) && refresh_due != 4'd15)
                    refresh_due <= refresh_due + 4'd1;
            end else if (cycle == 3'd1 && refresh_now)
                refresh_due <= refresh_due - 4'd1;

            if (refresh_due > refresh_gap_max)
                refresh_gap_max <= {4'd0, refresh_due};

            // Complete the host read from its cycle-5 CAS.
            if (cycle == 3'd0) begin
                if (active[0] && host_cas_done) begin
                    if (oe_latch[0]) begin
                        host_dout <= addr_latch[0][1] ?
                                     dq_in[31:16] : dq_in[15:0];
                        host_dout32 <= dq_in;
                    end
                    host_ack <= host_req;
                    active[0] <= 1'b0;
                    host_cas_done <= 1'b0;
                end
            end

            // Refresh replaces the channel-1 ACT of an idle first pass.
            if (cycle == 3'd1 && refresh_now) begin
                cmd           <= CMD_REFRESH;
                refresh_block <= 1'b1;
                refresh_hold  <= 4'd8;
            end

            // Channel 1: RV_PRIORITY reverses the default VDC1 priority.
            if (cycle == 3'd1 && !refresh_block && !refresh_now &&
                !(FIXED_READ_CAPTURE != 0 && active[1])) begin
                if (vram1_req != vram1_ack && slot_first &&
                    !(active[0] && addr_latch[0][22:21] == VDC1_BANK) &&
                    !(RV_PRIORITY != 0 && rv_req != rv_ack)) begin
                    active[1]       <= 1'b1;
                    channel1_port   <= CHANNEL1_VRAM1;
                    channel1_req_latch <= vram1_req;
                    addr_latch[1]   <= {VDC1_BANK, 5'b11111, vram1_addr, 1'b0};
                    din_latch[1]    <= vram1_din;
                    vram1_zero_latch <= vram1_zero;
                    ds_latch[1]     <= 2'b11;
                    we_latch[1]     <= vram1_we;
                    oe_latch[1]     <= !vram1_we;
                    addr_out        <= {5'b11111, vram1_addr[14:9]};
                    SDRAM_BA        <= VDC1_BANK;
                    cmd             <= CMD_ACTIVATE;
                end else if (rv_req != rv_ack && slot_first &&
                    !(RV_READ_WRITE_GUARD != 0 && vram_pending && vram_we && !rv_we) &&
                    !(active[0] && addr_latch[0][22:21] == rv_addr[22:21])) begin
                    active[1]     <= 1'b1;
                    channel1_port <= CHANNEL1_RV;
                    channel1_req_latch <= rv_req;
                    addr_latch[1] <= rv_addr;
                    rv_din_latch  <= rv_din;
                    rv_ds_latch   <= rv_ds;
                    we_latch[1]   <= rv_we;
                    oe_latch[1]   <= !rv_we;
                    addr_out      <= rv_addr[20:10];
                    SDRAM_BA      <= rv_addr[22:21];
                    cmd           <= CMD_ACTIVATE;
                end else begin
                    active[1]     <= 1'b0;
                    channel1_port <= CHANNEL1_NONE;
                    we_latch[1]   <= 1'b0;
                    oe_latch[1]   <= 1'b0;
                end
            end

            // VDC0 RAS at cycle 2.
            if (cycle == 3'd2 && !refresh_block &&
                !(active[0] && addr_latch[0][22:21] == 2'b11) &&
                !(FIXED_READ_CAPTURE != 0 && active[2])) begin
                active[2] <= (vram_req != vram_ack) && slot_first;
                if (vram_req != vram_ack && slot_first) begin
                    addr_latch[2] <= {7'b1111111, vram_addr, 1'b0};
                    din_latch[2]  <= vram_din;
                    vram_zero_latch <= vram_zero;
                    ds_latch[2]   <= 2'b11;
                    we_latch[2]   <= vram_we;
                    oe_latch[2]   <= !vram_we;
                    addr_out      <= {5'b11111, vram_addr[14:9]};
                    SDRAM_BA      <= 2'b11;
                    cmd           <= CMD_ACTIVATE;
                end else begin
                    active[2]   <= 1'b0;
                    we_latch[2] <= 1'b0;
                    oe_latch[2] <= 1'b0;
                end

                if (active[0] && we_latch[0] &&
                    vram_req == vram_ack) begin
                    host_cas_done <= 1'b1;
                    cmd           <= CMD_WRITE;
                    addr_out      <= {3'b100, addr_latch[0][9:2]};
                    SDRAM_BA      <= addr_latch[0][22:21];
                    dq_oen        <= 1'b0;
                    dq_out        <= {din_latch[0], din_latch[0]};
                    SDRAM_DQM     <= addr_latch[0][1] ?
                                     {~ds_latch[0], 2'b11} :
                                     {2'b11, ~ds_latch[0]};
                end
            end

            if (cycle == 3'd2 && !refresh_block && active[0] &&
                addr_latch[0][22:21] == 2'b11 && we_latch[0] && !host_cas_done) begin
                host_cas_done <= 1'b1;
                cmd <= CMD_WRITE;
                addr_out <= {3'b100, addr_latch[0][9:2]};
                SDRAM_BA <= 2'b11;
                dq_oen <= 1'b0;
                dq_out <= {din_latch[0], din_latch[0]};
                SDRAM_DQM <= addr_latch[0][1] ?
                             {~ds_latch[0], 2'b11} : {2'b11, ~ds_latch[0]};
            end

            // VDC1 / PicoRV32 CAS at cycle 3.
            if (cycle == 3'd3 && active[1] &&
                !(FIXED_READ_CAPTURE != 0 && channel1_capture_delay != 0)) begin
                if (FIXED_READ_CAPTURE != 0)
                    channel1_capture_delay <= 2'd3;
                if (channel1_port == CHANNEL1_VRAM1)
                    vram1_ack <= vram1_req;
                cmd      <= we_latch[1] ? CMD_WRITE : CMD_READ;
                addr_out <= {3'b100, addr_latch[1][9:2]};
                SDRAM_BA <= addr_latch[1][22:21];
                if (we_latch[1]) begin
                    dq_oen    <= 1'b0;
                    if (channel1_port == CHANNEL1_RV) begin
                        dq_out    <= rv_din_latch;
                        SDRAM_DQM <= ~rv_ds_latch;
                    end else begin
                        dq_out    <= {din_latch[1], din_latch[1]};
                        SDRAM_DQM <= addr_latch[1][1] ?
                                     4'b0011 : 4'b1100;
                    end
                end else begin
                    SDRAM_DQM <= 4'b0000;
                end
            end

            // VDC0 CAS at cycle 4.
            if (cycle == 3'd4 && active[2] &&
                !(FIXED_READ_CAPTURE != 0 && vram_capture_delay != 0)) begin
                if (FIXED_READ_CAPTURE != 0)
                    vram_capture_delay <= 2'd3;
                vram_ack <= vram_req;
                cmd      <= we_latch[2] ? CMD_WRITE : CMD_READ;
                addr_out <= {3'b100, addr_latch[2][9:2]};
                SDRAM_BA <= 2'b11;
                if (we_latch[2]) begin
                    dq_oen    <= 1'b0;
                    dq_out    <= {din_latch[2], din_latch[2]};
                    SDRAM_DQM <= addr_latch[2][1] ? 4'b0011 : 4'b1100;
                end else begin
                    SDRAM_DQM <= 4'b0000;
                end
            end

            // Host read CAS at cycle 5.
            if (cycle == 3'd5 && active[0] && !we_latch[0] &&
                !host_cas_done) begin
                host_cas_done <= 1'b1;
                cmd           <= CMD_READ;
                addr_out      <= {3'b100, addr_latch[0][9:2]};
                SDRAM_BA      <= addr_latch[0][22:21];
                SDRAM_DQM     <= 4'b0000;
            end

            if (channel1_capture_delay != 0)
                channel1_capture_delay <= channel1_capture_delay - 2'd1;
            if (vram_capture_delay != 0)
                vram_capture_delay <= vram_capture_delay - 2'd1;

            // SGX captures three clocks after CAS, even across a dot resync.
            if (active[1] && ((FIXED_READ_CAPTURE != 0) ?
                channel1_capture_delay == 2'd1 : cycle == 3'd6)) begin
                if (channel1_port == CHANNEL1_RV) begin
                    if (oe_latch[1]) begin
                        rv_dout <= dq_in;
                        rv_capture_addr <= addr_latch[1];
                        rv_bus_dbg <= {2'b00, dq_oen, channel1_capture_delay, cycle,
                                       bank_history, SDRAM_BA, command_history, cmd,
                                       dq_previous2, dq_previous, dq_in};
                    end
                    rv_ack <= (FIXED_READ_CAPTURE != 0) ? channel1_req_latch : rv_req;
                end else begin
                    if (oe_latch[1])
                        vram1_dout <= vram1_zero_latch ? 16'd0 :
                                      addr_latch[1][1] ?
                                      dq_in[31:16] : dq_in[15:0];
                    else
                        vram1_dout <= din_latch[1];
                end
                active[1] <= 1'b0;
            end

            // VDC0 read data and next host RAS at cycle 7.
            if (active[2] && ((FIXED_READ_CAPTURE != 0) ?
                vram_capture_delay == 2'd1 : cycle == 3'd7)) begin
                if (oe_latch[2])
                    vram_dout <= vram_zero_latch ? 16'd0 :
                                 addr_latch[2][1] ?
                                 dq_in[31:16] : dq_in[15:0];
                else
                    vram_dout <= din_latch[2];
                active[2] <= 1'b0;
            end
            if (cycle == 3'd7 && !refresh_block &&
                !(in_reset_window && refresh_urgent) && !active[0] &&
                !(active[1] && addr_latch[1][22:21] == host_addr[22:21]) &&
                !(active[2] && host_addr[22:21] == 2'b11) &&
                host_req != host_ack) begin
                active[0]     <= 1'b1;
                addr_latch[0] <= host_addr;
                din_latch[0]  <= host_din;
                ds_latch[0]   <= host_ds;
                we_latch[0]   <= host_we;
                oe_latch[0]   <= !host_we;
                host_cas_done <= 1'b0;
                addr_out      <= host_addr[20:10];
                SDRAM_BA      <= host_addr[22:21];
                cmd           <= CMD_ACTIVATE;
            end
        end
    end
end

endmodule


// Simple dual-port RAM with a registered read, for the CD RAM cache.
module pce_sdram_cdc_ram #(
    parameter AW = 12,
    parameter DW = 8
) (
    input  wire          clk,
    input  wire          we,
    input  wire [AW-1:0] waddr,
    input  wire [DW-1:0] wdata,
    input  wire [AW-1:0] raddr,
    output reg  [DW-1:0] q
);

generate
    if (AW >= 8) begin : g_block
        (* syn_ramstyle = "block_ram" *) reg [DW-1:0] mem [0:(1<<AW)-1];
        always @(posedge clk) begin
            if (we)
                mem[waddr] <= wdata;
            q <= mem[raddr];
        end
    end else begin : g_dist
        (* syn_ramstyle = "distributed_ram" *) reg [DW-1:0] mem [0:(1<<AW)-1];
        always @(posedge clk) begin
            if (we)
                mem[waddr] <= wdata;
            q <= mem[raddr];
        end
    end
endgenerate

endmodule
