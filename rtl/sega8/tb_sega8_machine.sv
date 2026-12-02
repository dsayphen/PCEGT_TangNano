`timescale 1ns/1ps
module tb_sega8_machine;
    reg clk = 0, reset = 1, gg = 0, pause = 0;
    reg [7:0] rom_data = 0;
    reg rom_ready = 0;
    wire [21:0] rom_addr;
    wire rom_rd, pixel_ce, hblank, vblank;
    wire [8:0] x, y;
    wire [23:0] rgb;
    always #(500_000_000.0 / 26_870_192) clk = !clk;
    sega8_machine dut (
        .clk(clk), .reset(reset), .gg(gg), .pause(pause), .mapper(5'd0), .media_change(1'b0),
        .pad(7'd0),
        .rom_addr(rom_addr), .rom_rd(rom_rd), .rom_data(rom_data), .rom_ready(rom_ready),
        .pixel_ce(pixel_ce), .hblank(hblank), .vblank(vblank), .x(x), .y(y), .rgb(rgb)
    );

    task check_cadence;
        integer i, p, v, c, last_p, last_v, last_c;
        begin
            p=0; v=0; c=0;
            for (i=0; i<45; i=i+1) begin
                @(posedge clk);
                if (pixel_ce) begin
                    if (p && i-last_p != 5) $fatal(1, "irregular pixel clock");
                    last_p=i; p=p+1;
                end
                if (dut.vdp_ce) begin
                    if (v && i-last_v != 2 && i-last_v != 3) $fatal(1, "irregular VDP clock");
                    last_v=i; v=v+1;
                end
                if (dut.cpu_ce) begin
                    if (c && i-last_c != 7 && i-last_c != 8) $fatal(1, "irregular CPU clock");
                    last_c=i; c=c+1;
                end
            end
            if (p != 9 || v != 18 || c != 6) $fatal(1, "incorrect console clock rates");
        end
    endtask

    // Sample on the clock after the presentation edge, just like the scaler.
    task next_pixel;
        begin
            @(posedge clk);
            while (!pixel_ce) @(posedge clk);
            @(negedge clk);
        end
    endtask

    task check_line(input [8:0] line_number, input is_gg);
        integer i;
        reg lcd;
        begin
            while (!(x == 0 && y == line_number)) next_pixel();
            for (i = 1; i <= 256; i = i+1) begin
                next_pixel();
                lcd = !is_gg || (i >= 49 && i <= 208 && line_number >= 24);
                if (x !== i[8:0] || y !== line_number || hblank !== 0 || vblank !== 0 ||
                    rgb !== (lcd ? 24'hff3388 : 24'd0))
                    $fatal(1, "line %0d pixel %0d: x=%d blank=%b rgb=%h", line_number,i,x,hblank,rgb);
            end
            next_pixel();
            if (hblank !== 1 || rgb !== 0) $fatal(1, "active width exceeds 256");
        end
    endtask

    initial begin
        repeat (8) @(negedge clk);
        reset = 0;
        check_cadence();
        wait (rom_rd);
        if (rom_addr !== 0) $fatal(1, "first opcode not at address zero");
        // Test the wrapper's BGR conversion/crop independently of game content.
        force dut.bgr = 12'h83f;
        check_line(1, 0);
        if (!rom_rd || rom_addr !== 0) $fatal(1, "CPU advanced on cache miss");
        @(negedge clk);
        pause = 1;
        rom_ready = 1;
        rom_data = 8'h00; // NOP
        @(negedge clk);
        rom_ready = 0;
        rom_data = 8'hc7; // invalid after handshake; must not replace the NOP
        repeat (45) begin
            @(negedge clk);
            if (rom_rd || rom_addr !== 0) $fatal(1, "repeated request while paused");
        end
        pause = 0;
        wait (rom_rd);
        if (rom_addr !== 1) $fatal(1, "CPU did not consume the saved opcode");
        @(negedge clk);
        reset = 1;
        gg = 1;
        repeat (8) @(negedge clk);
        reset = 0;
        check_line(23, 1);
        check_line(24, 1);
        release dut.bgr;
        $display("PASS: 26.87 MHz cadence, fetch wait/response, CPU pause, RGB order and SMS/GG aperture");
        $finish;
    end
    initial begin
        repeat (50000) @(posedge clk);
        $fatal(1, "timeout x=%d y=%d rom_rd=%b addr=%h", x,y,rom_rd,rom_addr);
    end
endmodule
