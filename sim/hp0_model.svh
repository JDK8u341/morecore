// SPDX-License-Identifier: Apache-2.0
// AXI3 responder with independent data and address stalls. It accepts
// write data before AW and delays every B until the PS has stored it.
localparam [31:0] BASE=32'h38123000;
localparam [31:0] PT=32'h32910000, EXT=32'h15400000;
wire [31:0] hp_addr;
wire [3:0] hp_arlen;
wire [63:0] hp_wdata;
wire hp_arvalid,hp_awvalid,hp_wvalid,hp_rready,hp_wlast,hp_bready;
reg hp_rvalid=0,hp_bvalid=0,aw_seen=0,ar_seen=0;
wire hp_arready=!ar_seen && lfsr[11];
wire hp_awready=!aw_seen && lfsr[9] && lfsr[21];
wire hp_wready=lfsr[24];
wire [1:0] hp_bresp=0,hp_rresp=0;
reg [3:0] wc=0,rc=0;
reg ar_walk=0;
wire hp_rlast=ar_walk || rc==7;
reg [31:0] mem[0:262143];
reg [31:0] pages[0:524287];
reg [31:0] aw,ar,saved_addr;
reg [63:0] staged[0:7],saved_w;
wire [17:0] rword=((ar-BASE)>>2)+2*rc;
wire [18:0] eword=((ar-EXT)>>2)+2*rc;
// Four sparse pages in the second MiB. Odd entries use even-4096.
reg [3:0] wide_walks=0;
wire [31:0] even=ar==PT+'h2fff8 ? EXT+'h101001 :
                 ar==PT+'h30000 ? EXT+'h102001 :
                 ar==PT+'h40000 ? EXT+'h104001 :
                 ar==PT+'h7fff8 ? EXT+'h107001 :
                 EXT+((((ar-PT)>>2)^32'ha5)<<12)+1;
wire [63:0] hp_rdata=ar_walk ? {even-32'd4096,even} :
    ar[31:21]==EXT[31:21] ? {pages[eword+1],pages[eword]} : {mem[rword+1],mem[rword]};
integer i,bursts=0,stores=0,early_w=0;
integer walks=0,extended_reads=0,extended_writes=0;
reg stalled=0,addr_stalled=0;
initial for(i=0;i<1024;i=i+1) mem[i]=(32'h9c000000+4*i)^32'h2341abcd;
initial mem[1024]=512;
initial for(i=0;i<524288;i=i+1) pages[i]=0;
always @(posedge clk) begin
    if(stalled && (!hp_wvalid || hp_wdata!==saved_w)) $fatal(1,"W changed under stall");
    if(addr_stalled && (hp_addr!==saved_addr || !(hp_arvalid || hp_awvalid)))
        $fatal(1,"AXI address unstable");
    stalled<=hp_wvalid && !hp_wready;
    saved_w<=hp_wdata;
    addr_stalled<=hp_arvalid && !hp_arready || hp_awvalid && !hp_awready;
    saved_addr<=hp_addr;
    if(hp_awvalid || hp_arvalid) begin
        if(hp_arvalid && !hp_arlen) begin
            case(hp_addr)
              PT+'h2fff8: wide_walks[0]<=1;
              PT+'h30000: wide_walks[1]<=1;
              PT+'h40000: wide_walks[2]<=1;
              PT+'h7fff8: wide_walks[3]<=1;
              default: if(hp_addr<PT || hp_addr>=PT+1024 || |hp_addr[2:0])
                $fatal(1,"bad page table read %x",hp_addr);
            endcase
        end else if(|hp_addr[5:0] || (hp_arvalid && hp_arlen!=7) ||
                ((hp_addr<BASE || hp_addr>=BASE+'h100000) && hp_addr[31:21]!=EXT[31:21]))
            $fatal(1,"out-of-window burst %x",hp_addr);
    end
    if(hp_arvalid && hp_arready) begin
        ar_seen<=1; ar<=hp_addr; rc<=0; ar_walk<=!hp_arlen;
        if(!hp_arlen) walks<=walks+1;
        else if(hp_addr[31:21]==EXT[31:21]) extended_reads<=extended_reads+1;
        else bursts<=bursts+1;
    end
    if(ar_seen && !hp_rvalid && lfsr[19]) hp_rvalid<=1;
    if(hp_rvalid && hp_rready) begin
        rc<=rc+1;
        hp_rvalid<=!hp_rlast && lfsr[16];
        if(hp_rlast) ar_seen<=0;
    end
    if(hp_awvalid && hp_awready) begin aw_seen<=1; aw<=hp_addr; end
    if(hp_wvalid && hp_wready) begin
        if(!aw_seen && !hp_awready) early_w<=early_w+1;
        if(hp_wlast!==(wc==7) || wc>=8) $fatal(1,"WLAST %d",wc);
        staged[wc]<=hp_wdata;wc<=wc+1;
    end
    if(aw_seen && wc==8 && lfsr[28]) begin
        if(aw[31:21]==EXT[31:21]) begin
            extended_writes<=extended_writes+1;
            for(i=0;i<8;i=i+1) begin
                pages[((aw-EXT)>>2)+2*i]<=staged[i][31:0];
                pages[((aw-EXT)>>2)+2*i+1]<=staged[i][63:32];
            end
        end else begin
            stores<=stores+1;
            for(i=0;i<8;i=i+1) begin
                mem[((aw-BASE)>>2)+2*i]<=staged[i][31:0];
                mem[((aw-BASE)>>2)+2*i+1]<=staged[i][63:32];
            end
        end
        hp_bvalid<=1; aw_seen<=0; wc<=0;
    end
    if(hp_bvalid && hp_bready) hp_bvalid<=0;
end
task automatic ps_handoff;
    integer k;
    begin
        if(wide_walks!==4'hf || pages['h40000]!==32'h9bfff000 ||
           pages['h40800]!==32'ha0000000 || pages['h41000]!==32'ha4000000 ||
           pages['h41800]!==32'hb3fff000) $fatal(1,"high RAM alias or missing write");
        $display("512 MiB PS RAM PASS: both banks, offset bit 28, final table entry");
        if(stores!=65 || mem[262143]!==32'h156a34ed || !early_w)
            $fatal(1,"bad final line or write count %d",stores);
        for(k=0;k<1024;k=k+1) begin
            if(mem[k]!==((32'h9c000000+4*k)^32'h7528eb15))
                $fatal(1,"ARM got stale data at word %d: %x",k,mem[k]);
            mem[k]=(32'h9c000000+4*k)^32'h80ad14e2;
        end
        put(16,"A");
    end
endtask
