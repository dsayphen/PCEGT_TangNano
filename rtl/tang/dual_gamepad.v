//
// One controller port, two protocols on the same pins.
//
//   pin | SNES pad (pce_mode = 0) | PC Engine GT pad (pce_mode = 1)
//   ----+-------------------------+--------------------------------
//    27 | CLOCK  (pad_clk)        | SEL (pad_clk)
//    28 | LATCH  (pad_latch)      | CLR (pad_latch)
//    25 | DATA   (pad_data[0])    | D0  (pad_data[0])
//    26 |   -                     | D1  (pad_data[1])
//    30 |   -                     | D2  (pad_data[2])
//    31 |   -                     | D3  (pad_data[3])
//
// The firmware selects the protocol (S2 toggles it, the choice is stored in
// /config/system.cfg).  The idle reader is held in reset, so its outputs stay
// at their idle levels and its buttons read as released.  Both readers report
// the SNES bit order, so the cores do not need to know which pad is plugged.
//

module dual_gamepad #(
    parameter TICK_DIV = 256,               // snes_gamepad half clock period
    parameter integer CLOCK_HZ = 43_200_000 // gt_gamepad scan timing
) (
    input  wire        clk,
    input  wire        resetn,
    input  wire        pce_mode,

    output wire        pad_clk,
    output wire        pad_latch,
    input  wire [3:0]  pad_data,

    output wire [11:0] buttons     // 1 = pressed, SNES bit order
);

wire        snes_clk, snes_latch, gt_sel, gt_clr;
wire [11:0] snes_buttons, gt_buttons;

snes_gamepad #(.TICK_DIV(TICK_DIV)) u_snes (
    .clk      (clk),
    .resetn   (resetn && !pce_mode),
    .pad_latch(snes_latch),
    .pad_clk  (snes_clk),
    .pad_data (pad_data[0]),
    .buttons  (snes_buttons)
);

gt_gamepad #(.CLOCK_HZ(CLOCK_HZ)) u_gt (
    .clk     (clk),
    .resetn  (resetn && pce_mode),
    .pad_sel (gt_sel),
    .pad_clr (gt_clr),
    .pad_data(pad_data),
    .buttons (gt_buttons)
);

assign pad_clk   = pce_mode ? gt_sel : snes_clk;
assign pad_latch = pce_mode ? gt_clr : snes_latch;
assign buttons   = pce_mode ? gt_buttons : snes_buttons;

endmodule
