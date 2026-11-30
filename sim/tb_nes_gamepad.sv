`timescale 1ns/1ps

// Drives the physical SNES pad pins of the NES+GB top and checks the NES
// $4016/$4017 serial data seen by the core.
module tb_nes_gamepad;
    reg clk = 0;
    reg [11:0] buttons = 0;     // 1 = pressed, SNES order B,Y,Sel,Start,U,D,L,R,A,X,L,R
    reg overlay = 0;
    reg [2:0] strobe = 0;
    reg [1:0] read_clock = 0;
    reg [15:0] pad_shift = 16'hffff;
    integer button_index;
    reg [7:0] expected;

    wire pad_bit = pad_shift[0];

    // PC Engine GT pad model: CLR high blanks the multiplexer, SEL high
    // selects the directions {Left, Down, Right, Up}, SEL low the buttons
    // {Run, Select, II, I}. Active-low outputs.
    reg gt_mode = 0;
    reg [3:0] gt_dirs = 0, gt_keys = 0;
    wire [3:0] gt_data = dut.pad_latch ? 4'h0 : dut.pad_clk ? ~gt_dirs : ~gt_keys;
    wire [3:0] pad_pins = gt_mode ? gt_data : {3'b111, pad_bit};

    always #5 clk = ~clk;

    top_tang_nano20k_nesgb dut ();
    // Shorter GT scan period keeps the run time close to the SNES checks.
    defparam dut.u_pad.u_gt.CLOCK_HZ = 2_400_000;

    // SNES controller model: active-low serial data, loaded on LATCH,
    // advanced on each rising CLK edge, 1 after the 16th bit.
    always @(posedge dut.pad_latch)
        pad_shift <= {4'hf, ~buttons};
    always @(posedge dut.pad_clk)
        if (!dut.pad_latch)
            pad_shift <= {1'b1, pad_shift[15:1]};

    task check(input condition, input [511:0] message);
        if (condition !== 1'b1) begin
            $display("FAIL: %0s", message);
            $fatal(1);
        end
    endtask

    task wait_pad(input [11:0] value);
        integer timeout;
        begin
            timeout = 0;
            while (dut.pad_buttons !== value && timeout < 100000) begin
                @(negedge clk);
                timeout = timeout + 1;
            end
            check(dut.pad_buttons === value, "pad scan must report the pressed buttons");
        end
    endtask

    task latch_buttons;
        begin
            @(negedge clk);
            strobe = 1;
            repeat (3) @(negedge clk);
            strobe = 0;
        end
    endtask

    task read_buttons(input [7:0] value);
        integer serial_index;
        reg serial_value;
        begin
            for (serial_index = 0; serial_index < 10; serial_index = serial_index + 1) begin
                serial_value = serial_index < 8 ? value[serial_index] : 1'b1;
                check(dut.joypad1_data === {4'b0000, serial_value},
                      "port 1 serial bit and inactive expansion lines");
                check((|dut.joypad1_data[1:0]) === serial_value,
                      "Famicom-compatible read must match standard NES read");
                check(dut.joypad2_data === 5'b00000,
                      "unconnected port 2 must report no buttons");
                read_clock = 1;
                repeat (3) @(negedge clk);
                check(dut.joypad1_data[0] === serial_value,
                      "serial data remains stable throughout the read");
                read_clock = 0;
                repeat (3) @(negedge clk);
            end
        end
    endtask

    initial begin
        force dut.mclk = clk;
        force dut.sys_resetn = 1'b1;
        force dut.pad_type = gt_mode;
        force dut.pad_data = pad_pins;
        force dut.osd_active = overlay;
        force dut.joypad_out = strobe;
        force dut.joypad_clock = read_clock;

        wait_pad(12'h000);
        latch_buttons;
        read_buttons(8'h00);

        for (button_index = 0; button_index < 12; button_index = button_index + 1) begin
            buttons = 12'b1 << button_index;
            expected = 0;
            if (button_index < 8)
                expected[button_index] = 1;
            else if (button_index == 8)
                expected[0] = 1;
            else if (button_index == 9)
                expected[1] = 1;
            wait_pad(buttons);
            latch_buttons;
            read_buttons(expected);
        end

        buttons = 12'hfff;
        wait_pad(buttons);
        latch_buttons;
        read_buttons(8'hff);

        overlay = 1;
        latch_buttons;
        read_buttons(8'h00);
        overlay = 0;
        latch_buttons;
        read_buttons(8'hff);

        // Same pins, PC Engine GT protocol.
        buttons = 0;
        gt_mode = 1;
        wait_pad(12'h000);
        gt_dirs = 4'b0001; gt_keys = 4'b0001;          // Up + I
        wait_pad(12'h110);
        latch_buttons;
        read_buttons(8'h11);                           // NES A + Up
        gt_dirs = 4'b1110; gt_keys = 4'b1110;          // Left/Down/Right + Run/Select/II
        wait_pad(12'h0ed);
        latch_buttons;
        read_buttons(8'hee);                           // II is NES B
        gt_dirs = 4'b1111; gt_keys = 4'b1111;
        wait_pad(12'h1fd);
        latch_buttons;
        read_buttons(8'hff);
        // The idle SNES reader must not drive the shared clock and latch pins.
        check(dut.u_pad.snes_clk === 1'b1 && dut.u_pad.snes_latch === 1'b0,
              "SNES reader held idle in GT mode");

        // Back to SNES: GT buttons must not stick.
        gt_mode = 0;
        wait_pad(12'h000);
        buttons = 12'h101;
        wait_pad(12'h101);

        $display("tb_nes_gamepad PASSED");
        $finish;
    end

    initial begin
        #20000000;
        $fatal(1, "controller test timed out");
    end
endmodule
