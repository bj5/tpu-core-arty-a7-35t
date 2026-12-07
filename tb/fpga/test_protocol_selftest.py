"""
Pure-Python end-to-end self-test for the Arty A7-35T TPU FPGA protocol & host scripts.

Emulates fpga/rtl/host_controller.sv, weight_mem.sv, weight_loader.sv, and rtl/top.sv
bit-exactly at the byte-framing and INT8 arithmetic levels, then drives host_script/
end-to-end across:
  1. All 11 opcodes + error framing recovery + soft reset BRAM persistence
  2. Full Iris (30/30 bit-exact) on both BRAM and UART weight paths
  3. Full MNIST (100/100 bit-exact) in both batch x8 and single modes
  4. Full custom MNIST digits (10/10 bit-exact)
"""

from __future__ import annotations

import os
import struct
import sys

import numpy as np

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOST_DIR = os.path.join(REPO_ROOT, "host_script")
if HOST_DIR not in sys.path:
    sys.path.insert(0, HOST_DIR)

from run_iris import run_iris
from run_mnist import CUSTOM_NPZ, DEFAULT_NPZ as MNIST_NPZ, run_mnist
from tpu_driver import (
    ACK_ERR,
    ACK_OK,
    ACK_PING,
    ACT_BINARY_STEP,
    ACT_BYPASS,
    ACT_LEAKY_RELU,
    ACT_RELU,
    CMD_CLEAR,
    CMD_COMPUTE,
    CMD_DRAIN,
    CMD_STORE,
    OP_EXEC,
    OP_LOAD_WEIGHT_TILE,
    OP_PING,
    OP_READ_CYCLES,
    OP_READ_RESULT,
    OP_RESET,
    OP_SET_CONFIG,
    OP_WRITE_ACTIVATION,
    OP_WRITE_BIAS,
    OP_WRITE_WEIGHT,
    OP_WRITE_WEIGHT_BULK,
    TPUDriver,
    TPUProtocolError,
)


def _arith_rshift(val: int, shift: int) -> int:
    return val >> shift


def _clamp_int8(val: int) -> int:
    return max(-128, min(127, val))


class ArtyTPUHardwareEmulator:
    """Byte-accurate emulator of top_fpga.sv + rtl/top.sv for host-script testing."""

    def __init__(self) -> None:
        self.rx_buf = bytearray()
        self.tx_buf = bytearray()

        # 64 KB BRAM weight memory (survives OP_RESET)
        self.weight_mem = bytearray(65536)

        # Perf counter (survives OP_RESET, cleared on OP_READ_CYCLES)
        self.perf_cycles = 0

        # TPU core state (cleared on OP_RESET)
        self._reset_tpu_core()

        # Protocol state
        self.err_sticky = False

    def _reset_tpu_core(self) -> None:
        self.act_sel = 0
        self.shift_amount = 0
        self.leak_shift = 0
        self.wb_shadow = np.zeros((8, 8), dtype=np.int8)
        self.ub_write = np.zeros((8, 8), dtype=np.int8)
        self.ub_result = np.zeros((8, 8), dtype=np.int8)
        self.bias_reg = np.zeros(8, dtype=np.int32)
        self.acc_reg = np.zeros((8, 8), dtype=np.int32)

    # ByteTransport interface
    def write(self, data: bytes) -> int:
        self.rx_buf.extend(data)
        self._process_frames()
        return len(data)

    def read(self, size: int) -> bytes:
        if len(self.tx_buf) < size:
            raise TimeoutError(
                f"Emulator TX buffer underrun: requested {size}, available {len(self.tx_buf)}"
            )
        out = bytes(self.tx_buf[:size])
        del self.tx_buf[:size]
        return out

    def reset_input_buffer(self) -> None:
        self.tx_buf.clear()

    def close(self) -> None:
        pass

    def _process_frames(self) -> None:
        while len(self.rx_buf) >= 2:
            op = self.rx_buf[0]
            plen = self.rx_buf[1]
            if len(self.rx_buf) < 2 + plen:
                return
            payload = bytes(self.rx_buf[2 : 2 + plen])
            del self.rx_buf[: 2 + plen]
            self._handle_command(op, payload)

    def _handle_command(self, op: int, payload: bytes) -> None:
        plen = len(payload)

        if op == OP_PING and plen == 0:
            self.tx_buf.append(ACK_PING)
            return

        if op == OP_RESET and plen == 0:
            self._reset_tpu_core()
            self.err_sticky = False
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_SET_CONFIG and plen == 3:
            self.act_sel = payload[0] & 0x03
            self.shift_amount = payload[1] & 0x1F
            self.leak_shift = payload[2] & 0x07
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_WRITE_ACTIVATION and plen in (9, 64):
            if plen == 9:
                col = payload[0] & 0x07
                self.ub_write[:, col] = np.frombuffer(payload[1:], dtype=np.int8)
            else:
                self.ub_write[:, :] = np.frombuffer(payload, dtype=np.int8).reshape(8, 8).T
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_WRITE_WEIGHT and plen in (9, 64):
            if plen == 9:
                col = payload[0] & 0x07
                self.wb_shadow[:, col] = np.frombuffer(payload[1:], dtype=np.int8)
            else:
                self.wb_shadow[:, :] = np.frombuffer(payload, dtype=np.int8).reshape(8, 8).T
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_WRITE_BIAS and plen in (5, 32):
            if plen == 5:
                col = payload[0] & 0x07
                self.bias_reg[col] = struct.unpack("<i", payload[1:5])[0]
            else:
                self.bias_reg[:] = np.array(struct.unpack("<8i", payload), dtype=np.int32)
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_WRITE_WEIGHT_BULK and plen >= 3:
            addr = struct.unpack("<H", payload[:2])[0]
            data = payload[2:]
            end = addr + len(data)
            if end > len(self.weight_mem):
                self.err_sticky = True
                self.tx_buf.append(ACK_ERR)
                return
            self.weight_mem[addr:end] = data
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_LOAD_WEIGHT_TILE and plen == 2:
            word_addr = struct.unpack("<H", payload)[0] & 0x1FFF
            byte_addr = word_addr * 8
            tile_bytes = bytes(self.weight_mem[byte_addr : byte_addr + 64])
            self.wb_shadow[:, :] = np.frombuffer(tile_bytes, dtype=np.int8).reshape(8, 8).T
            self.perf_cycles += 10  # matches 10-cycle weight_loader latency
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_EXEC and plen == 1:
            cmd = payload[0] & 0x03
            self._exec_tpu(cmd)
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_READ_RESULT and plen in (0, 1):
            if plen == 1:
                col = payload[0] & 0x07
                self.tx_buf.extend(self.ub_result[:, col].astype(np.int8).tobytes())
            else:
                self.tx_buf.extend(
                    np.ascontiguousarray(self.ub_result.T, dtype=np.int8).tobytes()
                )
            self.tx_buf.append(ACK_OK)
            return

        if op == OP_READ_CYCLES and plen == 0:
            val = self.perf_cycles & 0xFFFFFFFF
            self.perf_cycles = 0
            self.tx_buf.extend(struct.pack("<I", val))
            self.tx_buf.append(ACK_OK)
            return

        self.err_sticky = True
        self.tx_buf.append(ACK_ERR)

    def _exec_tpu(self, cmd: int) -> None:
        if cmd == CMD_CLEAR:
            self.acc_reg.fill(0)
            self.perf_cycles += 1
        elif cmd == CMD_COMPUTE:
            # Matches unified_buffer transposed copy (active = write.T) & systolic A * W
            # active[r][c] = write[c][r], streamed so PE grid computes write @ W
            a = self.ub_write.astype(np.int32)
            w = self.wb_shadow.astype(np.int32)
            self.acc_reg += a @ w
            # LOAD_W(1) + WAIT_W(10) + LOAD_A(9) + COMPUTE_WAIT(23) = 43 cycles
            self.perf_cycles += 43
        elif cmd == CMD_DRAIN:
            # Matches top.sv + bias_add + relu/leaky_relu/bypass/binary_step
            for c in range(8):
                b = int(self.bias_reg[c])
                for r in range(8):
                    v = int(self.acc_reg[r, c]) + b
                    if self.act_sel == ACT_RELU:
                        clipped = 0 if v < 0 else v
                        shifted = _arith_rshift(clipped, self.shift_amount)
                        out_v = min(127, shifted)
                    elif self.act_sel == ACT_LEAKY_RELU:
                        shifted = _arith_rshift(v, self.shift_amount)
                        leaked = _arith_rshift(shifted, self.leak_shift) if shifted < 0 else shifted
                        out_v = _clamp_int8(leaked)
                    elif self.act_sel == ACT_BYPASS:
                        shifted = _arith_rshift(v, self.shift_amount)
                        out_v = _clamp_int8(shifted)
                    elif self.act_sel == ACT_BINARY_STEP:
                        out_v = 1 if v > 0 else 0
                    else:
                        out_v = _clamp_int8(_arith_rshift(v, self.shift_amount))
                    self.ub_write[r, c] = np.int8(out_v)
            self.perf_cycles += 10  # pipelined drain (8 + 2 cycles)
        elif cmd == CMD_STORE:
            self.ub_result[:, :] = self.ub_write[:, :]
            self.perf_cycles += 1


def test_protocol_edge_cases() -> None:
    emu = ArtyTPUHardwareEmulator()
    drv = TPUDriver(emu)

    drv.ping()

    # Invalid opcode / len recovery
    emu.write(bytes([0x7F, 0x02, 0x11, 0x22]))
    assert emu.read(1) == bytes([ACK_ERR])
    assert emu.err_sticky is True
    drv.ping()

    # Single-column writes & reads
    col_act = np.array([10, -20, 30, -40, 50, -60, 70, -80], dtype=np.int8)
    drv.write_activation_col(2, col_act)
    assert np.array_equal(emu.ub_write[:, 2], col_act)

    drv.write_bias_col(3, -123456)
    assert int(emu.bias_reg[3]) == -123456

    # Verify BRAM & perf_cycles survive OP_RESET
    drv.write_weight_bulk(128, b"\x5A\xA5\x11\x22")
    drv.exec_cmd(CMD_CLEAR)
    assert emu.perf_cycles == 1
    drv.reset()
    assert emu.err_sticky is False
    assert bytes(emu.weight_mem[128:132]) == b"\x5A\xA5\x11\x22"
    assert drv.read_cycles() == 1
    assert drv.read_cycles() == 0

    # Verify single-column result read
    emu.ub_result[:, 4] = col_act
    assert np.array_equal(drv.read_result_col(4), col_act)

    # Verify invalid ACK raises TPUProtocolError
    try:
        drv._send_frame(0x7E, b"")
    except TPUProtocolError:
        pass
    else:
        raise AssertionError("Expected TPUProtocolError on invalid opcode")

    print("PASS: protocol edge cases, single-col ops, BRAM persistence, cycle counter")


def main() -> None:
    test_protocol_edge_cases()

    for wmode in ("bram", "uart"):
        drv = TPUDriver(ArtyTPUHardwareEmulator())
        res = run_iris(drv, weight_mode=wmode)
        assert res["ref_matches"] == 30 and res["true_matches"] == 30
        print(
            f"PASS: Iris ({wmode}) {res['ref_matches']}/{res['samples']} bit-exact, "
            f"avg_cycles={res['avg_cycles']:.1f}"
        )

    for mode in ("batch", "single"):
        drv = TPUDriver(ArtyTPUHardwareEmulator())
        res = run_mnist(drv, npz_path=MNIST_NPZ, mode=mode)
        assert res["ref_matches"] == 100
        print(
            f"PASS: MNIST ({mode}) {res['ref_matches']}/{res['samples']} bit-exact, "
            f"avg_cycles/sample={res['avg_cycles_per_sample']:.1f}"
        )

    drv = TPUDriver(ArtyTPUHardwareEmulator())
    res_custom = run_mnist(drv, npz_path=CUSTOM_NPZ, mode="batch")
    assert res_custom["ref_matches"] == 10
    print(
        f"PASS: MNIST custom {res_custom['ref_matches']}/{res_custom['samples']} bit-exact"
    )


if __name__ == "__main__":
    main()
