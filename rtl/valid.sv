// SPDX-License-Identifier: Apache-2.0
// Flush a private I-cache or DTLB in one clock. All reads immediately
// miss. The RAM has no reset port, so clear one four-bit row per cycle
// while the hub is arbitrating and fetching the first replacement.
// MAP_PAGE and the 16-word instruction fill keep new sets outside this
// interval. Another fence during the sweep starts again at row zero.
module mc_valid64 #(parameter DUAL=0)(
    input wire clk,clear,set,
    input wire [5:0] write_index,
    input wire [5:0] read_index,
    output wire hit0,hit1
);
    reg [4:0] cursor;
    wire scrub=!cursor[4];
    always @(posedge clk) begin
        if(clear) cursor<=0;
        else if(scrub) cursor<=cursor+1'b1;
    end
    (* ram_style="distributed" *) reg [3:0] bits[0:15];
    wire [3:0] wi=scrub ? cursor[3:0] : write_index[5:2];
    wire [3:0] set_bit=4'd1<<write_index[1:0];
    always @(posedge clk)
        if(scrub || set) bits[wi]<=scrub ? 4'd0 : bits[wi] | set_bit;
    wire [3:0] data=bits[read_index[5:2]];
    assign hit0=!scrub && data[read_index[1:0]];
    assign hit1=(DUAL!=0) && !scrub && data[{read_index[1],1'b1}];
`ifndef SYNTHESIS
    reg [63:0] expected;
    always @(posedge clk) begin
        if(clear) expected<=0;
        else begin
            if(set && scrub) $fatal(1,"valid bit set during sweep");
            if(set) expected[write_index]<=1;
            if(!$isunknown(read_index) && (hit0!==expected[read_index] ||
               (DUAL!=0 && hit1!==expected[{read_index[5:1],1'b1}])))
                $fatal(1,"valid map mismatch");
        end
    end
`endif
`ifdef MC_VALID_FORMAL
// SPDX-License-Identifier: Apache-2.0
// One symbolic slot represents any of the 64 bits. The invariant
// constrains swept rows as soon as their last stale bit is cleared.
    (* anyconst *) reg [5:0] watch;
    reg started=0;
    reg expected_bit;
    wire [3:0] watched=bits[watch[5:2]];
    always @(posedge clk) begin
        started<=1;
        if(clear) expected_bit<=0;
        else if(set && write_index==watch) expected_bit<=1;
    end
    always @* begin
        if(!started) assume(clear);
        if(started) begin
            assume(!set || clear || !scrub);
            assert(cursor<=16);
            if(scrub) assert(!expected_bit);
            if(!scrub || cursor[3:0]>watch[5:2])
                assert(watched[watch[1:0]]==expected_bit);
            if(read_index==watch) assert(hit0==expected_bit);
            if(DUAL!=0 && {read_index[5:1],1'b1}==watch) assert(hit1==expected_bit);
            if(DUAL==0) assert(!hit1);
        end
    end
`endif
endmodule
