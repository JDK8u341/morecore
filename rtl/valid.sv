// A 64-bit valid vector with single-cycle global clear and indexed set.
// Clear only the eight group bits. The first insertion into a group
// overwrites every stale bit. Reads are asynchronous, as for the tags.
module mc_valid64 #(parameter DUAL=0)(
    input wire clk,clear,set,
    input wire [5:0] write_index,
    input wire [5:0] read_index,
    output wire hit0,hit1
);
    reg [7:0] live;
    (* ram_style="distributed" *) reg [7:0] bits[0:7];
    wire [2:0] wi=write_index[5:3],ri=read_index[5:3];
    wire [7:0] old=live[wi] ? bits[wi] : 8'd0;
    wire [7:0] group_data=bits[ri];
    always @(posedge clk) begin
        if(clear) live<=0;
        else if(set) begin
            live[wi]<=1;
            bits[wi]<=old | (8'd1<<write_index[2:0]);
        end
    end
    assign hit0=live[ri] && group_data[read_index[2:0]];
    assign hit1=(DUAL!=0) && live[ri] && group_data[{read_index[2:1],1'b1}];
endmodule
