// Shared Sv32 walker. The ordered memory port cannot be interleaved during
// the exclusive re-read and update of an A/D bit. Non-leaf PTEs use the
// same coherent reads as normal data. PA selects the size of the aperture above 0x80000000.
module mc_walker #(parameter PA=28)(
    input wire clk,reset,start,
    input wire [31:0] va,satp,
    input wire supervisor,sum,mxr,
    input wire [1:0] access_type, // 0 R, 1 W, 2 X
    output reg done,fault,access_fault,writable,
    output reg [PA-1:0] pa,
    output reg mem_start,
    output reg [2:0] mem_op,
    output reg [PA-1:0] mem_addr,
    output reg [31:0] mem_data,
    input wire mem_done,
    input wire [31:0] mem_result
);
    `include "link.svh"
    localparam [33:0] BASE=34'h080000000;
    localparam WAIT=0, PTE=1, CHECK=2, WRITE=3, FINISH=4;
    reg [2:0] st;
    reg high,locked;
    reg [31:0] pte,v;
    reg s,allow_user,mxr_q;
    reg [1:0] typ;
    wire fetch=typ==2;
    wire store=typ==1;
    wire leaf=pte[1] || pte[3];
    wire permitted=fetch ? pte[3] : store ? pte[2] : pte[1] || (mxr_q && pte[3]);
    wire domain_ok=s ? (!pte[4] || (!fetch && allow_user)) : pte[4];
    wire invalid=!pte[0] || (!pte[1] && pte[2]) ||
        (!leaf && (!high || pte[4] || pte[6] || pte[7])) ||
        (leaf && (!permitted || !domain_ok || (high && |pte[19:10])));
    always @(posedge clk) begin
        mem_start<=0; done<=0;
        if(reset) st<=WAIT;
        else case(st)
          WAIT: if(start) begin
              v<=va; s<=supervisor; allow_user<=sum; mxr_q<=mxr; typ<=access_type;
              high<=1; locked<=0; fault<=0; access_fault<=0; writable<=1;
              if(!satp[31]) begin
                  pa<=va[PA-1:0]; fault<=va[31:PA]!=BASE[31:PA] || !supervisor;
                  access_fault<=1; st<=FINISH;
              end else if(satp[21:PA-12]!=BASE[33:PA]) begin
                  fault<=1; access_fault<=1; st<=FINISH;
              end else begin
                  mem_addr<={satp[PA-13:0],va[31:22],2'b0};
                  mem_op<=LOAD; mem_start<=1; st<=PTE;
              end
          end
          PTE: if(mem_done) begin pte<=mem_result; st<=CHECK; end
          CHECK: begin
              if(invalid) begin fault<=1; st<=FINISH; end
              else if(pte[31:PA-2]!=BASE[33:PA]) begin fault<=1; access_fault<=1; st<=FINISH; end
              else if(!leaf) begin
                  high<=0; locked<=0;
                  mem_addr<={pte[PA-3:10],v[21:12],2'b0};
                  mem_op<=LOAD; mem_start<=1; st<=PTE;
              end else begin
                  pa<={pte[PA-3:20],high ? v[21:12] : pte[19:10],v[11:0]};
                  writable<=pte[2] && (pte[7] || store);
                  if(!pte[6] || (store && !pte[7])) begin
                      mem_start<=1;
                      if(!locked) begin mem_op<=EXCLUSIVE; locked<=1; st<=PTE; end
                      else begin
                          mem_op<=UPDATE; mem_data<=pte | (store ? 32'hc0 : 32'h40); st<=WRITE;
                      end
                  end else st<=FINISH;
              end
          end
          WRITE: if(mem_done) st<=FINISH;
          FINISH: begin done<=1; st<=WAIT; end
          default: st<=WAIT;
        endcase
    end
endmodule
