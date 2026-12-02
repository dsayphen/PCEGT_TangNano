`timescale 1ns/1ps
// Runs one cartridge image from sim/sega8_mappers.py on the real Z80 and
// board logic. The program reports each byte it reads by writing it to $DF00
// and ends by writing $DF01; the Python driver checks the reported bytes.
module tb_sega8_mappers;
    reg clk = 0;
    always #18.608 clk = !clk;
    reg reset = 1, media_change = 1;
    reg [4:0] mapper;
    integer size, fd, cycles = 0;
    string path;
    reg [7:0] rom [0:(1<<21)-1];
    wire [21:0] rom_addr;
    wire rom_rd;
    reg [7:0] rom_data;
    reg rom_ready = 0;
    sega8_machine dut (
        .clk(clk), .reset(reset), .gg(1'b0), .pause(1'b0), .mapper(mapper),
        .media_change(media_change), .pad(7'd0), .rom_addr(rom_addr), .rom_rd(rom_rd),
        .rom_data(rom_data), .rom_ready(rom_ready), .pixel_ce(), .x(), .y(), .rgb(),
        .hsync(), .vsync(), .hblank(), .vblank(), .mode224(), .mode240(),
        .audio_l(), .audio_r()
    );
    // Same handshake as the SDRAM cache: one request, one ready pulse.
    always @(posedge clk) begin
        rom_ready <= rom_rd && !rom_ready;
        if (rom_rd && !rom_ready) rom_data <= rom[rom_addr & (size - 1)];
    end
    always @(posedge clk) if (!reset) begin
        cycles <= cycles + 1;
        if (cycles > 4000000) $fatal(1, "timeout at PC-side address %h", dut.addr);
        if (dut.wr && dut.addr == 16'hdf00) $display("LOG %02x", dut.d);
        if (dut.wr && dut.addr == 16'hdf01) begin
            $display("DONE");
            $finish;
        end
    end
    initial begin
        if (!$value$plusargs("ROM=%s", path) || !$value$plusargs("SIZE=%d", size) ||
            !$value$plusargs("MAPPER=%d", mapper))
            $fatal(1, "usage: +ROM=<image> +SIZE=<bytes> +MAPPER=<board>");
        fd = $fopen(path, "rb");
        if (!fd || $fread(rom, fd) != size) $fatal(1, "cannot read %s", path);
        $fclose(fd);
        repeat (100) @(posedge clk);
        @(negedge clk);
        reset = 0;
        media_change = 0;
    end
endmodule
