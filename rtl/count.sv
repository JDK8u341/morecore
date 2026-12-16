// The ninth bit of each retirement counter toggles once per 2^8 retired
// instructions. Scan every hart even for loops that never stop for service.
// Select the stopped hart explicitly in GET, with rollover bypass.
module mc_high_counts #(parameter N=28)(
    input wire clk,reset,
    input wire [N-1:0] phase_in,
    input wire read,
    input wire [4:0] hart,
    output reg [55:0] hi
);
    (* ram_style="distributed" *) reg [23:0] middle[0:31];
    (* ram_style="distributed" *) reg [31:0] upper[0:31];
    reg [4:0] scan;
    reg clearing;
    reg [31:0] phase;
    // Separate selection from the LUTRAM read, carry chain and update.
    // A request on GET cycle six supplies hi by the end of cycle seven.
    reg [4:0] slot;
    reg update,fetch,clear_slot;
    wire [23:0] old_count=middle[slot];
    wire [31:0] old_upper=upper[slot];
    wire changed=old_count[0]!=phase[slot];
    wire [23:0] next_count=old_count+1;
    wire [31:0] next_upper=old_upper+1;
    wire carry=changed && (&old_count);
    always @(posedge clk) begin
        if(reset) begin
            scan<=0; clearing<=1; phase<=0; update<=0; fetch<=0;
        end else begin
            phase<={{(32-N){1'b0}},phase_in};
            if(clearing || !read) scan<=scan+1;
            slot<=read && !clearing ? hart : scan;
            clear_slot<=clearing;
            update<=1;
            fetch<=read && !clearing;
            if(clearing && &scan) clearing<=0;
            if(update && (clear_slot || changed)) middle[slot]<=clear_slot ? 0 : next_count;
            if(update && (clear_slot || carry)) upper[slot]<=clear_slot ? 0 : next_upper;
            if(fetch) hi<={carry ? next_upper : old_upper,changed ? next_count : old_count};
        end
    end
endmodule
