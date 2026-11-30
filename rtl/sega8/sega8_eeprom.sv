// 93C46 serial EEPROM in 64 x 16-bit organisation, as fitted to the Game
// Gear "EEPROM" boards. Contents are volatile: they start erased (FFFF) and
// are erased again while `erase` is high.
module sega8_eeprom (
    input wire clk, erase,
    input wire restart,         // return to the idle state, contents unchanged
    input wire write,           // latch new pin levels
    input wire cs, sk, di,
    output reg dout = 1
);
    localparam IDLE = 0, COMMAND = 1, READ = 2, DATA = 3, DONE = 4;
    (* syn_ramstyle = "distributed_ram" *) reg [15:0] mem [0:63];
    reg [2:0] state = IDLE;
    reg [3:0] count;
    reg [7:0] command;
    reg [5:0] address;
    reg [15:0] shift, q;
    reg sk_last = 0, enabled = 0, all = 0, store = 0;
    reg [6:0] fill = 0;         // bit 6 set while filling all 64 words
    reg [15:0] fill_data, store_data;
    reg [5:0] store_address;
    wire [7:0] next_command = {command[6:0], di};
    wire [15:0] next_shift = {shift[14:0], di};

    always @(posedge clk) begin
        if (fill[6] || store)
            mem[fill[6] ? fill[5:0] : store_address] <= fill[6] ? fill_data : store_data;
        q <= mem[address];
    end

    always @(posedge clk) begin
        store <= 0;
        if (fill[6]) fill <= fill + 1'b1;
        if (erase) begin
            fill <= 7'h40;
            fill_data <= 16'hffff;
            state <= IDLE;
            enabled <= 0;
            sk_last <= 0;
            dout <= 1;
        end else if (restart) begin
            state <= IDLE;
            dout <= 1;
        end else if (write) begin
            sk_last <= sk;
            if (!cs) begin
                state <= IDLE;
                dout <= 1;
            end else if (sk && !sk_last) case (state)
                IDLE: if (di) begin
                    state <= COMMAND;
                    count <= 0;
                end
                COMMAND: begin
                    command <= next_command;
                    count <= count + 1'b1;
                    if (count == 7) begin
                        address <= next_command[5:0];
                        count <= 0;
                        state <= DONE;
                        case (next_command[7:6])
                            2'b10: begin state <= READ; dout <= 0; end
                            2'b01: begin state <= DATA; all <= 0; end
                            2'b11: begin
                                store <= enabled;
                                store_address <= next_command[5:0];
                                store_data <= 16'hffff;
                            end
                            default: case (next_command[5:4])
                                2'b00: enabled <= 0;
                                2'b01: begin state <= DATA; all <= 1; end
                                2'b10: if (enabled) begin fill <= 7'h40; fill_data <= 16'hffff; end
                                default: enabled <= 1;
                            endcase
                        endcase
                    end
                end
                READ: begin
                    dout <= q[~count];
                    count <= count + 1'b1;
                    if (count == 15) address <= address + 1'b1;
                end
                DATA: begin
                    shift <= next_shift;
                    count <= count + 1'b1;
                    if (count == 15) begin
                        state <= DONE;
                        dout <= 1;
                        if (enabled && all) begin
                            fill <= 7'h40;
                            fill_data <= next_shift;
                        end else begin
                            store <= enabled;
                            store_address <= address;
                            store_data <= next_shift;
                        end
                    end
                end
                default: ;
            endcase
        end
    end
endmodule
