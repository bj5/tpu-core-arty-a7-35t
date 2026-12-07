## =============================================================================
## Digilent Arty A7-35T (xc7a35ticsg324-1L) Constraints for TPU Core
## Compatible with Arty A7 Rev D / Rev E
## =============================================================================

## 100 MHz System Clock (Pin E3, Bank 35, LVCMOS33)
set_property -dict { PACKAGE_PIN E3    IOSTANDARD LVCMOS33 } [get_ports { clk }]
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports { clk }]

## USB-UART Bridge (FTDI FT2232HQ, Bank 16, LVCMOS33)
##   rx = UART_TXD_IN  (PC -> FPGA)
##   tx = UART_RXD_OUT (FPGA -> PC)
set_property -dict { PACKAGE_PIN A9    IOSTANDARD LVCMOS33 } [get_ports { rx }]
set_property -dict { PACKAGE_PIN D10   IOSTANDARD LVCMOS33 } [get_ports { tx }]

## Push-Buttons (active-high, Bank 16, LVCMOS33)
##   BTN0 -> physical async reset
##   BTN1 -> manual COMPUTE trigger (debounced & gated)
##   Note: Arty A7 also provides ck_rst on pin C2 (active-low); if switching to
##   C2, invert btn0_reset in top_fpga.sv or wrap it.
set_property -dict { PACKAGE_PIN D9    IOSTANDARD LVCMOS33 } [get_ports { btn0_reset }]
set_property -dict { PACKAGE_PIN C9    IOSTANDARD LVCMOS33 } [get_ports { btn1_start }]

## User LEDs (LD4..LD7, active-high, LVCMOS33)
##   led[0] = LD4 (H5)  : TPU / weight_loader busy
##   led[1] = LD5 (J5)  : UART RX activity (stretched)
##   led[2] = LD6 (T9)  : Sticky UART frame / protocol error
##   led[3] = LD7 (T10) : 1 Hz heartbeat
set_property -dict { PACKAGE_PIN H5    IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN J5    IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
set_property -dict { PACKAGE_PIN T9    IOSTANDARD LVCMOS33 } [get_ports { led[2] }]
set_property -dict { PACKAGE_PIN T10   IOSTANDARD LVCMOS33 } [get_ports { led[3] }]

## Asynchronous / Slow External I/O False Paths
set_false_path -from [get_ports { btn0_reset btn1_start rx }]
set_false_path -to   [get_ports { tx led[*] }]

## Configuration Bank & SPI Flash Settings (Arty A7-35T)
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property CFGBVS VCCO [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 33 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
