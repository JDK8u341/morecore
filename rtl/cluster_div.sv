// One fair division engine serves two adjacent four-hart clusters.
// Register the two local 4:1 muxes before the final operand selection.
module mc_cluster_div(
    input wire clk,reset,
    input wire grant,
    input wire [7:0] pending,
    input wire [527:0] operands,
    output reg [7:0] reply,
    output wire [31:0] result
);
    localparam PICK=0,SELECT=1,START=2,WAITING=3,RELEASE=4;
    reg [2:0] state;
    reg [7:0] owner,mask;
    // After accepting a result, the old request remains visible until
    // the registered reply reaches its hart. Allow the next lane to
    // start during that round trip, excluding the old owner.
    wire [7:0] eligible=state==RELEASE ? pending & ~owner : pending;
    wire [7:0] candidates=|(eligible & mask) ? eligible & mask : eligible;
    wire [7:0] chosen=candidates & (~candidates+1'b1);
    (* keep="yes" *) wire [1:0] lane;
    assign lane={|(owner & 8'hcc),|(owner & 8'haa)};
    reg [65:0] lo,hi;
    reg use_hi;
    wire finishing;
    // The final DSP register is the reply register. It stays stable
    // while the fabric defers service, saving a cycle before the ack.
    mc_div divider(.clk(clk),.reset(reset),.start(state==START),
        .a(lo[31:0]),.b(lo[63:32]),.a_hi(hi[31:0]),.b_hi(hi[63:32]),.upper(use_hi),
        .op(use_hi ? hi[65:64] : lo[65:64]),.done(),.finishing(finishing),.result(result));
    always @(posedge clk) begin
        if(grant) reply<=0;
        if(reset) begin state<=PICK; mask<='1; owner<=0; reply<=0; end
        else case(state)
          PICK: if(|pending) begin
              owner<=chosen; mask<=~(chosen | (chosen-1'b1)); state<=SELECT;
          end
          SELECT: begin
              case(lane)
                0: begin lo<=operands[0+:66]; hi<=operands[264+:66]; end
                1: begin lo<=operands[66+:66]; hi<=operands[330+:66]; end
                2: begin lo<=operands[132+:66]; hi<=operands[396+:66]; end
                3: begin lo<=operands[198+:66]; hi<=operands[462+:66]; end
              endcase
              use_hi<=|owner[7:4];
              state<=START;
          end
          START: state<=WAITING;
          WAITING: if(finishing) begin
              reply<=owner; state<=RELEASE;
          end
          RELEASE: begin
              if((grant || !(|reply)) && |eligible) begin
                  owner<=chosen; mask<=~(chosen | (chosen-1'b1)); state<=SELECT;
              end else if(!(|(pending & owner))) state<=PICK;
          end
          default: state<=PICK;
        endcase
    end
endmodule
