// SPDX-License-Identifier: Apache-2.0
// Safety proof of the native DDR command/data interface. A
// responder may delay any channel indefinitely. Read responses follow
// accepted read commands in order, one complete 128-bit beat per BL8.
module ui_formal(
    input wire clk,launch,store,
    input wire [27:6] address,
    input wire app_rdy,app_wdf_rdy,return_beat,
    output wire exercised
);
    reg reset=1;
    reg busy,writing,finished;
    reg [27:6] base;
    reg [2:0] commands,data,returned;
    reg blocked_command,blocked_data;
    wire done,error,ram_enable,ram_write;
    wire [27:6] dut_base;
    wire [1:0] dut_command,dut_return;
    wire sending,write_direction,reading,early_data;
    wire [1:0] index;
    wire [26:0] app_addr;
    wire [2:0] app_cmd;
    wire app_en,app_wdf_wren;
    wire [127:0] app_wdf_data;
    wire start=launch && !busy && !done && !reset;
    wire response=return_beat && busy && !writing && returned<commands;
    // The actual line buffer is synchronous. Distinguish all four
    // slots without assuming their contents or alignment in time.
    reg [1:0] slot;
    always @(posedge clk)
        if(ram_enable && !ram_write) slot<=index;
    mc_line_ui dut(.formal_state({dut_base,dut_command,dut_return,sending,
                                    write_direction,reading,early_data}),.clk(clk),.reset(reset),.start(start),.store(store),
        .addr(address),.data_in({126'd0,slot}),.ram_enable(ram_enable),
        .ram_write(ram_write),.ram_index(index),.done(done),.error(error),
        .app_addr(app_addr),.app_cmd(app_cmd),.app_en(app_en),
        .app_wdf_wren(app_wdf_wren),.app_wdf_data(app_wdf_data),
        .app_rdy(app_rdy),.app_wdf_rdy(app_wdf_rdy),
        .app_rd_data_valid(response),.app_rd_data_end(response));
    // Require an explicit witness that finishes both transaction
    // directions and encounters independent command and data stalls.
    reg read_end,write_end,saw_early,saw_wait;
    assign exercised=!reset && read_end && write_end && saw_early && saw_wait;
    always @(posedge clk) begin
        if(reset) begin read_end<=0; write_end<=0; saw_early<=0; saw_wait<=0; end
        else begin
            if(done && writing) write_end<=1;
            if(done && !writing) read_end<=1;
            if(early_data) saw_early<=1;
            if(blocked_data) saw_wait<=1;
        end
    end
    wire issued=app_en && app_rdy;
    wire sent=app_wdf_wren && app_wdf_rdy;
    always @(posedge clk) begin
        reset<=0;
        if(reset) begin
            busy<=0; finished<=0; commands<=0; data<=0; returned<=0;
            blocked_command<=0; blocked_data<=0; writing<=0;
        end else begin
            // Relate the model to the DUT even through arbitrarily
            // long stalls. No bounded-latency assumption is needed.
            assert(write_direction==writing);
            assert(early_data==(data>commands));
            assert(sending==(busy && commands<4));
            assert(reading==(busy && !writing));
            assert(dut_command==commands[1:0]);
            assert(dut_return==returned[1:0]);
            if(writing) begin
                assert(returned==0);
                if(busy) begin
                    assert(commands<4);
                    if(data==commands) assert(slot==data[1:0]);
                end
            end else begin
                assert(data==0);
                if(busy) assert(returned<4);
            end
            if(!busy) assert(data==commands || !writing);
            if(busy) begin
                assert(base==dut_base);
                assert(!finished);
            end
            if(blocked_command) assert(sending && (!writing || early_data));
            assert(!error);
            assert(done==finished);
            assert(commands<=4 && data<=4 && returned<=commands);
            assert(ram_write==response);
            if(blocked_command) assert(app_en);
            if(blocked_data) assert(app_wdf_wren);
            if(writing) assert(commands<=data && data<=commands+1);
            blocked_command<=app_en && !app_rdy;
            blocked_data<=app_wdf_wren && !app_wdf_rdy;
            finished<=0;
            if(start) begin
                busy<=1; writing<=store; base<=address;
                commands<=0; data<=0; returned<=0;
                if(store) assert(ram_enable && index==0);
            end
            if(app_en) begin
                assert(busy && commands<4 && app_cmd==(writing ? 0 : 1));
                assert(app_addr=={base,commands[1:0],3'b000});
            end
            if(app_wdf_wren) begin
                assert(busy && writing && data<4);
                assert(app_wdf_data[1:0]==data[1:0]);
            end
            if(sent) data<=data+1;
            if(issued) begin
                commands<=commands+1;
                if(writing) begin
                    assert(data>commands || sent);
                    if(commands==3) begin busy<=0; finished<=1; end
                    else assert(ram_enable && index==commands[1:0]+2'd1);
                end
            end
            if(response) begin
                assert(ram_enable && index==returned[1:0]);
                returned<=returned+1;
                if(returned==3) begin busy<=0; finished<=1; end
            end
        end
    end
endmodule
