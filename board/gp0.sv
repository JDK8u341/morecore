// SPDX-License-Identifier: Apache-2.0
// GP0 target in the MIG UI domain. The register file is a 32-bit MMIO
// endpoint. Unsupported bursts receive SLVERR without a register access.
// AW and W can arrive in either order. B and R retain their IDs until
// the corresponding response is consumed by the PS.
module mc_gp0 #(parameter [31:0] BASE=32'h40000000) (
    input  wire clk, reset,
    input  wire [31:0] awaddr, araddr, wdata,
    input  wire [11:0] awid, arid,
    input  wire [3:0] awlen, arlen, wstrb,
    input  wire [2:0] awsize, arsize,
    input  wire awvalid, wvalid, wlast, arvalid, bready, rready,
    output wire awready, wready, arready, rlast,
    output reg  bvalid, rvalid,
    output reg  [11:0] bid, rid,
    output wire [1:0] bresp, rresp,
    output reg  [31:0] rdata,
    output wire commit, read,
    output reg  [12:0] wa,
    output wire [12:0] ra,
    output reg  [31:0] wd,
    input  wire [31:0] rd
);
    reg addr_full, last_seen, addr_error, data_error;
    reg [3:0] remaining;
    reg read_error;

    assign awready = !(reset || bvalid || addr_full);
    assign wready  = !(reset || bvalid || last_seen);
    assign bresp   = {addr_error || data_error,1'b0};
    assign commit  = !reset && addr_full && last_seen && bresp==0;

    always @(posedge clk) begin
        if(reset) begin
            addr_full<=0;
            last_seen<=0;
            data_error<=0;
            bvalid<=0;
        end else begin
            if(awready && awvalid) begin
                bid<=awid;
                wa<=awaddr[12:0];
                addr_full<=1;
                addr_error<=awlen!=0 || awsize!=2 || awaddr[1:0]!=0 ||
                            (awaddr & 32'hffffe000)!=BASE;
            end
            if(wready && wvalid) begin
                last_seen<=wlast;
                data_error<=data_error || !wlast || !(&wstrb);
                wd<=wdata;
            end
            if(addr_full && last_seen) begin
                addr_full<=0;
                last_seen<=0;
                bvalid<=1;
            end
            if(bvalid && bready) begin
                bvalid<=0;
                data_error<=0;
            end
        end
    end

    wire allowed=arlen==0 && arsize==2 && araddr[1:0]==0 &&
                 (araddr & 32'hfffff000)==BASE;
    assign arready=!(reset || rvalid);
    assign read=arvalid && arready && allowed;
    assign ra=araddr[12:0];
    assign rresp={read_error,1'b0};
    assign rlast=remaining==0;
    always @(posedge clk) begin
        if(reset) begin
            rvalid<=0;
            remaining<=0;
        end else if(arvalid && arready) begin
            rvalid<=1;
            rid<=arid;
            remaining<=arlen;
            read_error<=!allowed;
            rdata<=allowed ? rd : 32'd0;
        end else if(rvalid && rready) begin
            if(rlast) rvalid<=0;
            else remaining<=remaining-1;
        end
    end
endmodule
