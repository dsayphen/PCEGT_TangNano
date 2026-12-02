`timescale 1ns/1ps
module tb_sega8_roms;
    reg clk = 0;
    always #18.608 clk = !clk;
    wire [31:0] dq;
    wire [10:0] a;
    wire [1:0] ba;
    wire [3:0] dqm;
    wire sdclk, cke, cs, ras, cas, we;
    wire huc_ser, huc_clk, huc_rclk, huc_ld;
    integer slot_clocks = 0, slot_latches = 0;
    always @(posedge huc_clk) begin
        if ({huc_ser,huc_ld} !== 2'b11) $fatal(1,"unsafe HuCard shift");
        slot_clocks = slot_clocks + 1;
    end
    always @(posedge huc_rclk) begin
        if (slot_clocks != 24) $fatal(1,"unsafe HuCard latch");
        slot_latches = slot_latches + 1;
    end
    top_tang_nano20k_sega8 dut (
        .sys_clk(clk), .s1(1'b0), .s2(1'b0), .pad_data(4'hf),
        .huc_qh(1'b0), .huc_ser(huc_ser), .huc_clk(huc_clk), .huc_rclk(huc_rclk), .huc_ld(huc_ld),
        .uart_rx(1'b1), .flash_spi_miso(1'b1), .sd_dat0(1'b1),
        .O_sdram_clk(sdclk), .O_sdram_cke(cke), .O_sdram_cs_n(cs),
        .O_sdram_cas_n(cas), .O_sdram_ras_n(ras), .O_sdram_wen_n(we),
        .IO_sdram_dq(dq), .O_sdram_addr(a), .O_sdram_ba(ba), .O_sdram_dqm(dqm)
    );
    sdram_model #(.READ_HOLD_CYCLES(1)) ram (
        .DQ(dq), .A(a), .BA(ba), .DQM(dqm), .nCS(cs), .nRAS(ras),
        .nCAS(cas), .nWE(we), .CLK(sdclk), .CKE(cke), .clk(clk)
    );
    reg [7:0] image [0:8191];
    reg [31:0] addr, data;
    reg bus = 0;
    reg [11:0] pad = 0;
    // Replace only the MMIO bus master and physical pad. Both loads go
    // through the production IOSys byte packer, SDRAM pins and Z80 bus.
    task wr(input [7:0] offset, input [31:0] value);
        begin
            @(negedge clk);
            addr = 32'h02000000 + offset; data = value; bus = 1;
            @(posedge clk);
            while (!dut.menu.mem_ready) @(posedge clk);
            @(negedge clk); bus = 0;
        end
    endtask
    task load(input string path, input bit gg);
        integer fd, i;
        begin
            fd = $fopen(path, "rb");
            if (!fd || $fread(image, fd) != 8192) $fatal(1, "invalid cartridge %s", path);
            $fclose(fd);
            wr('h30, gg ? 5 : 1);
            wr('h38, 8192);
            for (i=0; i<8192; i=i+4)
                wr('h34, {image[i+3],image[i+2],image[i+1],image[i]});
            wr('h30, 0);
            wait(dut.running);
            if (dut.gg !== gg) $fatal(1, "wrong loader mode");
        end
    endtask
    // The test ROM sets a solid backdrop. Check entire border and active
    // lines on both sides of the LCD aperture, not just a center pixel.
    task native_line(input integer line_no, input bit gg, input [23:0] color);
        integer i;
        reg inside_lcd;
        begin
            wait (dut.machine.x == 0 && dut.machine.y == line_no);
            for (i=1; i<=256; i=i+1) begin
                wait (dut.machine.x == i);
                @(negedge clk);
                inside_lcd = !gg || (i >= 49 && i <= 208 && line_no >= 24 && line_no < 168);
                if (dut.rgb !== (inside_lcd ? color : 24'd0) || dut.hblank || dut.vblank)
                    $fatal(1, "native (%0d,%0d): got %h expected %h", i,line_no,dut.rgb,inside_lcd ? color : 24'd0);
            end
        end
    endtask
    task output_line(input bit gg, input [23:0] color);
        integer i;
        reg lit;
        begin
            wait(dut.pixel_x == 0 && dut.pixel_y == 250);
            for (i=0;i<640;i=i+1) begin
                wait(dut.pixel_x == i);
                @(negedge dut.clk_pixel);
                lit = gg ? (i>=160 && i<480) : (i>=64 && i<576);
                if (!dut.de || dut.out_rgb !== (lit ? color : 24'd0))
                    $fatal(1,"HDMI line 250 x=%0d rgb=%h expected=%h; source line=%0d",
                           i,dut.out_rgb,lit ? color : 24'd0,dut.machine.y);
            end
        end
    endtask
    initial begin
        force dut.menu.mem_valid = bus;
        force dut.menu.mem_addr = addr;
        force dut.menu.mem_wdata = data;
        force dut.menu.mem_wstrb = 4'hf;
        force dut.rv_valid = 0; // no flash bootstrap competing with the test bus master
        force dut.buttons = pad;
        wait(dut.init_done);
        repeat(5) @(posedge clk);
        wr('h44,0);
        wr('h00,32'h02000000); // deselect overlay
        load("sim/gen/sega8/palette-start.sms",0);
        native_line(8,0,24'haa5500);
        pad = 12'h008;
        native_line(14,0,24'h0000ff);
        output_line(0,24'h0000ff);
        $display("PASS .sms: Z80 boot from SDRAM, SMS CRAM, 256-pixel line, Pause NMI and HDMI");
        pad = 0;
        load("sim/gen/sega8/palette-start.gg",1);
        native_line(23,1,24'h1155bb);
        native_line(24,1,24'h1155bb);
        pad = 12'h008;
        native_line(32,1,24'h22cc33);
        output_line(1,24'h22cc33);
        native_line(167,1,24'h22cc33);
        native_line(168,1,24'h22cc33);
        $display("PASS .gg: Z80 reboot from SDRAM, 12-bit CRAM, 160x144 LCD, Start port and HDMI");
        if (slot_clocks != 24 || slot_latches != 1 || {huc_ser,huc_clk,huc_rclk,huc_ld} !== 4'b1001)
            $fatal(1,"Sega core did not leave the HuCard slot parked");
        $finish;
    end
    initial begin
        #100000000;
        $fatal(1,"ROM simulation timed out (gg=%b running=%b)",dut.gg,dut.running);
    end
endmodule

// Only the board's clock and I/O primitives are replaced. Pixel checks
// sample the final RGB/de bus before TMDS serialization.
module megadrive_pll(input clkin, output mclk,clk_sdram,clk_z80,clk_serial,locked,video_locked,
                     output reg clk_pixel=0);
    assign mclk=0, clk_sdram=0, clk_z80=clkin, clk_serial=0, locked=1, video_locked=1;
    always #16.103 clk_pixel = !clk_pixel;
endmodule
module IOBUF(input I,OEN, output O, inout IO);
    assign IO=OEN ? 1'bz : I, O=IO;
endmodule
module OSER10(output Q,input D0,D1,D2,D3,D4,D5,D6,D7,D8,D9,PCLK,FCLK,RESET);
    assign Q=D0;
endmodule
module ELVDS_OBUF(input I, output O,OB);
    assign O=I, OB=~I;
endmodule
