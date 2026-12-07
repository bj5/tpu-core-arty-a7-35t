# =============================================================================
# Create Vivado GUI Project for Digilent Arty A7-35T (xc7a35ticsg324-1L)
#
# Usage:
#   vivado -mode batch -source fpga/vivado/create_project_arty_a7_35t.tcl
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file normalize [file join $script_dir ../..]]
set proj_dir   [file join $repo_root build arty_a7_35t_proj]
set proj_name  "tpu_arty_a7_35t"
set part_name  "xc7a35ticsg324-1L"

create_project $proj_name $proj_dir -part $part_name -force

# Attach Digilent board part if installed in Vivado board store
set board_candidates [get_board_parts -quiet digilentinc.com:arty-a7-35:part0:*]
if {[llength $board_candidates] > 0} {
    set_property board_part [lindex $board_candidates end] [current_project]
    puts "Attached board_part: [get_property board_part [current_project]]"
} else {
    puts "INFO: Digilent board_part not installed; using part $part_name directly."
}

set core_sv [lsort [glob [file join $repo_root rtl *.sv]]]
set fpga_sv [lsort [glob [file join $repo_root fpga rtl *.sv]]]

add_files -fileset sources_1 [concat $core_sv $fpga_sv]
set_property file_type SystemVerilog [get_files *.sv]
set_property top top_fpga [current_fileset]

set xdc_main  [file join $repo_root fpga constraints arty_a7_35t.xdc]
set xdc_synth [file join $repo_root fpga constraints arty_a7_35t_synth.xdc]

add_files -fileset constrs_1 [list $xdc_main $xdc_synth]
set_property USED_IN {synthesis} [get_files $xdc_synth]

update_compile_order -fileset sources_1
puts "Created Vivado project at: [file join $proj_dir ${proj_name}.xpr]"
