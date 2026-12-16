// Per-hart second-level translation cache. The physical RAM is shared by
// the ordered controller. The high index bits partition its entries, giving
// each hart 64 instruction, 32 read and 32 write translations. No entry is
// reused for a more permissive access class than the page walk that filled it.
module mc_tlb #(parameter N=24)(
    input wire clk,reset,start,
    input wire [4:0] h,
    input wire [N-1:0] flush_mask,
    input wire [31:0] va,satp,
    input wire supervisor,sum,mxr,
    input wire [1:0] access_type,
    output wire done,fault,access_fault,writable,
    output wire [27:0] pa,
    output wire mem_start,
    output wire [2:0] mem_op,
    output wire [27:0] mem_addr,
    output wire [31:0] mem_data,
    input wire mem_done,
    input wire [31:0] mem_result
);
    // The service port emits a single-hart or all-hart shootdown.
    // Keep the latest local epoch in a RAM and reset only its valid
    // vector on a global fence. A wrap additionally sweeps the whole RAM.
    (* ram_style="distributed" *) reg [15:0] epochs [0:31];
    reg [31:0] local_epoch;
    reg [15:0] global_epoch,serial;
    wire [15:0] current_epoch=local_epoch[h] ? epochs[h] : global_epoch;
    wire [31:0] targets={{(32-N){1'b0}},flush_mask};
    reg [4:0] target;
    integer i;
    always @* begin
        target=0;
        for(i=0;i<N;i=i+1) if(targets[i]) target=target|i[4:0];
    end
    reg sweeping;
    reg [11:0] sweep;
    always @(posedge clk) begin
        if(reset) begin
            serial<=0; sweep<=0; sweeping<=1;
            local_epoch<=0; global_epoch<=0;
        end else begin
            if(sweeping) begin
                sweep<=sweep+1;
                if(&sweep) sweeping<=0;
            end
            if(|flush_mask) begin
                serial<=serial+1;
                if(&serial) begin
                    global_epoch<=0; local_epoch<=0;
                    sweep<=0; sweeping<=1;
                end else if(&flush_mask) begin
                    global_epoch<=serial+1;
                    local_epoch<=0;
                end else begin
                    epochs[target]<=serial+1;
                    local_epoch<=local_epoch | targets;
                end
`ifndef SYNTHESIS
                if(!(&flush_mask) && |(targets & (targets-1)))
                    $fatal(1,"expected a local or global TLB fence");
`endif
            end
        end
    end
    wire execute=access_type[1];
    wire [1:0] bank=execute ? {1'b1,va[17]} : access_type;
    wire [11:0] index={h,bank,va[16:12]};
    // SATP writes, SFENCE.VMA and remote shootdowns advance generations.
    // SUM and MXR never affect instruction permissions.
    wire [33:0] identity={current_epoch,va[31:17],supervisor,!execute && sum,!execute && mxr};
    (* ram_style="block" *) reg [51:0] ram [0:4095];
    reg [51:0] q;
    reg [33:0] tag;
    reg [11:0] slot;
    reg lookup,probe,enabled,hit;
    reg [16:0] page;
    wire walk_done,walk_fault,walk_access,walk_write;
    wire [27:0] walk_pa;
    // One physical write port. A walk begun during a sweep bypasses both
    // lookup and insertion even when the sweep ends before the response.
    wire put=walk_done && !walk_fault && enabled;
    wire [11:0] waddr=sweeping ? sweep : slot;
    wire [51:0] wdata=sweeping ? 52'd0 : {1'b1,tag,walk_write,walk_pa[27:12]};
    always @(posedge clk) begin
        if(start) q<=ram[index];
        if(sweeping || put) ram[waddr]<=wdata;
    end
    always @(posedge clk) begin
        lookup<=!reset && start;
        probe<=!reset && lookup;
        if(lookup) begin
            hit<=enabled && q[51] && q[50:17]==tag;
            page<=q[16:0];
        end
        if(start) begin
            slot<=index; tag<=identity;
            enabled<=satp[31] && !sweeping && !reset;
        end
    end
    assign done=(probe && hit) || walk_done;
    assign pa=hit ? {page[15:0],va[11:0]} : walk_pa;
    assign fault=!hit && walk_fault;
    assign access_fault=!hit && walk_access;
    assign writable=hit ? page[16] : walk_write;
    mc_walker walker(
        .clk(clk),.reset(reset),.start(probe && !hit),.va(va),.satp(satp),
        .supervisor(supervisor),.sum(sum),.mxr(mxr),.access_type(access_type),
        .done(walk_done),.fault(walk_fault),.access_fault(walk_access),
        .writable(walk_write),.pa(walk_pa),.mem_start(mem_start),.mem_op(mem_op),
        .mem_addr(mem_addr),.mem_data(mem_data),.mem_done(mem_done),.mem_result(mem_result));
endmodule
