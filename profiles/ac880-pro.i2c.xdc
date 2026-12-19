# AC850-CORE + AC880-CB, PL_IIC1. U38 shares the bus with the EEPROM,
# audio codec, display and touch controller. Both drivers are open drain.
set_property -dict {PACKAGE_PIN L17 IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW PULLTYPE PULLUP} [get_ports pl_scl]
set_property -dict {PACKAGE_PIN M15 IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW PULLTYPE PULLUP} [get_ports pl_sda]
