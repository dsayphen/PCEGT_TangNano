module sega8_machine #(
    parameter CART_RAM_BITS = 15  // 0: no cartridge RAM; 15: both 16 KiB pages
) (
    input wire clk, reset, gg, pause,
    input wire [6:0] pad,
    output wire [21:0] rom_addr,
    output wire rom_rd,
    input wire [7:0] rom_data,
    input wire rom_ready,
    output wire pixel_ce,
    output reg [8:0] x, y,
    output reg [23:0] rgb,
    output reg hsync, vsync, hblank, vblank,
    output wire mode224, mode240,
    output wire signed [15:0] audio_l, audio_r
);
    // At 26.87 MHz one 15-clock pattern advances 2 CPU, 6 VDP and 3 pixel ticks.
    reg [3:0] phase;
    always @(posedge clk)
        if (reset || phase == 14) phase <= 0;
        else phase <= phase + 1'b1;
    wire cpu_ce = phase == 5 || phase == 12;
    wire cpu_step = cpu_ce && !pause;
    wire pixel_phase = phase == 0 || phase == 5 || phase == 10;
    wire vdp_ce = pixel_phase || phase == 2 || phase == 7 || phase == 12;
    assign pixel_ce = !reset && pixel_phase;

    wire [15:0] addr;
    wire [7:0] cpu_out, cpu_in, io_data, vdp_data;
    wire mreq_n, iorq_n, rd_n, wr_n, m1_n, irq_n;
    wire io_access = !iorq_n && m1_n;
    wire [1:0] io_page = addr[7:6];
    wire [1:0] slot = addr[15:14];
    wire mem_write = !mreq_n && !wr_n;
    wire work_sel = slot == 3;
    reg [7:0] bank0, bank1, bank2;
    reg ram_enable, upper_ram, ram_page, cm_ram, cm_mapper, cm_armed;
    wire save_sel = (ram_enable && slot == 2) ||
                    (upper_ram && work_sel) ||
                    (cm_ram && addr[15:13] == 3'b101);
    wire [7:0] bank = slot == 0 ? ((addr[13:10] == 0 && !cm_mapper) ? 8'd0 : bank0) :
                      slot == 1 ? bank1 : bank2;
    assign rom_addr = {bank, addr[13:0]};

    always @(posedge clk) begin
        if (reset) begin
            bank0 <= 0;
            bank1 <= 1;
            bank2 <= 2;
            ram_enable <= 0;
            upper_ram <= 0;
            ram_page <= 0;
            cm_ram <= 0;
            cm_mapper <= 0;
            cm_armed <= 0;
        end else if (mem_write && cpu_step) begin
            case (addr)
                16'hfffc: begin
                    ram_enable <= cpu_out[3];
                    upper_ram <= cpu_out[4];
                    ram_page <= cpu_out[2];
                    cm_ram <= 0;
                    cm_mapper <= 0;
                    cm_armed <= 0;
                end
                16'hfffd: begin bank0 <= cpu_out; cm_mapper <= 0; end
                16'hfffe: bank1 <= cpu_out;
                16'hffff: bank2 <= cpu_out;
                // Do not unmap Sega's fixed vectors on a lone write to ROM.
                16'h0000: if (cm_armed) begin bank0 <= cpu_out; cm_mapper <= 1; end
                16'h4000: begin
                    bank1 <= {1'b0, cpu_out[6:0]};
                    cm_ram <= cpu_out[7];
                    cm_armed <= 1;
                end
                16'h8000: if (!ram_enable) begin bank2 <= cpu_out; cm_armed <= 1; end
                default: ;
            endcase
        end
    end

    (* syn_ramstyle = "block_ram" *) reg [7:0] work_ram [0:8191];
    reg [7:0] work_data;
    always @(posedge clk) begin
        if (work_sel && !upper_ram && mem_write && cpu_step) work_ram[addr[12:0]] <= cpu_out;
        work_data <= work_ram[addr[12:0]];
    end
    wire [7:0] save_data;
    generate if (CART_RAM_BITS > 0) begin : cart_ram
        (* syn_ramstyle = "block_ram" *) reg [7:0] mem [0:(1<<CART_RAM_BITS)-1];
        wire [14:0] save_addr = cm_ram ? {2'b0, addr[12:0]} : {ram_page && !work_sel, addr[13:0]};
        reg [7:0] q;
        always @(posedge clk) begin
            if (save_sel && mem_write && cpu_step) mem[save_addr[CART_RAM_BITS-1:0]] <= cpu_out;
            q <= mem[save_addr[CART_RAM_BITS-1:0]];
        end
        assign save_data = q;
    end else begin : no_cart_ram
        assign save_data = 8'hff;
    end endgenerate

    // A one-master-clock cache response can arrive between two Z80 enables.
    wire cart_read = !mreq_n && !rd_n && !work_sel && !save_sel;
    reg byte_valid;
    reg [7:0] byte_latch;
    assign rom_rd = !reset && cart_read && !byte_valid;
    always @(posedge clk) begin
        if (reset || !cart_read) byte_valid <= 0;
        else if (rom_rd && rom_ready) begin
            byte_valid <= 1;
            byte_latch <= rom_data;
        end
    end
    wire cpu_wait_n = !cart_read || byte_valid || rom_ready;
    wire gg_port = gg && addr[7:3] == 0;
    wire controller_sel = io_page == 3 || (gg_port && addr[2:0] <= 5);
    assign cpu_in = !iorq_n ? (!m1_n ? 8'hff : controller_sel ? io_data :
                               (io_page == 1 || io_page == 2) ? vdp_data : 8'hff) :
                    save_sel ? save_data : work_sel ? work_data :
                    byte_valid ? byte_latch : rom_data;
    T80s #(.T2Write(0)) cpu (
        .CLK(clk), .CEN(cpu_step), .RESET_n(!reset), .WAIT_n(cpu_wait_n),
        .BUSRQ_n(1'b1), .OUT0(1'b0), .NMI_n(gg || !pad[6]), .INT_n(irq_n),
        .A(addr), .DI(cpu_in), .DO(cpu_out), .MREQ_n(mreq_n), .IORQ_n(iorq_n),
        .M1_n(m1_n), .RD_n(rd_n), .WR_n(wr_n)
    );

    wire hl;
    io pads (
        .clk(clk), .RESET_n(!reset), .A(addr[7:0]), .D_in(cpu_out), .D_out(io_data),
        .RD_n(rd_n || !io_access || !controller_sel),
        .WR_n(wr_n || !io_access || io_page != 0 || (!addr[0] && !gg_port)),
        .gg(gg), .systeme(1'b0), .region(1'b0), .pal(1'b0), .HL_out(hl),
        .Pause(!pad[6]), .J1_up(!pad[0]), .J1_down(!pad[1]), .J1_left(!pad[2]),
        .J1_right(!pad[3]), .J1_tl(!pad[4]), .J1_tr(!pad[5]), .J1_th(1'b1),
        .J1_start(!pad[6]), .J1_coin(1'b1), .J1_a3(1'b1),
        .J2_up(1'b1), .J2_down(1'b1), .J2_left(1'b1), .J2_right(1'b1),
        .J2_tl(1'b1), .J2_tr(1'b1), .J2_th(1'b1), .J2_start(1'b1),
        .J2_coin(1'b1), .J2_a3(1'b1), .E0Type(2'd0), .E1Use(1'b0), .E2Use(1'b0),
        .E0(8'd0), .F2(8'd0), .F3(8'd0), .has_paddle(1'b0), .has_pedal(1'b0),
        .paddle(8'd0), .paddle2(8'd0), .pedal(8'd0)
    );

    reg [7:0] stereo;
    always @(posedge clk)
        if (reset) stereo <= 8'hff;
        else if (gg_port && addr[2:0] == 6 && io_access && !wr_n) stereo <= cpu_out;
    wire signed [10:0] psg_l, psg_r;
    jt89 psg (
        .clk(clk), .clk_en(cpu_ce), .rst(reset), .din(cpu_out),
        .wr_n(!io_access || io_page != 1 || wr_n), .mux(stereo),
        .soundL(psg_l), .soundR(psg_r)
    );
    assign audio_l = {psg_l, 5'b0};
    assign audio_r = {psg_r, 5'b0};

    reg [8:0] dot, line;
    wire [11:0] bgr;
    vdp #(.MAX_SPPL(7)) display (
        .clk_sys(clk), .reset_n(!reset), .ce_vdp(vdp_ce), .ce_pix(pixel_ce),
        .ce_sp(1'b0), .sp64(1'b0), .gg(gg), .ggres(1'b0), .se_bank(1'b0),
        .WR_direct(1'b0), .A_direct(6'd0), .A(addr[7:0]), .D_in(cpu_out),
        .RD_n(rd_n || !io_access || (io_page != 1 && io_page != 2)),
        .WR_n(wr_n || !io_access || io_page != 2), .D_out(vdp_data), .HL(hl),
        .IRQ_n(irq_n), .x(dot), .y(line), .color(bgr), .palettemode(1'b0),
        .black_column(1'b0), .ysj_quirk(1'b0), .smode_M1(mode224), .smode_M3(mode240)
    );

    // Native discontinuous VDP counters, including the line advance in HBlank.
    wire [8:0] height = mode224 ? 224 : mode240 ? 240 : 192;
    wire [8:0] gg_top = mode224 ? 40 : mode240 ? 48 : 24;
    wire visible_x = dot >= 1 && dot <= 256;
    wire visible_y = line < height;
    wire lcd = dot >= 49 && dot <= 208 && line >= gg_top && line < gg_top + 9'd144;
    always @(posedge clk) begin
        if (reset) begin
            dot <= 488;
            line <= 0;
            x <= 488;
            y <= 0;
            hblank <= 1;
            vblank <= 0;
            hsync <= 0;
            vsync <= 0;
            rgb <= 0;
        end else if (pixel_ce) begin
            dot <= dot == 295 ? 9'd466 : dot + 1'b1;
            if (dot == 487)
                if (mode224 && line == 234) line <= 485;
                else if (!mode224 && mode240 && line == 261) line <= 0;
                else if (!mode224 && !mode240 && line == 218) line <= 469;
                else line <= line + 1'b1;
            x <= dot;
            y <= line;
            hsync <= dot >= 281 && dot < 475;
            vsync <= mode224 ? line >= 488 && line < 491 :
                     mode240 ? line >= 258 && line < 261 : line >= 472 && line < 475;
            hblank <= !visible_x;
            vblank <= !visible_y;
            rgb <= visible_x && visible_y && (!gg || lcd) ?
                   {{2{bgr[3:0]}}, {2{bgr[7:4]}}, {2{bgr[11:8]}}} : 24'd0;
        end
    end
endmodule
