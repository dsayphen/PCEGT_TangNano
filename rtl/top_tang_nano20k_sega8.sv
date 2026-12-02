module top_tang_nano20k_sega8 (
    input wire sys_clk, s1, s2, uart_rx, sd_dat0, flash_spi_miso,
    input wire [3:0] pad_data,
    output wire huc_ser, huc_clk, huc_rclk, huc_ld,
    input wire huc_qh,
    inout wire fpga_reconfig_n,
    output wire uart_tx, sd_clk, sd_cmd, sd_dat1, sd_dat2, sd_dat3,
    output wire flash_spi_cs_n, flash_spi_mosi, flash_spi_clk, flash_spi_wp_n, flash_spi_hold_n,
    output wire [1:0] led,
    output wire O_sdram_clk, O_sdram_cke, O_sdram_cs_n, O_sdram_cas_n, O_sdram_ras_n, O_sdram_wen_n,
    inout wire [31:0] IO_sdram_dq,
    output wire [10:0] O_sdram_addr,
    output wire [1:0] O_sdram_ba,
    output wire [3:0] O_sdram_dqm,
    output wire tmds_clk_p, tmds_clk_n,
    output wire [2:0] tmds_d_p, tmds_d_n,
    output wire pa_en, hp_bck, hp_ws, hp_din, pad_clk, pad_latch
);
    localparam FREQ = 26_870_192;
    hucard_park slot_idle(sys_clk, huc_ser, huc_clk, huc_rclk, huc_ld);
    wire mclk, clk_pixel, clk_serial, locked, video_locked, system_reset;
    megadrive_pll clocks (.clkin(sys_clk), .clk_z80(mclk), .mclk(), .clk_sdram(), .*);
    wire clk_sdram = ~mclk;
    reg [15:0] reset_count = '1;
    reg resetn = 0;
    always @(posedge mclk) begin
        if (!locked || system_reset) begin
            reset_count <= '1;
            resetn <= 0;
        end else if (reset_count != 0) reset_count <= reset_count - 1'b1;
        else resetn <= 1;
    end
    reg [2:0] pix_reset = 0, button1 = 0, button2 = 0;
    always @(posedge clk_pixel) pix_reset <= {pix_reset[1:0], video_locked && resetn};
    always @(posedge mclk) begin
        button1 <= {button1[1:0], s1};
        button2 <= {button2[1:0], s2};
    end
    wire [11:0] buttons;
    wire pad_type;
    dual_gamepad #(.TICK_DIV(162), .CLOCK_HZ(FREQ)) pad (
        .clk(mclk), .resetn(resetn), .pce_mode(pad_type), .pad_clk(pad_clk),
        .pad_latch(pad_latch), .pad_data(pad_data), .buttons(buttons)
    );
    wire reconfig_pin_high, reconfig_pull_low;
    IOBUF reload (.I(1'b0), .OEN(~reconfig_pull_low), .O(reconfig_pin_high), .IO(fpga_reconfig_n));
    wire [10:0] osd_x;
    wire [9:0] osd_y;
    wire osd_de, osd_on, osd_active;
    wire [23:0] osd_rgb;
    wire ld_wr, ld_idle, ld_busy, loading, image_valid, gg, game_reset, game_pause, init_done;
    wire [22:0] ld_addr, rv_addr;
    wire [7:0] rom_mapper;           // bit 7: SMS-mode Game Gear cartridge, bits 4:0: board
    wire [7:0] ld_data;
    wire rv_valid, rv_ready;
    wire [31:0] rv_wdata, rv_rdata;
    wire [3:0] rv_wstrb, audio_volume;
    wire audio_hdmi;
    wire [1:0] video_zoom, scanline;
    iosys #(.FREQ(FREQ), .CORE_ID(16'd7), .ROM_CLEAR_ENABLE(0), .OSD_RAM_STYLE("block_ram"),
            .OSD_CHARACTER_BITS(7), .RECONFIG_ENABLE(1), .UART_ENABLE(0)) menu (
        .clk(mclk), .resetn(resetn && init_done), .clk_pix(clk_pixel), .pix_resetn(pix_reset[2]),
        .joy1(buttons), .pad_button(button2[2]), .pad_type(pad_type),
        .nes_mode(gg), .ram_busy(!init_done),
        .sd_mosi(sd_cmd), .sd_miso(sd_dat0), .sd_cs_n(sd_dat3),
        .brm_host_q(8'd0), .cd_comm(96'd0), .cd_comm_send(1'b0), .cd_dout(80'd0),
        .cd_dout_send(1'b0), .cd_data_end(1'b0), .cd_reset(1'b0), .cd_fifo_halffull(1'b0),
        .cd_phase_dbg(8'd0), .cdda_usedw_dbg(14'd0), .adpcm_dbg(8'd0), .refresh_gap_dbg(8'd0),
        .vid_dcc_dbg(2'd0), .vid_hdw_dbg(7'd0), .vid_hds_dbg(7'd0), .vid_hsw_dbg(5'd0),
        .vid_hde_dbg(7'd0), .vid_vsw_dbg(5'd0), .vid_vds_dbg(8'd0), .vid_vdw_dbg(9'd0),
        .vid_vcr_dbg(8'd0), .vid_vce_cr_dbg(8'd0), .vid_vce_wr_dbg(16'd0), .vid_px_dbg(10'd0),
        .rv_capture_dbg(64'd0), .rv_bus_dbg(128'd0), .rv_scheduler_dbg(16'd0),
        .loader_host_dbg(16'd0), .loader_uart_owner(1'b0),
        .osd_text(), .rom_sz(), .rom_offset(), .sgx_mode(), .cd_mode(), .rom_pop(),
        .huc_ser(), .huc_clk(), .huc_rclk(), .huc_ld(), .huc_qh(1'b1),
        .color_mode(), .nintendo_color(), .audio_bass(), .audio_treble(), .audio_cdda_enable(),
        .audio_adpcm_enable(), .vdc_sprites_double(), .console_region(), .brm_host_addr(),
        .brm_host_data(), .brm_host_we(), .brm_host_access(), .cd_stat(), .cd_stat_strobe(),
        .cd_dout_req(), .cd_data(), .cd_wr(), .cd_dm(), .cd_ack(), .cd_audio_hold(),
        .pad_mode(), .pad_mode_sf2(), .cheat_apply(), .cheat_reset(), .cheat_code(), .*
    );
    assign {sd_dat1, sd_dat2} = 2'b11;

    wire running = resetn && init_done && image_valid && !loading;
    wire [21:0] cart_addr;
    wire cart_rd, rom_rdy;
    wire [7:0] rom_do;
    // Missing cartridge address pins mirror small ROMs. Holes in a
    // non-power-of-two cartridge must not expose the previous game's data.
    reg [21:0] mask, last;
    always @(posedge mclk) begin
        if (!resetn || (!loading && !image_valid)) begin
            mask <= 0;
            last <= 0;
        end
        if (ld_wr && loading) begin
            mask <= ld_addr == 0 ? 22'd0 : mask | ld_addr[21:0];
            last <= ld_addr[21:0];
        end
    end
    wire [21:0] rom_a = cart_addr & mask;
    wire hole = rom_a > last;
    pce_sdram_ctrl #(.FREQ(FREQ), .REFRESH_INTERVAL(192), .STRICT_ROM_READY(1)) ram (
        .clk(mclk), .ld_active(loading), .rom_rd(running && cart_rd && !hole),
        .rom_offset(23'd0), .*
    );
    wire [23:0] rgb;
    wire ce_pix, hblank, vblank, mode224, mode240;
    wire [15:0] audio_left, audio_right;
    wire [6:0] game_pad = {buttons[3] && !buttons[2], buttons[8] || buttons[9],
                           buttons[0] || buttons[1], buttons[7:4]};
    wire console_reset = !running || button1[2] || game_reset;
    sega8_machine machine (
        .clk(mclk), .reset(console_reset), .gg(gg && !rom_mapper[7]),
        .mapper(rom_mapper[4:0]), .media_change(!running),
        .pause(game_pause), .pad(osd_active ? 7'd0 : game_pad),
        .rom_addr(cart_addr), .rom_rd(cart_rd), .rom_data(hole ? 8'hff : rom_do),
        .rom_ready(hole || rom_rdy), .pixel_ce(ce_pix), .audio_l(audio_left), .audio_r(audio_right),
        .x(), .y(), .hsync(), .vsync(), .*
    );
    assign led = {~running, ~init_done};

    wire [23:0] out_rgb;
    wire hs, vs, de;
    wire [10:0] pixel_x;
    wire [9:0] pixel_y, frame_height;
    megadrive_video scaler (
        .clk(mclk), .resetn(!console_reset), .ce(ce_pix), .rgb({rgb[23:20],rgb[15:12],rgb[7:4]}),
        .active_top(mode224 ? 6'd16 : mode240 ? 6'd0 : 6'd48), .pal(1'b0),
        .pixel_resetn(pix_reset[2]), .zoom(video_zoom), .overlay(osd_on), .overlay_rgb(osd_rgb), .*
    );
    wire [19:0] gained_l, gained_r;
    audio_tone #(.TONE_ENABLE(0)) volume (
        .clk(mclk), .resetn(resetn), .volume(audio_volume), .bass(4'd5), .treble(4'd5),
        .in_l({audio_left,4'b0}), .in_r({audio_right,4'b0}), .out_l(gained_l), .out_r(gained_r)
    );
    wire [15:0] left = running && !osd_active ? gained_l[19:4] : 16'd0;
    wire [15:0] right = running && !osd_active ? gained_r[19:4] : 16'd0;
    wire clk_audio;
    wire [15:0] hdmi_left, hdmi_right;
    audio_sampler_48k #(.CLOCK_HZ(FREQ)) sampler (
        .clk_sys(mclk), .audio_left({left,4'd0}), .audio_right({right,4'd0}),
        .sample_left(hdmi_left), .sample_right(hdmi_right), .*
    );
    dvi_tx #(.HDMI_AUDIO(1), .SERIAL_RESET_SYNC(1), .H_TOTAL(988), .ACTIVE_X(0), .ACTIVE_Y(0),
             .AUDIO_SAMPLES_PER_PACKET(1), .PREAMBLE_NEXT_LINE(1), .AUDIO_ACR_COUNTER_BITS(15)) video (
        .clk_pix(clk_pixel), .clk_pix5(clk_serial), .resetn(pix_reset[2]),
        .r(out_rgb[23:16]), .g(out_rgb[15:8]), .b(out_rgb[7:0]), .hsync(hs), .vsync(vs),
        .pix_x(pixel_x), .pix_y(pixel_y), .audio_enable(audio_hdmi),
        .audio_left(hdmi_left), .audio_right(hdmi_right), .*
    );
    i2s_tx #(.BCK_DIV(9)) audio (.clk(mclk), .sck(hp_bck), .ws(hp_ws), .sd(hp_din), .*);
    assign pa_en = resetn && init_done && !audio_hdmi;
endmodule
