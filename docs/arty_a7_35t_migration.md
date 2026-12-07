# Migrating `tpu-core` to Digilent Arty A7-35T (`xc7a35ticsg324-1L`)

This guide documents the complete, self-contained FPGA port of the 8×8 TPU core to the **Digilent Arty A7-35T** (`xc7a35ticsg324-1L`) without modifying any file in [`rtl/`](../rtl/).

---

## 1. Arty A7-100T vs. Arty A7-35T Resource Comparison

Both boards share the same **CSG324** package and identical board peripheral pinout (100 MHz oscillator, FTDI USB-UART, buttons, and LEDs). The primary constraint difference is programmable logic capacity and speed grade:

| Resource | Arty A7-100T (`xc7a100tcsg324-1`) | Arty A7-35T (`xc7a35ticsg324-1L`) | TPU Core + BRAM Subsystem Usage (Estimated) |
|---|---|---|---|
| Logic Cells | 101,440 | 33,280 | ~30–45% (with DSP48E1 MACs) |
| Slice LUTs | 63,400 | 20,800 | ~7,500–9,500 (~36–46%) |
| Slice Registers (FFs) | 126,800 | 41,600 | ~8,500 (~20%) |
| Block RAM (36 Kb) | 135 (4,860 Kb) | 50 (1,800 Kb / 225 KB) | 16 (`weight_mem` 64 KB, 32%) |
| DSP48E1 Slices | 240 | 90 | 64 (`u_tpu/u_systolic_array`, 71%) |
| Speed Grade | `-1` (1.00 V) | `-1L` (1.00 V / low-power) | 100 MHz target (`10.0 ns`) |

### Why XDC `USE_DSP` Mapping Is Used

With default LUT-based multipliers, 64 INT8×INT8 MACs consume several thousand LUTs and push total LUT utilization on the 35T uncomfortably high for congestion and `-1L` timing closure.

To preserve **100% unmodified [`rtl/`](../rtl/)** (keeping ASIC/Sky130 Yosys and cocotb flows identical), [`fpga/constraints/arty_a7_35t_synth.xdc`](../fpga/constraints/arty_a7_35t_synth.xdc) applies a synthesis-only attribute:

```tcl
set_property USE_DSP yes [get_cells -quiet u_tpu/u_systolic_array]
```

This maps all 64 PE MACs onto **64 of the 90 DSP48E1 slices** (71%), freeing fabric LUTs for the drain requantization pipeline, register files, and UART controller.

---

## 2. Implemented FPGA Files

| Path | Role |
|---|---|
| [`fpga/rtl/top_fpga.sv`](../fpga/rtl/top_fpga.sv) | Board top-level: BTN0 reset sync, soft-reset gating, BTN1 debounce trigger, `perf_cycles` counter, status LEDs, `u_tpu` (`rtl/top.sv`) |
| [`fpga/rtl/uart_top.sv`](../fpga/rtl/uart_top.sv) | Integrates `uart_rx`, `uart_tx`, and `host_controller` |
| [`fpga/rtl/uart_rx.sv`](../fpga/rtl/uart_rx.sv) | 100 MHz / 921600 baud UART receiver with 2-flop input sync and frame-error pulse |
| [`fpga/rtl/uart_tx.sv`](../fpga/rtl/uart_tx.sv) | 100 MHz / 921600 baud UART transmitter |
| [`fpga/rtl/host_controller.sv`](../fpga/rtl/host_controller.sv) | 11-opcode streaming protocol bridge + opcode-latched `wb_src_sel` mux control |
| [`fpga/rtl/weight_mem.sv`](../fpga/rtl/weight_mem.sv) | 64 KB asymmetric dual-port BRAM (8-bit write / 64-bit sync read, 16 × `RAMB36E1`) |
| [`fpga/rtl/weight_loader.sv`](../fpga/rtl/weight_loader.sv) | Autonomous 10-cycle tile loader from `weight_mem` into TPU weight buffer |
| [`fpga/constraints/arty_a7_35t.xdc`](../fpga/constraints/arty_a7_35t.xdc) | Pinout, 100 MHz clock constraint, false paths, and SPI flash settings |
| [`fpga/constraints/arty_a7_35t_synth.xdc`](../fpga/constraints/arty_a7_35t_synth.xdc) | Synthesis-only `USE_DSP yes` mapping for `u_tpu/u_systolic_array` |
| [`fpga/vivado/build_arty_a7_35t.tcl`](../fpga/vivado/build_arty_a7_35t.tcl) | Non-project batch synthesis, place-and-route, timing/utilization reports, `.bit` + `.bin` |
| [`fpga/vivado/create_project_arty_a7_35t.tcl`](../fpga/vivado/create_project_arty_a7_35t.tcl) | Vivado GUI `.xpr` project generator |
| [`fpga/vivado/program_arty_a7_35t.tcl`](../fpga/vivado/program_arty_a7_35t.tcl) | JTAG bitstream programmer |
| [`host_script/tpu_driver.py`](../host_script/tpu_driver.py) | Host Python UART driver and tile packing utilities |
| [`host_script/run_iris.py`](../host_script/run_iris.py) | End-to-end Iris (`4 -> 8 -> 3`) inference runner |
| [`host_script/run_mnist.py`](../host_script/run_mnist.py) | End-to-end MNIST (`784 -> 64 -> 10`) inference runner |
| [`tb/fpga/tb_top_fpga.py`](../tb/fpga/tb_top_fpga.py) | cocotb + Verilator full-chip UART simulation testbench |
| [`tb/fpga/test_protocol_selftest.py`](../tb/fpga/test_protocol_selftest.py) | Pure-Python byte-level protocol & bit-exact inference self-test |

---

## 3. Arty A7-35T Pin Mapping

| Signal | Direction | Package Pin | Board Net | Function |
|---|---|---|---|---|
| `clk` | Input | `E3` | `CLK100MHZ` | 100 MHz system clock |
| `rx` | Input | `A9` | `UART_TXD_IN` | FTDI USB-UART RX (PC → FPGA) |
| `tx` | Output | `D10` | `UART_RXD_OUT` | FTDI USB-UART TX (FPGA → PC) |
| `btn0_reset` | Input | `D9` | `BTN0` | Physical async reset (active-high) |
| `btn1_start` | Input | `C9` | `BTN1` | Debounced `CMD_COMPUTE` trigger |
| `led[0]` | Output | `H5` | `LD4` | TPU FSM or `weight_loader` busy |
| `led[1]` | Output | `J5` | `LD5` | Stretched UART RX activity |
| `led[2]` | Output | `T9` | `LD6` | Sticky UART frame or protocol error |
| `led[3]` | Output | `T10` | `LD7` | 1 Hz heartbeat |

---

## 4. UART Host Protocol (`921600 8N1`)

Request frame: `[OPCODE:1][LEN:1][PAYLOAD:LEN]`  
Response frame: `[RESP_DATA...][ACK:1]` (`ACK_OK=0xAA`, `ACK_ERR=0xEE`, `ACK_PING=0xA5`)

| Opcode | Name | `LEN` | Payload | Response |
|---|---|---|---|---|
| `0x01` | `OP_SET_CONFIG` | `3` | `[act_sel, shift_amount, leak_shift]` | `ACK_OK` |
| `0x02` | `OP_WRITE_ACTIVATION` | `9` or `64` | `[col, r0..r7]` or 8-col burst `[col0..col7]` | `ACK_OK` |
| `0x03` | `OP_WRITE_BIAS` | `5` or `32` | `[col, b_le(4B)]` or 8-bias burst `[b0..b7]` | `ACK_OK` |
| `0x04` | `OP_EXEC` | `1` | `[cmd]` (`0=COMPUTE, 1=DRAIN, 2=STORE, 3=CLEAR`) | `ACK_OK` (after `done`) |
| `0x05` | `OP_READ_RESULT` | `1` or `0` | `[col]` (`LEN=1`) or empty (`LEN=0`, full 8×8) | `8B` or `64B` + `ACK_OK` |
| `0x06` | `OP_RESET` | `0` | — | `ACK_OK` (preserves BRAM + cycles) |
| `0x07` | `OP_PING` | `0` | — | `ACK_PING (0xA5)` |
| `0x08` | `OP_WRITE_WEIGHT_BULK` | `>=3` | `[addr_lo, addr_hi, bytes...]` (into 64 KB BRAM) | `ACK_OK` |
| `0x09` | `OP_WRITE_WEIGHT` | `9` or `64` | Legacy UART write to weight buffer | `ACK_OK` |
| `0x0A` | `OP_LOAD_WEIGHT_TILE` | `2` | `[word_addr_lo, word_addr_hi]` (10-cycle BRAM→WB) | `ACK_OK` |
| `0x0B` | `OP_READ_CYCLES` | `0` | — (snapshot + clear 32-bit `perf_cycles`) | `cycles(4B LE)` + `ACK_OK` |

---

## 5. Build, Verification, and Bring-up Commands

### A. Protocol & Host Self-Test (Pure Python)

```bash
python3 tb/fpga/test_protocol_selftest.py
```

### B. Full-Chip UART RTL Simulation (cocotb + Verilator)

```bash
cd tb/fpga
make
```

### C. Vivado Batch Synthesis, Implementation, and Bitstream

```bash
vivado -mode batch -source fpga/vivado/build_arty_a7_35t.tcl
```

Outputs are generated under `build/arty_a7_35t/`:
- `top_fpga.bit` / `top_fpga.bin`
- `reports/utilization_routed.rpt`, `reports/utilization_hier.rpt`
- `reports/timing_summary_routed.rpt`, `reports/drc_routed.rpt`, `reports/power_routed.rpt`

To open a Vivado GUI project instead:

```bash
vivado -mode batch -source fpga/vivado/create_project_arty_a7_35t.tcl
```

To program the Arty A7-35T over JTAG:

```bash
vivado -mode batch -source fpga/vivado/program_arty_a7_35t.tcl
```

### D. Host Inference on Hardware

```bash
pip install -r host_script/requirements.txt

# Iris (30 samples, BRAM weight path)
python3 host_script/run_iris.py --port /dev/ttyUSB1

# MNIST (100 samples, batch x8, 51,200 B BRAM weight upload)
python3 host_script/run_mnist.py --port /dev/ttyUSB1 --mode batch
```
