// RV32M divide and remainder. Restoring division also gives the specified
// divide-by-zero quotient and remainder, except for the signed quotient sign.
module mc_div(
    input wire clk,reset,start,
    input wire [31:0] a,b,
    input wire [1:0] op,
    output reg done,
    output reg [31:0] result
);
    reg [31:0] divisor,quot,rem;
    reg negative,want_rem,prepare;
    reg [5:0] steps;
    wire [32:0] trial={rem,quot[31]}-{1'b0,divisor};
    wire [31:0] mag=want_rem ? rem : quot;
    always @(posedge clk) begin
        done<=0;
        if(reset) begin steps<=0; prepare<=0; end
        else if(start) begin
            want_rem<=op[1];
            negative<=!op[0] && (op[1] ? a[31] : ((a[31]^b[31]) && b!=0));
            divisor<=!op[0] && b[31] ? -b : b;
            quot<=!op[0] && a[31] ? -a : a;
            rem<=0; prepare<=1;
        end else if(prepare) begin
            // Removing complete zero bytes from the unsigned dividend
            // does not change the quotient or remainder for nonzero b.
            // A zero divisor still requires an all-ones quotient.
            prepare<=0;
            if(divisor==0) begin rem<=quot; quot<='1; steps<=1; end
            else if(quot<divisor) begin rem<=quot; quot<=0; steps<=1; end
            else if(!(|quot[31:4])) begin quot<={quot[3:0],28'd0}; steps<=5; end
            else if(!(|quot[31:8])) begin quot<={quot[7:0],24'd0}; steps<=9; end
            else if(!(|quot[31:16])) begin quot<={quot[15:0],16'd0}; steps<=17; end
            else if(!(|quot[31:24])) begin quot<={quot[23:0],8'd0}; steps<=25; end
            else steps<=33;
        end else if(steps!=0) begin
            steps<=steps-1;
            if(steps==1) begin result<=negative ? -mag : mag; done<=1; end
            else begin
                rem<=trial[32] ? {rem[30:0],quot[31]} : trial[31:0];
                quot<={quot[30:0],!trial[32]};
            end
        end
    end
endmodule

// One fair division engine serves two adjacent four-hart clusters.
// Register the two local 4:1 muxes before the final operand selection.
module mc_cluster_div(
    input wire clk,reset,
    input wire grant,
    input wire [7:0] pending,
    input wire [527:0] operands,
    output reg [7:0] reply,
    output reg [31:0] result
);
    localparam PICK=0,SELECT=1,START=2,WAITING=3,RELEASE=4,CHOOSE=5;
    reg [2:0] state;
    reg [7:0] owner,mask;
    wire [7:0] candidates=|(pending & mask) ? pending & mask : pending;
    wire [7:0] chosen=candidates & (~candidates+1'b1);
    (* keep="yes" *) wire [1:0] lane;
    assign lane={|(owner & 8'hcc),|(owner & 8'haa)};
    reg [65:0] args,lo,hi;
    wire done;
    wire [31:0] value;
    mc_div divider(.clk(clk),.reset(reset),.start(state==START),
        .a(args[31:0]),.b(args[63:32]),.op(args[65:64]),.done(done),.result(value));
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
              state<=CHOOSE;
          end
          CHOOSE: begin args<=|owner[7:4] ? hi : lo; state<=START; end
          START: state<=WAITING;
          WAITING: if(done) begin
              result<=value; reply<=owner; state<=RELEASE;
          end
          RELEASE: if(!( |(pending & owner))) state<=PICK;
          default: state<=PICK;
        endcase
    end
endmodule
