// SPDX-License-Identifier: Apache-2.0
// A 64-byte line uses four 128-bit BL8 commands on the x16 DDR3 port.
// app_addr counts 16-bit words. The MIG clock ratio is 4:1. Each
// command transfers a complete burst in one user-interface data beat.
// Write data can lead its command by one beat. It may never lag it.
// Independent stalls must leave each unaccepted payload unchanged.
module mc_line_ui(
`ifdef MC_UI_FORMAL
    output wire [29:0] formal_state,
`endif
    input wire clk, reset, start, store,
    input wire [27:6] addr,
    input wire [127:0] data_in,
    output wire ram_enable,ram_write,
    output wire [1:0] ram_index,
    output reg done, error,
    output wire [26:0] app_addr,
    output wire [2:0] app_cmd,
    output wire app_en, app_wdf_wren,
    output wire [127:0] app_wdf_data,
    input wire app_rdy, app_wdf_rdy, app_rd_data_valid, app_rd_data_end
);
    reg [27:6] line;
    reg [1:0] issue,returned;
    reg sending, writing, reading, data_sent;
`ifdef MC_UI_FORMAL
    assign formal_state={line,issue,returned,sending,writing,reading,data_sent};
`endif
    assign app_addr={line,issue,3'd0};
    assign app_cmd={2'b00,!writing};
    assign app_en=sending && (!writing || data_sent || app_wdf_rdy);
    assign app_wdf_wren=sending && writing && !data_sent;
    assign app_wdf_data=data_in;
    wire accepted=app_en && app_rdy;
    wire next_data=accepted && writing && issue!=3;
    assign ram_write=reading && app_rd_data_valid;
    assign ram_enable=ram_write || (start && store) || next_data;
    assign ram_index=start ? 0 : writing ? issue+1'b1 : returned;
    always @(posedge clk) begin
        done<=0;
        if(reset) begin
            error<=0; sending<=0; writing<=0; reading<=0; data_sent<=0;
            issue<=0; returned<=0;
        end else begin
            if(start) begin
                line<=addr; issue<=0; returned<=0;
                sending<=1; writing<=store; reading<=!store;
            end
            if(app_wdf_wren && app_wdf_rdy) data_sent<=1;
            if(accepted) begin
                data_sent<=0;
                issue<=issue+1;
                if(issue==3) begin sending<=0; done<=writing; end
            end
            if(app_rd_data_valid) begin
                if(!reading || !app_rd_data_end ||
                   (sending && issue==returned && !accepted)) error<=1;
                returned<=returned+1;
                if(returned==3) begin reading<=0; done<=1; end
            end
`ifndef SYNTHESIS
            if(start && (sending || reading)) $fatal(1,"concurrent cache lines");
            if(accepted && writing && !data_sent && !app_wdf_rdy)
                $fatal(1,"write command without data");
`endif
        end
    end
endmodule

// Port A serves 32-bit words. Port B serves complete MIG beats.
// Ownership is exclusive, transferred by the line request and response.
module mc_line_ram #(parameter W=4)(
    input wire aclk,aen,awrite,
    input wire [W-1:0] ai,
    input wire [31:0] a_in,
    output wire [31:0] a_out,
    input wire bclk,ben,bwrite,
    input wire [W-3:0] bi,
    input wire [127:0] b_in,
    output wire [127:0] b_out
);
    reg [1:0] lane;
    wire [31:0] data [0:3];
    always @(posedge aclk) if(aen) lane<=ai[1:0];
    assign a_out=data[lane];
    genvar s;
    for(s=0;s<4;s=s+1) begin: bank
        (* ram_style="block" *) reg [31:0] ram [0:(1<<(W-2))-1];
        reg [31:0] qa,qb;
        wire wr=awrite && ai[1:0]==s;
        always @(posedge aclk) if(aen) begin
            if(wr) ram[ai[W-1:2]]<=a_in;
            else qa<=ram[ai[W-1:2]];
        end
        always @(posedge bclk) if(ben) begin
            if(bwrite) ram[bi]<=b_in[32*s+:32];
            else qb<=ram[bi];
        end
        assign data[s]=qa;
        assign b_out[32*s+:32]=qb;
    end
endmodule

// The host aperture and the MIG page mover share the same clock.
// Read or write just one row in a cycle. The host can update one
// word without disturbing the other three words in the MIG beat.
module mc_host_ram(
    input wire aclk,aen,awrite,
    input wire [9:0] ai,
    input wire [31:0] a_in,
    output wire [31:0] a_out,
    input wire ben,bwrite,
    input wire [7:0] bi,
    input wire [127:0] b_in,
    output reg [127:0] b_out
);
    (* ram_style="block" *) reg [127:0] ram [0:255];
    reg [1:0] lane;
    wire [7:0] addr=ben ? bi : ai[9:2];
    wire [127:0] data=ben ? b_in : {4{a_in}};
    wire [3:0] wen=ben ? {4{bwrite}} : (aen && awrite ? (4'b1<<ai[1:0]) : 4'd0);
    integer i;
    always @(posedge aclk) begin
        if(aen) lane<=ai[1:0];
        for(i=0;i<16;i=i+1)
            if(wen[i/4]) ram[addr][8*i+:8]<=data[8*i+:8];
        if((aen || ben) && !(|wen)) b_out<=ram[addr];
`ifndef SYNTHESIS
        if(ben && aen) $fatal(1,"simultaneous page buffer owners");
`endif
    end
    assign a_out=b_out[32*lane+:32];
endmodule
