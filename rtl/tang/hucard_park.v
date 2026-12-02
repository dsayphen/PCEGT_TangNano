// Non-PCE profiles still share the powered GT slot. Once per configuration,
// clock 24 ones into its 595 chain and latch them, without sampling a card.
module hucard_park(input wire clk, output wire ser, sclk, rclk, ld);
    reg [6:0] ticks = 0;
    reg serial_clk = 0, latch_clk = 0;
    always @(posedge clk) begin
        if (ticks != 7'd99) ticks <= ticks + 1'b1;
        serial_clk <= ticks < 96 && ticks[1];
        latch_clk <= ticks == 97 || ticks == 98;
    end
    assign ser = 1'b1;
    assign ld = 1'b1;
    assign sclk = serial_clk;
    assign rclk = latch_clk;
endmodule
