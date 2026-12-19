module mc_fabric #(parameter N=26,PA=28)(
    input wire clk,reset,
    input wire [N-1:0] sel,irq,
    input wire [4:0] cmd,
    input wire [9:0] idx,
    input wire [31:0] din,
    output reg [N-1:0] pending,
    output reg [N-1:0] retire_phase,
    output reg [4*N-1:0] kind,
    output reg [31:0] result
);
    `include "link.svh"
    localparam G=(N+3)/4;
    reg [N-1:0] s1,i1,p1;
    reg [4*N-1:0] k1;
    reg [4:0] c1;
    reg [9:0] x1;
    reg [31:0] d1;
    wire [N-1:0] p,rp;
    wire [4*N-1:0] k;
    wire [31:0] replies [0:G*4-1];
    reg [31:0] group_reply [0:G-1];
    reg [31:0] merged;
    integer j;
    always @* begin
        merged=0;
        for(j=0;j<G;j=j+1) merged=merged | group_reply[j];
    end
    always @(posedge clk) begin
        s1<=reset ? 0 : sel; i1<=irq; c1<=reset ? 0 : cmd; x1<=idx; d1<=din;
        p1<=p; k1<=k; pending<=p1; kind<=k1; retire_phase<=rp;
        result<=merged;
    end
    localparam DG=(N+7)/8;
    wire [7:0] div_pending [0:DG-1],answers [0:DG-1];
    wire [527:0] div_inputs [0:DG-1];
    wire [31:0] div_out [0:DG-1];
    // A free inbound data slot can carry an independent quotient in each
    // pair of clusters. A blocked result remains valid until accepted.
    wire grant=reply_slot(c1);
    genvar h,u,d;
    for (d=0;d<DG;d=d+1) begin: unit
        mc_cluster_div divide(.clk(clk),.reset(reset),.pending(div_pending[d]),.grant(grant),
            .operands(div_inputs[d]),.reply(answers[d]),.result(div_out[d]));
        if(2*d+1>=G) begin
            assign div_pending[d][7:4]=0;
            assign div_inputs[d][527:264]=0;
        end
    end
    for(h=0;h<G;h=h+1) begin: cluster
        wire [3:0] requests;
        wire [263:0] inputs;
        assign div_pending[h/2][4*(h%2)+:4]=requests;
        assign div_inputs[h/2][264*(h%2)+:264]=inputs;
        reg [3:0] completed;
        (* keep="yes" *) reg [31:0] d2;
        always @(posedge clk) begin
            d2<=grant ? div_out[h/2] : d1;
            completed<=!reset && grant ? answers[h/2][4*(h%2)+:4] : 0;
            group_reply[h]<=replies[4*h]|replies[4*h+1]|replies[4*h+2]|replies[4*h+3];
        end
        for(u=0;u<4;u=u+1) begin: lane
            localparam ID=h*4+u;
            if(ID<N) begin: populated
                // An unselected hart always receives IDLE. Decode
                // selection in the second distribution stage, close
                // to each core's BRAMs and snoop tag write port.
                (* dont_touch="yes" *) reg [4:0] c2;
                (* dont_touch="yes" *) reg [9:0] x2;
                reg i2;
                always @(posedge clk) begin
                    c2<=s1[ID] ? c1 : IDLE;
                    x2<=x1;
                    i2<=i1[ID];
                end
                mc_core #(.PA(PA)) hart(.clk(clk),.reset(reset),.irq(i2),
                     .retire_phase(rp[ID]),
                     .div_req(requests[u]),.div_operands(inputs[66*u+:66]),
                     .div_ack(completed[u]),
                     .cmd(c2),.idx(x2),.din(d2),.pending(p[ID]),
                     .kind(k[4*ID+:4]),.dout(replies[ID]),.dirty());
            end else begin
                assign requests[u]=0;
                assign inputs[66*u+:66]=0;
                assign replies[ID]=0;
            end
        end
    end
endmodule
