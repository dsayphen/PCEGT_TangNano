`timescale 1ns/1ps

// 43.2 MHz system clock. The 595 chain shifts MSB first, and its outputs
// change only on RCLK. The 165 presents D7 before the first rising CLK.
module hucard_reader #(parameter WRITE_ENABLE = 1) (
    input  wire        clk, resetn, start,
    input  wire [1:0]  op,
    input  wire [19:0] addr, length,
    input  wire        reverse_bits, crc_reset,
    output wire        busy,
    output reg         slot_present, all_ff,
    output wire [31:0] crc,
    output reg  [7:0]  last_byte,
    output wire [7:0]  data,
    output reg         valid,
    input  wire        ready,

    output reg         sclk, rclk, ld,
    output wire        ser,
    input  wire        qh
);
    // {RST_n, WR_n, RD_n, CE_n, A[19:0]}
    localparam [23:0] SAFE = 24'hffffff;
    localparam [3:0] READ = 4'b1100, WR_SETUP = 4'b1110, WR_LOW = 4'b1010;
    localparam [2:0] IDLE = 0, SHIFT = 1, LOAD = 2, LD_PULSE = 3,
                     LATCH = 4, ROUTE = 5;
    // Action after the current 24-bit word has been latched.
    localparam [2:0] FINISH = 0, PROBE = 1, READ_ADDR = 2,
                     WRITE_SETUP = 3, WRITE_LOW = 4, WRITE_HOLD = 5;

    reg [2:0] state, frame;
    reg [1:0] phase;
    reg [4:0] bits_left;
    reg [23:0] tx;
    reg [19:0] cart_addr, remaining;
    reg capture;
    reg qh_meta, qh_sync;
    reg [6:0] rx;
    wire [7:0] raw_byte = {rx, qh_sync};
    wire [7:0] reversed_byte = {raw_byte[0], raw_byte[1], raw_byte[2], raw_byte[3],
                                raw_byte[4], raw_byte[5], raw_byte[6], raw_byte[7]};
    wire [7:0] out_byte = reverse_bits ? reversed_byte : raw_byte;
    reg [31:0] crc_state;
    reg [7:0] crc_byte;
    reg [3:0] crc_left;
    wire feedback = crc_state[0] ^ crc_byte[0];

    assign busy = state != IDLE;
    assign ser = tx[23];
    assign data = last_byte;
    assign crc = ~crc_state;

    always @(posedge clk) begin
        qh_meta <= qh;
        qh_sync <= qh_meta;
    end

    always @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            // First wake is a safe write, not a probe. Don't latch the unknown
            // power-up contents of the external shift register.
            state <= SHIFT;
            frame <= FINISH;
            tx <= SAFE;
            bits_left <= 24;
            phase <= 0;
            capture <= 0;
            sclk <= 0;
            rclk <= 0;
            ld <= 1;
            slot_present <= 0;
            valid <= 0;
            last_byte <= 0;
            all_ff <= 1;
            crc_state <= 32'hffffffff;
            crc_left <= 0;
        end else begin
            if (valid && ready)
                valid <= 0;
            if (crc_left != 0) begin
                crc_state <= (crc_state >> 1) ^ (feedback ? 32'hedb88320 : 32'd0);
                crc_byte <= crc_byte >> 1;
                crc_left <= crc_left - 1'b1;
                if (crc_left == 1)
                    valid <= 1;
            end

            case (state)
                IDLE: if (start) begin
                    case (op)
                        0: begin tx <= SAFE; frame <= PROBE; state <= SHIFT; end
                        1: if (length != 0) begin
                            cart_addr <= addr;
                            remaining <= length - 1'b1;
                            tx <= {READ, addr};
                            frame <= READ_ADDR;
                            all_ff <= 1;
                            if (crc_reset) crc_state <= 32'hffffffff;
                            state <= SHIFT;
                        end
                        2: if (WRITE_ENABLE) begin tx <= {WR_SETUP, addr}; frame <= WRITE_SETUP; state <= SHIFT; end
                        default: ; // Reserved: no bus activity.
                    endcase
                end

                SHIFT: begin
                    phase <= phase + 1'b1;
                    if (phase == 1)
                        sclk <= 1;
                    if (phase == 3) begin
                        // qh_sync now holds QH sampled by qh_meta on phase 1,
                        // just before the serial rising edge reached the 165.
                        if (capture && bits_left <= 8) begin
                            rx <= raw_byte[6:0];
                            if (bits_left == 1) begin
                                last_byte <= out_byte;
                                all_ff <= all_ff && (&out_byte);
                                crc_byte <= out_byte;
                                crc_left <= 8;
                            end
                        end
                        sclk <= 0;
                        tx <= {tx[22:0], 1'b1};
                        bits_left <= bits_left - 1'b1;
                        if (bits_left == 1)
                            state <= LATCH;
                        else if (capture && bits_left == 9)
                            state <= LOAD;
                    end
                end

                // While the current address was on the card, the first 16
                // clocks of the *next* word gave it >1.48 us to settle. Pause
                // CLK low for parallel load; read QH during the final 8 clocks.
                LOAD: if (!valid || ready) begin
                    ld <= 0;
                    state <= LD_PULSE;
                end
                LD_PULSE: begin
                    phase <= phase + 1'b1;
                    if (phase == 1) begin
                        ld <= 1;
                        phase <= 0;
                        state <= SHIFT;
                    end
                end

                LATCH: begin
                    rclk <= 1;
                    phase <= phase + 1'b1;
                    if (phase == 1)
                        state <= ROUTE;
                end
                ROUTE: begin
                    rclk <= 0;
                    phase <= 0;
                    bits_left <= 24;
                    capture <= 0;
                    case (frame)
                        READ_ADDR: begin
                            capture <= 1;
                            if (remaining != 0) begin
                                cart_addr <= cart_addr + 1'b1;
                                remaining <= remaining - 1'b1;
                                tx <= {READ, cart_addr + 1'b1};
                            end else begin
                                tx <= SAFE;
                                frame <= FINISH;
                            end
                            state <= SHIFT;
                        end
                        WRITE_SETUP: begin
                            tx <= {WR_LOW, addr};
                            frame <= WRITE_LOW;
                            state <= SHIFT;
                        end
                        WRITE_LOW: begin
                            tx <= {WR_SETUP, addr};
                            frame <= WRITE_HOLD;
                            state <= SHIFT;
                        end
                        WRITE_HOLD: begin
                            tx <= SAFE;
                            frame <= FINISH;
                            state <= SHIFT;
                        end
                        PROBE: begin
                            slot_present <= !qh_sync;
                            state <= IDLE;
                        end
                        FINISH: if (crc_left == 0 && (!valid || ready))
                            state <= IDLE;
                        default: state <= IDLE;
                    endcase
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
