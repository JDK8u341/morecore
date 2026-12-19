// PA is the physical offset width from 0x80000000. The HP0 platform
// uses a wider address to keep PS memory separate from all PL DDR.
module mc_soc #(parameter N=26,L=17,PA=28)(
`ifdef MC_PL_I2C
    input wire [1:0] i2c_in,
    output wire [1:0] i2c_float,
`endif
`ifdef MC_HP0
    input wire host_event,
`endif
    input wire clk,reset,
    input wire [31:0] entry,
    input wire tx_ready,rx_valid,
    input wire [7:0] rx_data,
    output wire tx_valid,rx_take,halt,
    output wire [7:0] tx_data,
    output wire [31:0] online,
    output wire [63:0] ticks,
    output wire [31:0] pc,ins,badaddr,last_cause,debug,misses,
    output wire dram_start,dram_store,
    output wire [PA-1:6] dram_addr,
    output wire dram_we,
    output wire [3:0] dram_widx,
    output wire [31:0] dram_wdata,
    input wire dram_done,
    output wire [3:0] dram_ridx,
    input wire [31:0] dram_rdata
);
    wire [N-1:0] hs,ms,pending,irq,who,retire_phase;
    wire [4*N-1:0] kind;
    wire [4:0] hc,mc;
    wire [9:0] hx,mx;
    wire [31:0] hd,md,result;
    wire mem_start,mem_done,init_done;
    wire [2:0] mem_op;
    wire [PA-1:0] mem_addr;
    wire [31:0] mem_data,mem_result;
    wire service=|mc;
`ifndef SYNTHESIS
    always @(posedge clk)
        if(!reset && PA>28 && service && hc!=0)
            $fatal(1,"hub and memory commands overlap: %d %d",hc,mc);
`endif
    mc_fabric #(.N(N),.PA(PA)) cpus(.clk(clk),.reset(reset),.irq(irq),.pending(pending),.kind(kind),
        .retire_phase(retire_phase),
        .sel(service ? ms : hs),.cmd(service ? mc : hc),.idx(service ? mx : hx),
        .din(service ? md : hd),.result(result));
    mc_hub #(.N(N),.PA(PA)) hub(
`ifdef MC_PL_I2C
        .i2c_in(i2c_in), .i2c_float(i2c_float),
`endif
`ifdef MC_HP0
        .host_event(host_event),
`endif
        .clk(clk),.reset(reset),.init_done(init_done),.entry(entry),
        .retire_phase(retire_phase),
        .pending(pending),.kind(kind),.irq(irq),.result(result),.who(who),
        .sel(hs),.cmd(hc),.idx(hx),.din(hd),
        .mem_start(mem_start),.mem_op(mem_op),.mem_addr(mem_addr),
        .mem_data(mem_data),.mem_done(mem_done),.mem_result(mem_result),
        .tx_ready(tx_ready),.rx_valid(rx_valid),.rx_data(rx_data),
        .tx_valid(tx_valid),.tx_data(tx_data),.rx_take(rx_take),.halt(halt),
        .online(online),.ticks(ticks),.pc(pc),.ins(ins),.badaddr(badaddr),
        .last_cause(last_cause),.debug(debug));
    mc_memory #(.N(N),.L(L),.PA(PA)) memory(.clk(clk),.reset(reset),.start(mem_start),
        .op(mem_op),.who(who),.addr(mem_addr),.wdata(mem_data),
        .ready(mem_done),.initialized(init_done),.rdata(mem_result),
        .sel(ms),.cmd(mc),.idx(mx),.din(md),.result(result),
        .dram_start(dram_start),.dram_store(dram_store),.dram_addr(dram_addr),
        .dram_we(dram_we),.dram_widx(dram_widx),.dram_wdata(dram_wdata),
        .dram_done(dram_done),.dram_ridx(dram_ridx),.dram_rdata(dram_rdata),.misses(misses));
endmodule
