# =============================================================================
# Program Digilent Arty A7-35T Bitstream over JTAG
#
# Usage:
#   vivado -mode batch -source fpga/vivado/program_arty_a7_35t.tcl
#   vivado -mode batch -source fpga/vivado/program_arty_a7_35t.tcl \
#          -tclargs build/arty_a7_35t/top_fpga.bit
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file normalize [file join $script_dir ../..]]
set bit_path   [file join $repo_root build arty_a7_35t top_fpga.bit]

if {[llength $argv] >= 1 && [lindex $argv 0] ne ""} {
    set bit_path [file normalize [lindex $argv 0]]
}

if {![file exists $bit_path]} {
    error "Bitstream not found: $bit_path"
}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target

set devs [get_hw_devices xc7a35t*]
if {[llength $devs] == 0} {
    error "No xc7a35t* FPGA device found on JTAG target."
}

set dev [lindex $devs 0]
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev

set_property PROGRAM.FILE $bit_path $dev
program_hw_devices $dev
refresh_hw_device $dev

puts "Successfully programmed $dev with $bit_path"
close_hw_target
disconnect_hw_server
close_hw_manager
