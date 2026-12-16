`timescale 1ns/1ps
module logic_tb;
    reg clk=0;
    reg [31:0] a=0,b=0;
    reg [2:0] op=2;
    reg pass_b=0;
    wire [31:0] y;
    wire lt;
    integer i;
    wire eq;
    wire [31:0] sum;
    mc_add address(clk,1'b1,a,b,op[0],sum);
    reg [31:0] expected;
    wire [31:0] q;
    mc_add held(clk,op[1],a,b,op[0],q);
    mc_logic dut(clk,a,b,op,pass_b,y,lt,eq);
    always #3 clk=~clk;
    function automatic [31:0] choose_word(input [31:0] v);
        case(v[3:0])
            0: choose_word=0;
            1: choose_word=32'hffffffff;
            2: choose_word=32'h80000000;
            3: choose_word=32'h7fffffff;
            4: choose_word=32'h1;
            default: choose_word=$urandom;
        endcase
    endfunction
    initial begin
        #150;
        for(i=0;i<100000;i=i+1) begin
            @(negedge clk);
            a=choose_word($urandom);
            b=choose_word($urandom);
            op=i%8; pass_b=op==0 && i[3];
            @(posedge clk); #1;
            if(op[1]) expected=op[0] ? a-b : a+b;
            if(i>=2 && q!==expected) $fatal(1,"DSP enable");
            if(sum!==(op[0] ? a-b : a+b)) $fatal(1,"ADD/SUB");
            if(op!=0 && op<4 && (eq!==(a==b))) $fatal(1,"equality");
            case(op)
                4,5: if(y!==(a^b)) $fatal(1,"XOR");
                6: if(y!==(a|b)) $fatal(1,"OR");
                7: if(y!==(a&b)) $fatal(1,"AND");
                0: if(y!==(pass_b ? b : a+b)) $fatal(1,"ADD or move");
                1: if(y!==a-b) $fatal(1,"SUB");
                2: if(lt!==($signed(a)<$signed(b))) $fatal(1,"signed comparison %h %h -> %h",a,b,lt);
                3: if(lt!==(a<b)) $fatal(1,"unsigned comparison %h %h -> %h",a,b,lt);
            endcase
        end
        $display("ADD, SUB, logic and comparison PASS %d cases",i);
        $finish;
    end
endmodule
