// SPDX-License-Identifier: Apache-2.0
// Bit 1 is SCL, bit 0 is SDA. Never source current onto a shared bus.
// The CPU samples the pad level, including ACK and clock stretching.
module mc_i2c_pads (
    input wire clk,
    input wire [1:0] float_bus,
    output wire [1:0] pins,
    inout wire pl_scl, pl_sda
);
    assign pl_scl = float_bus[1] ? 1'bz : 1'b0;
    assign pl_sda = float_bus[0] ? 1'bz : 1'b0;
    (* ASYNC_REG="TRUE", SHREG_EXTRACT="NO" *) reg [2:0] scl=7, sda=7;
    always @(posedge clk) begin
        scl <= {scl[1:0], pl_scl};
        sda <= {sda[1:0], pl_sda};
    end
    assign pins = {scl[2], sda[2]};
endmodule
