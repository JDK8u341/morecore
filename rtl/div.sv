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
    // Feed the magnitude to the existing subtractor on the prepare
    // cycle. Rotate the quotient once on entry to also supply bit zero
    // through the normal shift input. No second wide subtractor is needed.
    wire [31:0] abs_a=!op[0] && a[31] ? -a : a;
    wire [31:0] dividend={quot[30:0],quot[31]};
    wire [32:0] trial={rem,quot[31]}-{1'b0,divisor};
    wire [31:0] mag=want_rem ? rem : quot;
    always @(posedge clk) begin
        done<=0;
        if(reset) begin steps<=0; prepare<=0; end
        else if(start) begin
            want_rem<=op[1];
            negative<=!op[0] && (op[1] ? a[31] : ((a[31]^b[31]) && b!=0));
            divisor<=!op[0] && b[31] ? -b : b;
            quot<={abs_a[0],abs_a[31:1]};
            rem<={1'b0,abs_a[31:1]}; prepare<=1;
        end else if(prepare) begin
            // A zero divisor produces all ones. A magnitude below twice
            // the divisor needs only one comparison and one subtraction.
            prepare<=0;
            rem<=0;
            if(divisor==0) begin rem<=dividend; quot<='1; steps<=1; end
            else if(trial[32]) begin rem<=dividend; quot<=0; steps<=1; end
            else if({1'b0,dividend[31:1]}<divisor) begin rem<=trial[31:0]; quot<=1; steps<=1; end
            else if(!(|dividend[31:4])) begin quot<={dividend[3:0],28'd0}; steps<=5; end
            else if(!(|dividend[31:8])) begin quot<={dividend[7:0],24'd0}; steps<=9; end
            else if(!(|dividend[31:16])) begin quot<={dividend[15:0],16'd0}; steps<=17; end
            else if(!(|dividend[31:24])) begin quot<={dividend[23:0],8'd0}; steps<=25; end
            else begin quot<=dividend; steps<=33; end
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
