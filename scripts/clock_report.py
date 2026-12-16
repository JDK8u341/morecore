# SPDX-License-Identifier: Apache-2.0
"""Cross-check placed clock generator settings against Vivado's clock tree."""
from pathlib import Path
import re


def generators(folder, clocks, *, check_mig=True):
    def at(pin, generated=True):
        pattern = r"^\S+\s+([.0-9]+)\s+\{[^}]+\}\s+([A-Z,]+)\s+\{" + re.escape(pin) + r"\}\s*$"
        found = re.findall(pattern, clocks, re.M)
        if len(found) != 1 or ("G" in found[0][1]) != generated:
            raise ValueError(f"Expected one clock at {pin}")
        return float(found[0][0])

    def require(condition):
        if not condition:
            raise ValueError("Inconsistent or out-of-range clock generator configuration")

    require(at("clk50m", False) == 20.0)
    if check_mig:
        # Check generated clocks inside the memory IP too. DDR timings
        # never track a change of CPU clock.
        prefix = "dram/u_mig_7series_0_mig/u_ddr3_infrastructure/"
        require(at(prefix+"plle2_i/CLKOUT0") == 1.25)
        require(at(prefix+"plle2_i/CLKOUT1") == 2.5)
        require(at(prefix+"plle2_i/CLKOUT3") == 10.0)
        require(at(prefix+"gen_mmcm.mmcm_i/CLKFBOUT") == 10.0)

    path = Path(folder) / "pll.txt"
    if not path.is_file():
        # Older board runs with both outputs on a single MMCM.
        root = "clocks/inst/mmcm_adv_inst"
        require(at(root+"/CLKOUT0") == 5.0)
        return at(root+"/CLKOUT1"), {}

    m,d,o,hz,p,r,pll,mm = path.read_text().split()
    m,d,o,hz = map(int,(m,d,o,hz))
    require(2 <= m <= 64 and 1 <= d <= 2 and 1 <= o <= 128)
    require(800 <= 50 * m / d <= 1866)
    require(hz == round(50_000_000*m/(d*o)) and hz > 160_000_000)
    require(pll.startswith("clocks/core_pll") and pll.endswith("/CLKOUT0"))
    require(mm.startswith("clocks/memory_mmcm") and mm.endswith("/CLKOUT0"))
    cpu = at(pll)
    require(float(r) == at(mm) == 5.0 and float(p) == cpu)
    require(abs(cpu - 20*d*o/m) < 0.001)
    return cpu, dict(pll_hz=hz, feedback=m, input_divide=d, output_divide=o)
