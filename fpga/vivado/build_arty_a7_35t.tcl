# =============================================================================
# Non-Project Batch Build for Digilent Arty A7-35T (xc7a35ticsg324-1L)
#
# Usage:
#   vivado -mode batch -source fpga/vivado/build_arty_a7_35t.tcl
#   vivado -mode batch -source fpga/vivado/build_arty_a7_35t.tcl \
#          -tclargs use_dsp=1 baud=921600 jobs=4
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file normalize [file join $script_dir ../..]]
set out_dir    [file join $repo_root build arty_a7_35t]
set rpt_dir    [file join $out_dir reports]

file mkdir $out_dir
file mkdir $rpt_dir

# Default build options
set part_name "xc7a35ticsg324-1L"
set top_name  "top_fpga"
set use_dsp   1
set baud_rate 921600
set num_jobs  4

foreach arg $argv {
    if {[regexp {^([^=]+)=(.+)$} $arg -> k v]} {
        switch -- $k {
            "use_dsp" { set use_dsp   $v }
            "baud"    { set baud_rate $v }
            "jobs"    { set num_jobs  $v }
            default   { puts "WARNING: Ignoring unknown argument '$arg'" }
        }
    }
}

set_param general.maxThreads $num_jobs
set_part $part_name

puts "=== Building $top_name for $part_name (use_dsp=$use_dsp, baud=$baud_rate) ==="

# Read core RTL (unmodified) and FPGA wrapper RTL
set core_sv [lsort [glob [file join $repo_root rtl *.sv]]]
set fpga_sv [lsort [glob [file join $repo_root fpga rtl *.sv]]]

foreach f [concat $core_sv $fpga_sv] {
    puts "  Adding SV: $f"
    read_verilog -sv $f
}

# Read constraints
set xdc_main  [file join $repo_root fpga constraints arty_a7_35t.xdc]
set xdc_synth [file join $repo_root fpga constraints arty_a7_35t_synth.xdc]
read_xdc $xdc_main
if {$use_dsp} {
    read_xdc -unmanaged $xdc_synth
}

# Synthesis
synth_design -top $top_name -part $part_name -generic "BAUD_RATE=$baud_rate"
write_checkpoint -force [file join $out_dir post_synth.dcp]
report_utilization -file [file join $rpt_dir utilization_synth.rpt]

# Implementation
opt_design
place_design -directive Explore
phys_opt_design -directive Explore
route_design -directive Explore

# Extra phys_opt pass if WNS < 0 before reporting
set wns_val [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
if {$wns_val < 0.0} {
    puts "INFO: Post-route WNS=$wns_val ns < 0, running post-route phys_opt_design..."
    phys_opt_design -directive Explore
    set wns_val [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
}

write_checkpoint -force [file join $out_dir post_route.dcp]

# Reports
report_utilization -file [file join $rpt_dir utilization_routed.rpt]
report_utilization -hierarchical -file [file join $rpt_dir utilization_hier.rpt]
report_timing_summary -max_paths 10 -routable_nets -report_unconstrained \
    -file [file join $rpt_dir timing_summary_routed.rpt] -warn_on_violation
report_drc -file [file join $rpt_dir drc_routed.rpt]
report_power -file [file join $rpt_dir power_routed.rpt]

set whs_val [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
puts "============================================================"
puts " Post-route WNS : $wns_val ns"
puts " Post-route WHS : $whs_val ns"
puts " Reports dir    : $rpt_dir"
puts "============================================================"

if {$wns_val < 0.0 || $whs_val < 0.0} {
    error "Timing closure failed (WNS=$wns_val ns, WHS=$whs_val ns)."
}

# Bitstream & SPI flash binary
set bit_path [file join $out_dir ${top_name}.bit]
set bin_path [file join $out_dir ${top_name}.bin]
write_bitstream -force -bin_file $bit_path

puts "Bitstream written: $bit_path"
puts "SPI flash image  : $bin_path"
