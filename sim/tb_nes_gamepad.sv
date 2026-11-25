`timescale 1ns/1ps

// Model the CN800 multiplexer at the pins and read the resulting NES port.
module tb_nes_gamepad;
    reg clk = 0;
    reg resetn = 0;
    reg connected = 0;
    reg [7:0] buttons = 0;     // Right, Left, Down, Up, Run, Select, II, I
    reg overlay = 0;
    reg [2:0] strobe = 0;
    reg [1:0] read_clock = 0;
    integer button_index;

    always #5 clk = ~clk;

    wire sel, clr;
    wire [3:0] data = !connected ? 4'hf : clr ? 4'h0 :
                      sel ? ~{buttons[6:5], buttons[7], buttons[4]} : ~buttons[3:0];
    top_tang_nano20k_nesgb dut (.pad_sel(sel), .pad_clr(clr), .pad_data(data));
    defparam dut.u_pad.CLOCK_HZ = 1_000_000;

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
            while (dut.pad_buttons !== value && timeout < 40000) begin
                @(negedge clk);
                timeout = timeout + 1;
            end
            check(dut.pad_buttons === value, "GT scan must report the pressed buttons");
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
        force dut.sys_resetn = resetn;
        force dut.osd_active = overlay;
        force dut.joypad_out = strobe;
        force dut.joypad_clock = read_clock;

        repeat (3) @(negedge clk);
        check(clr && sel && dut.pad_buttons === 0, "reset must release all keys");
        resetn = 1;
        @(negedge clr);
        @(negedge sel);
        @(posedge clr);
        wait_pad(0);
        latch_buttons;
        read_buttons(8'h00);

        connected = 1;
        for (button_index = 0; button_index < 8; button_index = button_index + 1) begin
            buttons = 8'b1 << button_index;
            wait_pad({3'b0, buttons[0], buttons[7:2], 1'b0, buttons[1]});
            latch_buttons;
            read_buttons(buttons);
            check(dut.gb_key === {buttons[3:0],buttons[5:4],buttons[6],buttons[7]},
                  "Game Boy must see I and II as separate A and B keys");
        end

        buttons = 8'hff;
        wait_pad(12'h1fd);
        latch_buttons;
        read_buttons(8'hff);

        overlay = 1;
        latch_buttons;
        read_buttons(8'h00);
        check(dut.gb_key === 0 && dut.menu_buttons[8] && dut.menu_buttons[0],
              "overlay must keep I/II for the menu only");
        overlay = 0;
        latch_buttons;
        read_buttons(8'hff);
        connected = 0;
        wait_pad(0);
        latch_buttons;
        read_buttons(0);

        $display("tb_nes_gamepad PASSED");
        $finish;
    end

    initial begin
        #20000000;
        $fatal(1, "controller test timed out");
    end
endmodule
