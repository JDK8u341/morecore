# AC880 carrier I/O. DDR3 pin assignments are part of the MIG profile.
set_property -dict {PACKAGE_PIN Y9  IOSTANDARD LVCMOS33} [get_ports clk50m]
set_property -dict {PACKAGE_PIN P17 IOSTANDARD LVCMOS33} [get_ports reset_n]
set_property -dict {PACKAGE_PIN N22 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN P22 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
create_clock -period 20.000 [get_ports clk50m]
set_input_jitter [get_clocks -of_objects [get_ports clk50m]] 0.200
