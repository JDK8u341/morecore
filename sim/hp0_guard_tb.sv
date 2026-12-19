// SPDX-License-Identifier: Apache-2.0
// Drive the decoded side of the CDC handshake without a clock. The full
// bridge test independently exercises live remapping and AXI backpressure.
`timescale 1ns/1ps
module hp0_guard_tb;
    mc_bridge #(.N(2)) dut(.clk(1'b0), .core_clk(1'b0));
    localparam [31:0] SHARED=32'h31234000;
    reg [24:0] sample;
    reg [31:0] pa, expected;
    reg local_ddr, ordinary, contiguous;
    integer r,s,m,last,write,checks=0;
    integer sizes [0:14], pools [0:8];
    initial begin
        sizes[0]=0; sizes[1]=1; sizes[2]=32; sizes[3]=64; sizes[4]=96;
        sizes[5]=128; sizes[6]=160; sizes[7]=192; sizes[8]=193; sizes[9]=256;
        sizes[10]=320; sizes[11]=384; sizes[12]=448; sizes[13]=511; sizes[14]=512;
        pools[0]=0; pools[1]=1; pools[2]=2; pools[3]=4; pools[4]=8;
        pools[5]=16; pools[6]=32; pools[7]=48; pools[8]=64;
        force dut.enable=1;
        force dut.request=1;
        force dut.payload=sample;
        dut.hp_base=SHARED[29:12];
        for(r=0;r<15;r=r+1) for(s=0;s<9;s=s+1) begin
            dut.ram_mib=sizes[r];
            dut.hp_mib=pools[s];
            // Each possible region, first/last cache line, read/write.
            for(m=0;m<1024;m=m+1) for(last=0;last<2;last=last+1)
            for(write=0;write<2;write=write+1) begin
                pa=32'h80000000+(m<<20)+(last ? 32'hfffc0 : 0);
                sample={write[0],pa[29:6]};
                #1;
                local_ddr=m<256;
                contiguous=m>=448 && m<448+pools[s];
                ordinary=(m>=256 && m<448 && m<256+sizes[r]) ||
                         (m>=512 && m<512+sizes[r]-192);
                if(dut.port.start!==local_ddr ||
                   dut.window.start!==(ordinary || contiguous) ||
                   dut.external!==(!local_ddr))
                    $fatal(1,"wrong target at %h ram %d pool %d",pa,sizes[r],pools[s]);
                if(local_ddr && (dut.port.addr!==pa[27:6] || dut.port.store!==write[0]))
                    $fatal(1,"local line mismatch at %h",pa);
                if(ordinary || contiguous) begin
                    expected=contiguous ? SHARED+(pa-32'h9c000000) :
                             (m<448 ? pa-32'h90000000 : 32'h0c000000+(pa-32'ha0000000));
                    if(dut.window.translate!==ordinary ||
                       dut.window.addr!==expected || dut.window.store!==write[0])
                        $fatal(1,"wrong PS offset at %h got %h expected %h",
                               pa,dut.window.addr,expected);
                end
                checks=checks+1;
            end
        end
        $display("HP0 guard PASS %0d reads and writes including holes and ungranted pages",checks);
        $finish;
    end
endmodule
