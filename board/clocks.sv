// SPDX-License-Identifier: Apache-2.0
// One 50 MHz board oscillator. Use independent integer dividers so CPU
// timing changes cannot shift the frequency or duty cycle at the MIG.
module mc_clock #(parameter integer M=20, O=6) (
    input wire clk50m, reset_n,
    output wire ref_clk,core_clk,locked
);
    wire raw,fb_mm,fb_pl,ret_mm,ret_pl;
    wire ref_unbuf,core_unbuf,ref_ok,core_ok;
    IBUF board_input(.I(clk50m),.O(raw));
    MMCME2_BASE #(
        .CLKIN1_PERIOD(20.0),.DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT_F(20.0),.CLKOUT0_DIVIDE_F(5.0),
        .REF_JITTER1(0.010),.BANDWIDTH("OPTIMIZED")
    ) memory_mmcm(
        .CLKIN1(raw),.CLKFBIN(ret_mm),.CLKFBOUT(fb_mm),
        .CLKOUT0(ref_unbuf),.PWRDWN(1'b0),.RST(!reset_n),.LOCKED(ref_ok)
    );
    PLLE2_BASE #(
        .CLKIN1_PERIOD(20.0),.DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT(M),.CLKOUT0_DIVIDE(O),
        .REF_JITTER1(0.010),.BANDWIDTH("OPTIMIZED")
    ) core_pll(
        .CLKIN1(raw),.CLKFBIN(ret_pl),.CLKFBOUT(fb_pl),
        .CLKOUT0(core_unbuf),.PWRDWN(1'b0),.RST(!reset_n),.LOCKED(core_ok)
    );
    BUFG memory_feedback(.I(fb_mm),.O(ret_mm));
    BUFG core_feedback(.I(fb_pl),.O(ret_pl));
    BUFG memory_global(.I(ref_unbuf),.O(ref_clk));
    BUFG core_global(.I(core_unbuf),.O(core_clk));
    assign locked=ref_ok && core_ok;
endmodule
