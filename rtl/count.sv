// The 33rd bit of each retirement counter toggles once per 2^32 retired
// instructions. Scan every hart even for loops that never stop for service.
// Select the stopped hart explicitly in GET, with rollover bypass.
module mc_high_counts #(parameter N=24)(
    input wire clk,reset,
    input wire [N-1:0] phase_in,
    input wire read,
    input wire [4:0] hart,
    output reg [31:0] hi
);
    (* ram_style="distributed" *) reg [31:0] upper[0:31];
    reg [4:0] scan;
    reg clearing;
    reg [31:0] phase;
    wire [4:0] slot=read && !clearing ? hart : scan;
    wire [31:0] old_count=upper[slot];
    wire changed=old_count[0]!=phase[slot];
    wire [31:0] next_count=old_count+1;
    always @(posedge clk) begin
        if(reset) begin
            scan<=0; clearing<=1; phase<=0;
        end else begin
            phase<={{(32-N){1'b0}},phase_in};
            if(clearing || !read) scan<=scan+1;
            if(clearing) begin
                upper[slot]<=0;
                if(&scan) clearing<=0;
            end else begin
                if(changed) upper[slot]<=next_count;
                if(read) hi<=changed ? next_count : old_count;
            end
        end
    end
endmodule
