## =============================================================================
## Synthesis-Only Attribute Constraints for Arty A7-35T (xc7a35ticsg324-1L)
##
## Forces the 64 INT8xINT8 MACs inside the 8x8 systolic array onto 64 of the
## 90 available DSP48E1 slices instead of fabric LUTs. This saves ~5,000+ LUTs
## on the smaller Artix-7 35T (20,800 LUTs total) without modifying rtl/*.sv.
## =============================================================================

set_property USE_DSP yes [get_cells -quiet u_tpu/u_systolic_array]
