// SPDX-License-Identifier: Apache-2.0
// GP0 is the management port. MC_HP0 adds a bounded window into PS RAM.
module mc_top #(parameter N=26) (
    input wire clk50m, reset_n,
`ifdef MC_PL_I2C
    inout wire pl_scl, pl_sda,
`endif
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

    mc_clock clocks(
        .clk50m(clk50m), .reset_n(reset_n), .locked(locked),
        .core_clk(core_clk), .ref_clk(ref_clk)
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

`ifdef MC_GP0_BASE
    mc_gp0 #(.BASE(`MC_GP0_BASE)) control(.*);
`else
    mc_gp0 control(.*);
`endif

`ifdef MC_HP0
    wire [31:0] hp_addr;
    wire [3:0] hp_arlen;
    wire [63:0] hp_wdata,hp_rdata;
    wire [1:0] hp_rresp,hp_bresp;
    wire hp_arvalid,hp_arready,hp_awvalid,hp_awready,hp_rvalid,hp_rready;
    wire hp_rlast,hp_wvalid,hp_wready,hp_wlast,hp_bvalid,hp_bready;
`ifdef MC_FABRIC_IRQ
    wire fabric_irq;
`endif
`endif
    rv_ps ps(
        .PS_CLK(PS_CLK), .PS_PORB(PS_PORB), .PS_SRSTB(PS_SRSTB), .MIO(MIO),
        .DDR_DQS(DDR_DQS), .DDR_DQS_n(DDR_DQS_n), .DDR_DQ(DDR_DQ), .DDR_DM(DDR_DM),
        .DDR_BankAddr(DDR_BankAddr), .DDR_Addr(DDR_Addr), .DDR_WEB(DDR_WEB),
        .DDR_CAS_n(DDR_CAS_n), .DDR_RAS_n(DDR_RAS_n), .DDR_CS_n(DDR_CS_n),
        .DDR_Clk_n(DDR_Clk_n), .DDR_Clk(DDR_Clk), .DDR_CKE(DDR_CKE),
        .DDR_VRP(DDR_VRP), .DDR_VRN(DDR_VRN), .DDR_ODT(DDR_ODT), .DDR_DRSTB(DDR_DRSTB),
`ifdef MC_HP0
`ifdef MC_FABRIC_IRQ
        .IRQ_F2P(fabric_irq),
`endif
        // A single cache line in flight, eight 64-bit INCR beats. HP0
        // shares the UI clock. No additional clock crossing is needed.
        .S_AXI_HP0_ACLK(clk),
        .S_AXI_HP0_RDISSUECAP1_EN(1'b0), .S_AXI_HP0_WRISSUECAP1_EN(1'b0),
        .S_AXI_HP0_ARID(6'd0), .S_AXI_HP0_ARADDR(hp_addr),
        .S_AXI_HP0_ARBURST(2'b01), .S_AXI_HP0_ARSIZE(3'd3), .S_AXI_HP0_ARLEN(hp_arlen),
        .S_AXI_HP0_ARLOCK(2'd0), .S_AXI_HP0_ARPROT(3'd0), .S_AXI_HP0_ARCACHE(4'd0), .S_AXI_HP0_ARQOS(4'd0),
        .S_AXI_HP0_ARVALID(hp_arvalid), .S_AXI_HP0_ARREADY(hp_arready),
        .S_AXI_HP0_RVALID(hp_rvalid), .S_AXI_HP0_RREADY(hp_rready), .S_AXI_HP0_RDATA(hp_rdata),
        .S_AXI_HP0_RLAST(hp_rlast), .S_AXI_HP0_RRESP(hp_rresp),
        .S_AXI_HP0_AWID(6'd0), .S_AXI_HP0_AWADDR(hp_addr),
        .S_AXI_HP0_AWBURST(2'b01), .S_AXI_HP0_AWSIZE(3'd3), .S_AXI_HP0_AWLEN(4'd7),
        .S_AXI_HP0_AWLOCK(2'd0), .S_AXI_HP0_AWPROT(3'd0), .S_AXI_HP0_AWCACHE(4'd0), .S_AXI_HP0_AWQOS(4'd0),
        .S_AXI_HP0_AWVALID(hp_awvalid), .S_AXI_HP0_AWREADY(hp_awready),
        .S_AXI_HP0_WID(6'd0), .S_AXI_HP0_WSTRB(8'hff), .S_AXI_HP0_WLAST(hp_wlast),
        .S_AXI_HP0_WDATA(hp_wdata), .S_AXI_HP0_WVALID(hp_wvalid), .S_AXI_HP0_WREADY(hp_wready),
        .S_AXI_HP0_BVALID(hp_bvalid), .S_AXI_HP0_BREADY(hp_bready), .S_AXI_HP0_BRESP(hp_bresp),
`endif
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

    wire [26:0] app_addr;
    wire [2:0] app_cmd;
    wire [127:0] rbus,app_wdf_data;
`ifdef MC_PL_I2C
    wire [1:0] i2c_in, i2c_float;
    mc_i2c_pads i2c(.clk(core_clk), .float_bus(i2c_float), .pins(i2c_in),
                    .pl_scl(pl_scl), .pl_sda(pl_sda));
`endif
    wire app_en,app_wdf_wren,app_rdy,app_wdf_rdy,app_rd_data_valid,app_rd_data_end;
    mc_bridge #(.N(N)) bridge(
`ifdef MC_PL_I2C
        .i2c_in(i2c_in), .i2c_float(i2c_float),
`endif
`ifdef MC_HP0
`ifdef MC_FABRIC_IRQ
        .fabric_irq(fabric_irq),
`endif
        .hp_addr(hp_addr), .hp_arlen(hp_arlen), .hp_wdata(hp_wdata), .hp_rdata(hp_rdata),
        .hp_rresp(hp_rresp), .hp_bresp(hp_bresp),
        .hp_arvalid(hp_arvalid), .hp_arready(hp_arready), .hp_awvalid(hp_awvalid), .hp_awready(hp_awready),
        .hp_rvalid(hp_rvalid), .hp_rready(hp_rready), .hp_rlast(hp_rlast),
        .hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_wlast(hp_wlast),
        .hp_bvalid(hp_bvalid), .hp_bready(hp_bready),
`endif
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en), .app_rdy(app_rdy),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_rdy(app_wdf_rdy),
        .rbus(rbus), .app_rd_data_valid(app_rd_data_valid), .app_rd_data_end(app_rd_data_end),
        .clk(clk), .reset(reset), .core_clk(core_clk), .calib(calib), .running(running),
        .read(read), .ra(ra), .rd(rd), .commit(commit), .wa(wa), .wd(wd)
    );

    // x16 DDR3, 4:1 UI clock ratio, BL8, strict command ordering.
    mig_7series_0 dram(
        .sys_clk_i(ref_clk), .sys_rst(locked),
        .ui_clk(clk), .ui_clk_sync_rst(ui_reset), .init_calib_complete(calib),
        .app_ref_req(1'b0), .app_zq_req(1'b0), .app_sr_req(1'b0),
        .ddr3_ck_p(ddr3_ck_p), .ddr3_ck_n(ddr3_ck_n), .ddr3_cke(ddr3_cke),
        .ddr3_reset_n(ddr3_reset_n), .ddr3_odt(ddr3_odt), .ddr3_cs_n(ddr3_cs_n),
        .ddr3_dqs_p(ddr3_dqs_p), .ddr3_dqs_n(ddr3_dqs_n), .ddr3_dq(ddr3_dq),
        .ddr3_dm(ddr3_dm), .ddr3_addr(ddr3_addr), .ddr3_ba(ddr3_ba),
        .ddr3_cas_n(ddr3_cas_n), .ddr3_ras_n(ddr3_ras_n), .ddr3_we_n(ddr3_we_n),
        // One physical rank. Address bits 26:0 select a 16-bit word.
        .app_addr({1'b0,app_addr}), .app_cmd(app_cmd), .app_en(app_en), .app_rdy(app_rdy),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_rdy(app_wdf_rdy),
        .app_wdf_mask(16'b0), .app_wdf_end(app_wdf_wren),
        .app_rd_data(rbus), .app_rd_data_valid(app_rd_data_valid), .app_rd_data_end(app_rd_data_end)
    );
endmodule
