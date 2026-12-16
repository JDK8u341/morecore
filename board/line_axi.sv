// Single-outstanding 64-byte burst master on the calibrated 128-bit MIG.
// AW and W handshakes are independent. Reads and writes both wait for their
// final AXI response before the next line may be accepted.
module mc_line_axi(
    input wire clk, reset, start, store,
    input wire [27:6] addr,
    input wire [127:0] data_in,
    output wire ram_enable,ram_write,
    output wire [1:0] ram_index,
    output reg done, error,
    output wire [27:0] awaddr,araddr,
    output reg awvalid,arvalid,wvalid,bready,rready,
    input wire awready,arready,wready,bvalid,rvalid,rlast,
    input wire [1:0] bresp,resp,
    input wire [3:0] bid,readid,
    output wire [127:0] wbus,
    output wire wlast
);
    reg [1:0] beat;
    reg [27:6] line;
    assign awaddr={line,6'b0};
    assign araddr=awaddr;
    assign wbus=data_in;
    // Fetch beat zero at start. Keep WDATA stable during backpressure.
    assign ram_write=rvalid && rready;
    assign ram_enable=ram_write || (start && store) || (wvalid && wready && !wlast);
    assign ram_index=start ? 0 : wvalid ? beat+1'b1 : beat;
    assign wlast=beat==3;
    always @(posedge clk) begin
        done<=0;
        if(reset) begin
            error<=0; awvalid<=0; wvalid<=0; arvalid<=0; rready<=0; bready<=0;
        end else begin
            if(start) begin
                line<=addr; beat<=0;
                awvalid<=store; wvalid<=store; arvalid<=!store;
            end
            if(awvalid && awready) awvalid<=0;
            if(wvalid && wready) begin
                beat<=beat+1;
                if(wlast) begin wvalid<=0; bready<=1; end
            end
            if(bvalid && bready) begin
                if(bresp!=0 || |bid) error<=1;
                done<=1; bready<=0;
            end
            if(arvalid && arready) begin arvalid<=0; rready<=1; end
            if(rvalid && rready) begin
                beat<=beat+1;
                if(resp!=0 || |readid || rlast!=(beat==3)) error<=1;
                if(rlast) begin rready<=0; done<=1; end
            end
        end
    end
endmodule

// Port A serves 32-bit words. Port B serves complete AXI beats.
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
