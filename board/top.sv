// SPDX-License-Identifier: Apache-2.0
// Zynq PS7 GP0 and PL DDR3 are independent. Connect the PS to the
// register aperture only. All RISC-V DRAM traffic goes to the PL MIG.
module mc_top #(parameter N=24) (
    input wire clk50m, reset_n,
    output wire [1:0] led,
    // Processing system package pins
    inout wire PS_CLK, PS_PORB, PS_SRSTB,
    inout wire [53:0] MIO,
    inout wire DDR_VRN, DDR_VRP, DDR_WEB, DDR_ODT, DDR_DRSTB,
    inout wire DDR_CKE, DDR_CS_n, DDR_RAS_n, DDR_CAS_n, DDR_Clk, DDR_Clk_n,
    inout wire [14:0] DDR_Addr,
    inout wire [2:0] DDR_BankAddr,
    inout wire [31:0] DDR_DQ,
    inout wire [3:0] DDR_DQS, DDR_DQS_n, DDR_DM,
    // PL memory package pins
    output wire [13:0] ddr3_addr,
    output wire [2:0] ddr3_ba,
    output wire [1:0] ddr3_dm,
    output wire [0:0] ddr3_odt, ddr3_cke, ddr3_cs_n, ddr3_ck_n, ddr3_ck_p,
    output wire ddr3_reset_n, ddr3_we_n, ddr3_ras_n, ddr3_cas_n,
    inout wire [1:0] ddr3_dqs_p, ddr3_dqs_n,
    inout wire [15:0] ddr3_dq
);
    wire clk, core_clk, ref_clk, locked, ui_reset, calib, running;
    reg memory_ready=0;
    always @(posedge clk) memory_ready<=!ui_reset;
    wire reset=!memory_ready;
    assign led[0]=calib;
    assign led[1]=running;

    clk_wiz_0 clocks(
        .resetn(reset_n), .clk_in1(clk50m), .locked(locked),
        .clk_out2(core_clk), .clk_out1(ref_clk)
    );

    wire [31:0] awaddr, araddr, wdata, rdata;
    wire [11:0] awid, arid, bid, rid;
    wire [3:0] awlen, arlen, wstrb;
    wire [2:0] awsize, arsize;
    wire [1:0] bresp, rresp;
    wire awvalid, wvalid, wlast, arvalid, bready, rready;
    wire awready, wready, arready, rlast, bvalid, rvalid;
    wire commit, read;
    wire [12:0] wa, ra;
    wire [31:0] wd, rd;

    mc_gp0 control(.*);

    rv_ps ps(
        .PS_CLK(PS_CLK), .PS_PORB(PS_PORB), .PS_SRSTB(PS_SRSTB), .MIO(MIO),
        .DDR_DQS(DDR_DQS), .DDR_DQS_n(DDR_DQS_n), .DDR_DQ(DDR_DQ), .DDR_DM(DDR_DM),
        .DDR_BankAddr(DDR_BankAddr), .DDR_Addr(DDR_Addr), .DDR_WEB(DDR_WEB),
        .DDR_CAS_n(DDR_CAS_n), .DDR_RAS_n(DDR_RAS_n), .DDR_CS_n(DDR_CS_n),
        .DDR_Clk_n(DDR_Clk_n), .DDR_Clk(DDR_Clk), .DDR_CKE(DDR_CKE),
        .DDR_VRP(DDR_VRP), .DDR_VRN(DDR_VRN), .DDR_ODT(DDR_ODT), .DDR_DRSTB(DDR_DRSTB),
        .M_AXI_GP0_ACLK(clk),
        .M_AXI_GP0_ARID(arid), .M_AXI_GP0_ARADDR(araddr), .M_AXI_GP0_ARSIZE(arsize),
        .M_AXI_GP0_ARLEN(arlen), .M_AXI_GP0_ARREADY(arready), .M_AXI_GP0_ARVALID(arvalid),
        .M_AXI_GP0_RID(rid), .M_AXI_GP0_RRESP(rresp), .M_AXI_GP0_RLAST(rlast),
        .M_AXI_GP0_RDATA(rdata), .M_AXI_GP0_RREADY(rready), .M_AXI_GP0_RVALID(rvalid),
        .M_AXI_GP0_AWID(awid), .M_AXI_GP0_AWADDR(awaddr), .M_AXI_GP0_AWSIZE(awsize),
        .M_AXI_GP0_AWLEN(awlen), .M_AXI_GP0_AWREADY(awready), .M_AXI_GP0_AWVALID(awvalid),
        .M_AXI_GP0_WSTRB(wstrb), .M_AXI_GP0_WLAST(wlast), .M_AXI_GP0_WDATA(wdata),
        .M_AXI_GP0_WREADY(wready), .M_AXI_GP0_WVALID(wvalid),
        .M_AXI_GP0_BID(bid), .M_AXI_GP0_BRESP(bresp),
        .M_AXI_GP0_BREADY(bready), .M_AXI_GP0_BVALID(bvalid)
    );

    wire [27:0] d_awaddr, d_araddr;
    wire [127:0] d_read, d_write;
    wire [3:0] d_rid, d_bid;
    wire [1:0] d_rresp, d_bresp;
    wire d_arvalid, d_arready, d_rvalid, d_rready, d_rlast;
    wire d_awvalid, d_awready, d_wvalid, d_wready, d_wlast, d_bvalid, d_bready;

    mc_bridge #(.N(N)) bridge(
        .araddr(d_araddr), .arvalid(d_arvalid), .arready(d_arready),
        .readid(d_rid), .resp(d_rresp), .rbus(d_read), .rlast(d_rlast),
        .rvalid(d_rvalid), .rready(d_rready),
        .awaddr(d_awaddr), .awvalid(d_awvalid), .awready(d_awready),
        .wlast(d_wlast), .wbus(d_write), .wvalid(d_wvalid), .wready(d_wready),
        .bid(d_bid), .bresp(d_bresp), .bvalid(d_bvalid), .bready(d_bready),
        .clk(clk), .reset(reset), .core_clk(core_clk), .calib(calib), .running(running),
        .read(read), .ra(ra), .rd(rd), .commit(commit), .wa(wa), .wd(wd)
    );

    // INCR bursts of four 128-bit beats transfer one 64-byte line.
    mig_7series_0 dram(
        .sys_clk_i(ref_clk), .sys_rst(locked), .aresetn(memory_ready),
        .ui_clk(clk), .ui_clk_sync_rst(ui_reset), .init_calib_complete(calib),
        .app_ref_req(1'b0), .app_zq_req(1'b0), .app_sr_req(1'b0),
        .ddr3_ck_p(ddr3_ck_p), .ddr3_ck_n(ddr3_ck_n), .ddr3_cke(ddr3_cke),
        .ddr3_reset_n(ddr3_reset_n), .ddr3_odt(ddr3_odt), .ddr3_cs_n(ddr3_cs_n),
        .ddr3_dqs_p(ddr3_dqs_p), .ddr3_dqs_n(ddr3_dqs_n), .ddr3_dq(ddr3_dq),
        .ddr3_dm(ddr3_dm), .ddr3_addr(ddr3_addr), .ddr3_ba(ddr3_ba),
        .ddr3_cas_n(ddr3_cas_n), .ddr3_ras_n(ddr3_ras_n), .ddr3_we_n(ddr3_we_n),
        .s_axi_araddr(d_araddr), .s_axi_arvalid(d_arvalid), .s_axi_arready(d_arready),
        .s_axi_arlen(8'd3), .s_axi_arburst(2'd1), .s_axi_arsize(3'd4), .s_axi_arid(4'd0),
        .s_axi_arcache(4'd3), .s_axi_arqos(4'd0), .s_axi_arprot(3'd0), .s_axi_arlock(1'b0),
        .s_axi_rid(d_rid), .s_axi_rresp(d_rresp), .s_axi_rdata(d_read),
        .s_axi_rvalid(d_rvalid), .s_axi_rready(d_rready), .s_axi_rlast(d_rlast),
        .s_axi_awaddr(d_awaddr), .s_axi_awvalid(d_awvalid), .s_axi_awready(d_awready),
        .s_axi_awlen(8'd3), .s_axi_awburst(2'd1), .s_axi_awsize(3'd4), .s_axi_awid(4'd0),
        .s_axi_awcache(4'd3), .s_axi_awqos(4'd0), .s_axi_awprot(3'd0), .s_axi_awlock(1'b0),
        .s_axi_wstrb(16'hffff), .s_axi_wdata(d_write), .s_axi_wlast(d_wlast),
        .s_axi_wready(d_wready), .s_axi_wvalid(d_wvalid),
        .s_axi_bid(d_bid), .s_axi_bresp(d_bresp), .s_axi_bready(d_bready), .s_axi_bvalid(d_bvalid)
    );
endmodule
