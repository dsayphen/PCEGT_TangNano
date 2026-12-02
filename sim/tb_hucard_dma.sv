`timescale 1ns/1ps
// Reuse the board's real IOSys-to-SDRAM path; drive the Pico's MMIO bus in
// place of its firmware. Both benches use the same physical slot model.
module tb_hucard_dma #(parameter PROFILE = 1);
    tb_iosys board();
    defparam board.dut.HUCARD_ENABLE = 1;
    defparam board.dut.CORE_ID = PROFILE;
    defparam board.dut.ROM_CLEAR_ENABLE = 0;
    defparam board.flash.HEXFILE = "";
    wire clk = board.clk;
    wire park_ser, park_clk, park_rclk, park_ld;
    hucard_park park(clk, park_ser, park_clk, park_rclk, park_ld);
    integer park_edges = 0, park_latches = 0;
    always @(posedge park_clk) begin
        if (!park_ser || !park_ld || park_latches) $fatal(1, "inactive profile drove slot");
        park_edges++;
    end
    always @(posedge park_rclk) begin
        if (park_edges != 24 || park_latches) $fatal(1, "unsafe inactive profile latch");
        park_latches++;
    end
    tri1 qh;
    hucard_slot_model slot(1'b1, 1'b1, board.dut.huc_ser, board.dut.huc_clk,
                           board.dut.huc_rclk, board.dut.huc_ld, qh);

    reg [31:0] address, value;
    reg selected = 0;
    task wr(input [7:0] port_num, input [31:0] v);
        @(negedge clk);
        address = 32'h02000000 + port_num; value = v; selected = 1;
        @(posedge clk);
        while (!board.dut.mem_ready) @(posedge clk);
        @(negedge clk);
        selected = 0;
    endtask
    task transfer(input [19:0] source, input [19:0] count, input [4:0] cmd);
        wr('hf0, source);
        wr('hf4, count);
        wr('hf8, cmd);
        wait (board.dut.hc_busy);
        wait (!board.dut.hc_busy);
    endtask
    initial begin
        force board.dut.flash_st = 0;
        force board.dut.mem_wstrb = 4'hf;
        force board.dut.mem_valid = selected;
        force board.dut.mem_addr = address;
        force board.dut.mem_wdata = value;
        force board.dut.huc_qh = qh;
        wait (board.resetn && board.sdram_init_done && !board.dut.hc_busy);
        if (board.dut.hc_cold !== 1) $fatal(1, "cold boot not armed");
        transfer('h40, 4, 'h09);  // CRC-only probe must not append to SDRAM
        if (board.dut.rl_addr !== 0 || slot.pins !== 'hffffff) $fatal(1, "probe wrote data");
        if (PROFILE != 1) begin
            // Even a stale streaming or bank command must not affect the
            // SD loader, the mapper, or the running CD mode in a probe build.
            wr('h30, 1); wr('h38, 4); wr('h34, 32'hdecafbad); wr('h30, 0);
            wait (!board.loading);
            wr('h4c, 16);
            transfer(0, 8, 'h19);
            if (board.dut.hc_crc !== 32'h9ae0daaf) $fatal(1, "read-only prefix CRC");
            wr('hf0, 'h1ff1); wr('hf8, 2);
            repeat (450) @(posedge clk);
            wr('hf8, 'h80); wait (!board.dut.hc_busy);
            if (board.dut.hc_crc !== 0 || board.dut.rl_addr !== 4 || !board.image_valid ||
                board.loading || !board.dut.cd_mode || board.sd.mem[0] !== 32'hdecafbad ||
                slot.bank !== 0 || slot.pins !== 'hffffff)
                $fatal(1, "notification changed CD, SDRAM or slot mapper");
            $display("tb_hucard_dma CD read-only PASSED");
            $finish;
        end
        wr('h30, 1); wr('h38, 8);
        transfer(0, 3, 'h19);
        transfer(3, 5, 'h11); // continue the same image and CRC ("12345678")
        if (board.image_valid !== 0 || board.dut.rl_addr !== 8 ||
            board.dut.hc_crc !== 32'h9ae0daaf) $fatal(1, "length/CRC/early release");
        wr('h30, 0);
        wait (!board.loading);
        if (!board.image_valid || !board.ld_idle ||
            board.sd.mem[0] !== 32'h34333231 || board.sd.mem[1] !== 32'h38373635)
            $fatal(1, "SDRAM mismatch after HuCard DMA");
        wr('h30, 1); wr('hf0, 0); wr('hf4, 8); wr('hf8, 'h19);
        wait (board.dut.rl_addr == 1); wr('hf8, 'h80);
        wait (!board.dut.hc_busy);
        if (board.image_valid !== 0 || board.loading !== 0 || slot.pins !== 'hffffff)
            $fatal(1, "abort published partial image or left slot active");
        wr('h30, 1); wr('h34, 32'hdecafbad); wr('h30, 0);
        wait (!board.loading);
        if (board.sd.mem[0] !== 32'hdecafbad) $fatal(1, "subsequent SD load failed");
        wr('h4c, 8); // firmware return-to-browser command
        wait (board.dut.system_reset);
        @(negedge clk); board.resetn = 0;
        repeat (3) @(negedge clk);
        board.resetn = 1;
        wait (!board.dut.hc_busy);
        if (board.dut.hc_cold !== 0) $fatal(1, "browser reboot rearmed cartridge");
        if (park_latches != 1 || park_clk || park_rclk) $fatal(1, "parked slot not idle");
        $display("tb_hucard_dma PASSED");
        $finish;
    end
    initial #1000000 $fatal(1, "HuCard DMA timeout");
endmodule
