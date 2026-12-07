# =============================================================================
# Makefile — cocotb testbench for Arty A7-35T top_fpga.sv
# Run from tb/fpga/ directory:  make
# Clean:                        make clean
# =============================================================================

SIM           ?= verilator
TOPLEVEL_LANG ?= verilog

VERILOG_SOURCES = $(wildcard ../../rtl/*.sv) $(wildcard ../../fpga/rtl/*.sv)

TOPLEVEL = top_fpga
MODULE   = tb_top_fpga

# Fast UART & short debounce/heartbeat parameters for simulation speed
EXTRA_ARGS += --timing -Wall -Wno-fatal --trace --trace-structs
EXTRA_ARGS += -I../../rtl -I../../fpga/rtl
EXTRA_ARGS += -GCLK_FREQ=100000000 -GBAUD_RATE=10000000
EXTRA_ARGS += -GDEBOUNCE_CYCLES=4 -GRX_STRETCH_CYCLES=16 -GHB_HALF_CYCLES=32

include $(shell cocotb-config --makefiles)/Makefile.sim

clean::
	rm -rf sim_build results.xml __pycache__ dump.vcd sim.log
