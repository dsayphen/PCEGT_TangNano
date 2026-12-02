// CN800: scan the GT's active-low multiplexer once per video-frame interval.
// Keep SEL and CLR pulses at frame rate for the board's hardware turbo divider.
module gt_gamepad #(
    parameter integer CLOCK_HZ = 43_200_000
) (
    input  wire        clk,
    input  wire        resetn,
    output reg         pad_sel,
    output reg         pad_clr,
    input  wire [3:0]  pad_data,
    output reg  [11:0] buttons
);
localparam integer PERIOD = CLOCK_HZ / 60;
localparam integer SETTLE = (CLOCK_HZ + 249_999) / 250_000; // at least 4 us
reg [$clog2(PERIOD)-1:0] count;
reg [3:0] meta, synced, directions;

always @(posedge clk) begin
    meta <= pad_data;
    synced <= meta;
    if (!resetn) begin
        count <= 0;
        pad_sel <= 1;
        pad_clr <= 1;
        directions <= 0;
        buttons <= 0;
    end else if (count == PERIOD - 1) begin
        count <= 0;
        pad_sel <= 1;
        pad_clr <= 1;
    end else begin
        count <= count + 1'b1;
        case (count)
            SETTLE: pad_clr <= 0;
            2*SETTLE: begin
                directions <= ~synced; // Left, Down, Right, Up
                pad_sel <= 0;
            end
            // Existing menu/core bit order: R L X A Right Left Down Up Start Select Y B.
            3*SETTLE: buttons <= {3'b000, ~synced[0], directions[1], directions[3:2],
                                  directions[0], ~synced[3:2], 1'b0, ~synced[1]};
        endcase
    end
end
endmodule
