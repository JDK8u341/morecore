// Per-hart second-level translation cache. The physical RAM is shared by
// the ordered controller. The high index bits partition its entries, giving
// each hart 64 instruction, 32 read and 32 write translations. No entry is
// reused for a more permissive access class than the page walk that filled it.
module mc_tlb #(parameter N=26,PA=28)(
    input wire fetch_hint,
    input wire [4:0] hint_h,
    input wire [31:0] hint_pc,
    output wire hinted,
    output wire [PA-1:0] hint_addr,
    input wire clk,reset,start,
    input wire [4:0] h,
    input wire [N-1:0] flush_mask,
    input wire [31:0] va,satp,
    input wire supervisor,sum,mxr,
    input wire [1:0] access_type,
    output wire done,fault,access_fault,writable,
    output wire [PA-1:0] pa,
    output wire mem_start,
    output wire [2:0] mem_op,
    output wire [PA-1:0] mem_addr,
    output wire [31:0] mem_data,
    input wire mem_done,
    input wire [31:0] mem_result
);
    localparam PN=PA-12; // physical page number bits above the 4 KiB offset
    // Invalidate any subset in one cycle. A hart without a saved epoch
    // uses the current serial. Its first lookup saves that epoch before
    // the next fence can advance the serial. Thus a fence for another
    // hart cannot invalidate a live entry. One RAM write port suffices.
    // On wrap, bypass the cache until every previous tag has been swept.
    (* ram_style="distributed" *) reg [15:0] epochs [0:31];
    reg [31:0] local_epoch;
    reg [15:0] serial;
    wire [15:0] current_epoch=local_epoch[h] ? epochs[h] : serial;
    wire [31:0] targets={{(32-N){1'b0}},flush_mask};
    reg sweeping;
    reg [11:0] sweep;
    always @(posedge clk) begin
        if(reset) begin
            serial<=0; sweep<=0; sweeping<=1;
            local_epoch<=0;
        end else begin
            if(sweeping) begin
                sweep<=sweep+1;
                if(&sweep) sweeping<=0;
            end
            if(|flush_mask) begin
                serial<=serial+1;
                if(&serial) begin
                    local_epoch<=0;
                    sweep<=0; sweeping<=1;
                end else local_epoch<=local_epoch & ~targets;
`ifndef SYNTHESIS
                if(start || lookup || probe || walk_done)
                    $fatal(1,"overlap between TLB fence and translation");
`endif
            end else if(start && !local_epoch[h]) begin
                epochs[h]<=serial;
                local_epoch[h]<=1;
            end
        end
    end
    wire execute=access_type[1];
    wire [1:0] bank=execute ? {1'b1,va[17]} : access_type;
    wire [11:0] index={h,bank,va[16:12]};
    // SATP writes, SFENCE.VMA and remote shootdowns advance generations.
    // SUM and MXR never affect instruction permissions.
    wire [33:0] identity={current_epoch,va[31:17],supervisor,!execute && sum,!execute && mxr};
    (* ram_style="block" *) reg [PN+35:0] ram [0:4095];
    reg [PN+35:0] q;
    reg [33:0] tag;
    reg [11:0] slot;
    reg lookup,probe,enabled,hit;
    reg [PN:0] page;
    // During a refill this BRAM has an idle read port. Use only
    // previously installed successful X translations. No walker, A/D
    // bit update, epoch allocation, or memory command is speculative.
    reg hint_issued, hint_valid, hint_priv;
    reg [PN-1:0] hint_page;
    reg [30:0] hint_tag;
    reg [4:0] hint_owner;
    reg [31:0] hint_va;
    wire hint_enable=PA>28 && fetch_hint && !sweeping && local_epoch[hint_h];
    always @(posedge clk) begin
        hint_issued<=hint_enable && !reset && !start && !(|flush_mask);
        if(fetch_hint) begin
            hint_owner<=hint_h;
            hint_va<=hint_pc;
            hint_tag<={epochs[hint_h],hint_pc[31:17]};
        end
        if(reset || start || fetch_hint || sweeping || |flush_mask)
            hint_valid<=0;
        else if(hint_issued) begin
            hint_valid<=q[PN+35] && q[PN+34:PN+4]==hint_tag && q[PN+2:PN+1]==0;
            hint_priv<=q[PN+3];
            hint_page<=q[PN-1:0];
        end
    end
    assign hinted=hint_valid && h==hint_owner && satp[31] && supervisor==hint_priv;
    assign hint_addr={hint_page,hint_va[11:0]};
    wire walk_done,walk_fault,walk_access,walk_write;
    wire [PA-1:0] walk_pa;
    // One physical write port. A walk begun during a sweep bypasses both
    // lookup and insertion even when the sweep ends before the response.
    wire put=walk_done && !walk_fault && enabled;
    wire [11:0] waddr=sweeping ? sweep : slot;
    wire [PN+35:0] wdata=sweeping ? '0 : {1'b1,tag,walk_write,walk_pa[PA-1:12]};
    always @(posedge clk) begin
        if(start || hint_enable)
            q<=ram[start ? index : {hint_h,1'b1,hint_pc[17:12]}];
        if(sweeping || put) ram[waddr]<=wdata;
    end
`ifndef SYNTHESIS
    always @(posedge clk) if(!reset) begin
        if(fetch_hint && (start || lookup || probe || walk_done || |flush_mask))
            $fatal(1,"translation hint overlapped a demand");
        if(hinted && !sweeping && (!local_epoch[h] || current_epoch!=hint_tag[30:15]))
            $fatal(1,"stale translation hint");
    end
`endif
    always @(posedge clk) begin
        lookup<=!reset && start;
        probe<=!reset && lookup;
        if(lookup) begin
            hit<=enabled && q[PN+35] && q[PN+34:PN+1]==tag;
            page<=q[PN:0];
        end
        if(start) begin
            slot<=index; tag<=identity;
            enabled<=satp[31] && !sweeping && !reset;
        end
    end
    assign done=(probe && hit) || walk_done;
    assign pa=hit ? {page[PN-1:0],va[11:0]} : walk_pa;
    assign fault=!hit && walk_fault;
    assign access_fault=!hit && walk_access;
    assign writable=hit ? page[PN] : walk_write;
    mc_walker #(.PA(PA)) walker(
        .clk(clk),.reset(reset),.start(probe && !hit),.va(va),.satp(satp),
        .supervisor(supervisor),.sum(sum),.mxr(mxr),.access_type(access_type),
        .done(walk_done),.fault(walk_fault),.access_fault(walk_access),
        .writable(walk_write),.pa(walk_pa),.mem_start(mem_start),.mem_op(mem_op),
        .mem_addr(mem_addr),.mem_data(mem_data),.mem_done(mem_done),.mem_result(mem_result));
endmodule
