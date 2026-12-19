// SPDX-License-Identifier: Apache-2.0
// One AXI3 burst per 64-byte cache line. The line RAM is synchronous:
// present its next index on acceptance of each odd write beat.
// Normal PL Linux memory can use scattered PS pages. Its page index is
// translated through a private, read-only PS table. A cache miss costs
// one extra 64-bit read. The separate contiguous pool bypasses the table.
module mc_hp0(
    input wire clk,reset,start,store,translate,clear_maps,
    input wire [29:12] pt_base,
    input wire [31:0] addr,
    input wire [127:0] data_in,
    output wire [127:0] data_out,
    output wire ram_enable,ram_write,
    output wire [1:0] ram_index,
    output reg done,error,
    output wire busy,
    output reg [31:0] hp_addr,
    output wire [3:0] hp_arlen,
    output wire [63:0] hp_wdata,
    input wire [63:0] hp_rdata,
    input wire [1:0] hp_rresp,hp_bresp,
    output reg hp_arvalid,hp_awvalid,hp_wvalid,
    output wire hp_rready,hp_wlast,hp_bready,
    input wire hp_arready,hp_awready,hp_rvalid,hp_rlast,hp_wready,hp_bvalid
);
    reg reading,writing,lookup,pending_store;
    reg [2:0] beat;
    reg [63:0] low;
    // Only GP0 may change the mapping, and only while all harts are
    // stopped. Never cache an entry from an earlier guest.
    (* ram_style="distributed" *) reg [28:0] mappings [0:63];
    reg [63:0] valid;
    reg [28:6] pending;
    wire [28:0] translation=mappings[addr[17:12]];
    wire hit=valid[addr[17:12]] && translation[28:18]==addr[28:18];
    wire [31:0] pte=pending[12] ? hp_rdata[63:32] : hp_rdata[31:0];
    wire pte_ok=hp_rlast && !hp_rresp && !pte[31:30] && |pte[29:12] && pte[11:0]==12'd1;
    // Two little-endian 32-bit PTEs per 64-bit beat.
    wire [29:0] entry_addr={pt_base,12'd0}+{11'd0,addr[28:13],3'd0};
    wire take=hp_wvalid && hp_wready;
    wire got=hp_rvalid && hp_rready;
    assign busy=reading || writing || lookup;
    assign hp_rready=(reading || lookup) && !hp_arvalid;
    assign hp_arlen=lookup ? 4'd0 : 4'd7;
    assign hp_bready=writing && !hp_awvalid && !hp_wvalid;
    assign hp_wlast=&beat;
    assign hp_wdata=beat[0] ? data_in[127:64] : data_in[63:0];
    assign data_out={hp_rdata,low};
    assign ram_write=got && !lookup && beat[0];
    assign ram_enable=ram_write || (start && store) || (take && beat[0] && !hp_wlast);
    assign ram_index=start ? 2'd0 : writing ? beat[2:1]+1'b1 : beat[2:1];

    always @(posedge clk) begin
        if(reset || clear_maps) valid<=0;
        else if(got && lookup && pte_ok) begin
            mappings[pending[17:12]]<={pending[28:18],pte[29:12]};
            valid[pending[17:12]]<=1;
        end
    end
    always @(posedge clk) begin
        done<=0;
        if(reset) begin
            error<=0; reading<=0; writing<=0; lookup<=0; beat<=0;
            hp_arvalid<=0; hp_awvalid<=0; hp_wvalid<=0;
        end else begin
            if(start) begin
                beat<=0;
                if(translate && !hit) begin
                    pending<=addr[28:6]; pending_store<=store;
                    hp_addr<={2'b0,entry_addr}; hp_arvalid<=1; lookup<=1;
                end else begin
                    hp_addr<=translate ? {2'b0,translation[17:0],addr[11:0]} : addr;
                    hp_arvalid<=!store; hp_awvalid<=store; hp_wvalid<=store;
                    reading<=!store; writing<=store;
                end
            end
            if(hp_arvalid && hp_arready) hp_arvalid<=0;
            if(hp_awvalid && hp_awready) hp_awvalid<=0;
            if(take) begin
                beat<=beat+1'b1;
                if(hp_wlast) hp_wvalid<=0;
            end
            if(got && lookup) begin
                lookup<=0;
                if(!pte_ok) begin
                    error<=1; done<=1;
                end else begin
                    hp_addr<={2'd0,pte[29:12],pending[11:6],6'd0};
                    hp_arvalid<=!pending_store; hp_awvalid<=pending_store;
                    hp_wvalid<=pending_store;
                    reading<=!pending_store; writing<=pending_store;
                end
            end else if(got) begin
                if(!beat[0]) low<=hp_rdata;
                if(|hp_rresp || hp_rlast!=(&beat)) error<=1;
                beat<=beat+1'b1;
                if(hp_rlast) begin reading<=0; done<=1; end
            end
            if(hp_bvalid && hp_bready) begin
                if(|hp_bresp) error<=1;
                writing<=0; done<=1;
            end
`ifndef SYNTHESIS
            if(start && (busy || |addr[5:0])) $fatal(1,"overlap or unaligned HP0 request");
`endif
        end
    end
endmodule
