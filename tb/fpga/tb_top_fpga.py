"""
cocotb testbench for fpga/rtl/top_fpga.sv (Arty A7-35T FPGA wrapper).

Simulates physical UART RX/TX waveforms, 64 KB BRAM weight subsystem,
11-opcode host_controller protocol, soft reset, cycle counter, LEDs,
BTN1 trigger, and end-to-end Iris inference against the unmodified rtl/top.sv.
"""

import os
import struct
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge
import numpy as np

HOST_SCRIPT_DIR = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "..", "host_script")
)
if HOST_SCRIPT_DIR not in sys.path:
    sys.path.insert(0, HOST_SCRIPT_DIR)

from tpu_driver import (
    ACK_ERR,
    ACK_OK,
    ACK_PING,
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
    pack_weight_matrix_to_bram,
)

# Must match Makefile -G overrides
CLKS_PER_BIT = 10


async def wait_cycles(dut, n: int) -> None:
    for _ in range(n):
        await RisingEdge(dut.clk)


async def init_and_reset(dut) -> None:
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.btn0_reset.value = 1
    dut.btn1_start.value = 0
    dut.rx.value = 1
    await wait_cycles(dut, 5)
    dut.btn0_reset.value = 0
    await wait_cycles(dut, 5)


async def uart_send_byte(dut, byte_val: int) -> None:
    # Start bit
    dut.rx.value = 0
    await wait_cycles(dut, CLKS_PER_BIT)
    # 8 data bits LSB-first
    for bit in range(8):
        dut.rx.value = (byte_val >> bit) & 1
        await wait_cycles(dut, CLKS_PER_BIT)
    # Stop bit
    dut.rx.value = 1
    await wait_cycles(dut, CLKS_PER_BIT)


async def uart_recv_byte(dut, timeout_bits: int = 5000) -> int:
    for _ in range(timeout_bits * CLKS_PER_BIT):
        await RisingEdge(dut.clk)
        if int(dut.tx.value) == 0:
            break
    else:
        raise TimeoutError("Timed out waiting for UART TX start bit")

    # Sample at mid-bit of start bit, then step 1 bit-period per data bit
    await wait_cycles(dut, CLKS_PER_BIT // 2)
    assert int(dut.tx.value) == 0, "UART TX glitch on start bit"

    val = 0
    for bit in range(8):
        await wait_cycles(dut, CLKS_PER_BIT)
        val |= (int(dut.tx.value) & 1) << bit

    await wait_cycles(dut, CLKS_PER_BIT)
    assert int(dut.tx.value) == 1, "UART TX framing error: missing stop bit"
    return val


async def send_frame(dut, opcode: int, payload: bytes = b"", resp_len: int = 0) -> bytes:
    frame = bytes([opcode, len(payload)]) + payload
    rx_bytes: list[int] = []

    async def _rx_task() -> None:
        for _ in range(resp_len + 1):
            rx_bytes.append(await uart_recv_byte(dut))

    rx_coro = cocotb.start_soon(_rx_task())
    for b in frame:
        await uart_send_byte(dut, b)
    await rx_coro
    return bytes(rx_bytes)


@cocotb.test()
async def t1_ping_and_error_recovery(dut):
    """Verify OP_PING, invalid opcode draining -> ACK_ERR + led[2], and OP_RESET clear."""
    await init_and_reset(dut)

    resp = await send_frame(dut, OP_PING)
    assert resp == bytes([ACK_PING]), f"Expected ACK_PING, got {resp.hex()}"

    # Invalid opcode 0x7F with 2 payload bytes must drain 2 bytes and reply ACK_ERR
    resp = await send_frame(dut, 0x7F, b"\x12\x34")
    assert resp == bytes([ACK_ERR]), f"Expected ACK_ERR, got {resp.hex()}"
    assert (int(dut.led.value) >> 2) & 1 == 1, "led[2] error sticky flag not set"

    # Protocol framing must stay synchronized afterwards
    resp = await send_frame(dut, OP_PING)
    assert resp == bytes([ACK_PING])

    # OP_RESET clears sticky error
    resp = await send_frame(dut, OP_RESET)
    assert resp == bytes([ACK_OK])
    await wait_cycles(dut, 2)
    assert (int(dut.led.value) >> 2) & 1 == 0, "led[2] error flag not cleared by OP_RESET"


@cocotb.test()
async def t2_iris_uart_and_bram_paths(dut):
    """Run Iris samples via both legacy UART weight load and 64KB BRAM loader."""
    await init_and_reset(dut)

    iris_npz = os.path.join(
        os.path.dirname(__file__), "..", "top", "Iris", "iris_tpu_test.npz"
    )
    data = np.load(iris_npz)
    W1, W2 = data["W1"], data["W2"]
    b1, b2 = data["b1"], data["b2"]
    shift1 = int(data["shift1"])
    shift2 = int(data["shift2"])
    leak_shift = int(data["leak_shift"])
    X_test = data["X_test"]
    y_ref = data["y_ref"]

    # Clear initial perf counter
    resp = await send_frame(dut, OP_READ_CYCLES, resp_len=4)
    assert resp[-1] == ACK_OK

    # 1) Legacy UART weight path on sample 0
    x0 = np.zeros((8, 8), dtype=np.int8)
    x0[0, :] = X_test[0]

    assert (await send_frame(dut, OP_SET_CONFIG, bytes([ACT_RELU, shift1, 0])))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_WEIGHT, np.ascontiguousarray(W1.T, dtype=np.int8).tobytes()))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_BIAS, struct.pack("<8i", *[int(v) for v in b1])))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_ACTIVATION, np.ascontiguousarray(x0.T, dtype=np.int8).tobytes()))[-1] == ACK_OK
    for cmd in (CMD_CLEAR, CMD_COMPUTE, CMD_DRAIN):
        assert (await send_frame(dut, OP_EXEC, bytes([cmd])))[-1] == ACK_OK

    assert (await send_frame(dut, OP_SET_CONFIG, bytes([ACT_LEAKY_RELU, shift2, leak_shift])))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_WEIGHT, np.ascontiguousarray(W2.T, dtype=np.int8).tobytes()))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_BIAS, struct.pack("<8i", *[int(v) for v in b2])))[-1] == ACK_OK
    for cmd in (CMD_CLEAR, CMD_COMPUTE, CMD_DRAIN, CMD_STORE):
        assert (await send_frame(dut, OP_EXEC, bytes([cmd])))[-1] == ACK_OK

    res = await send_frame(dut, OP_READ_RESULT, resp_len=64)
    assert res[-1] == ACK_OK
    tile0 = np.frombuffer(res[:-1], dtype=np.int8).reshape(8, 8).T
    pred0 = int(np.argmax(tile0[0, :3].astype(np.int32)))
    assert pred0 == int(y_ref[0]), f"UART path sample 0 pred={pred0} != ref={y_ref[0]}"

    cyc_resp = await send_frame(dut, OP_READ_CYCLES, resp_len=4)
    assert cyc_resp[-1] == ACK_OK
    cycles_uart = struct.unpack("<I", cyc_resp[:-1])[0]
    assert cycles_uart > 0

    # Verify clear-on-read
    cyc_zero = await send_frame(dut, OP_READ_CYCLES, resp_len=4)
    assert struct.unpack("<I", cyc_zero[:-1])[0] == 0

    # 2) Upload W1 + W2 to BRAM once, soft-reset, then verify BRAM survives OP_RESET
    w1_bytes, l2_tile = pack_weight_matrix_to_bram(W1, base_tile=0)
    w2_bytes, _ = pack_weight_matrix_to_bram(W2, base_tile=l2_tile)
    blob = w1_bytes + w2_bytes
    assert (await send_frame(dut, OP_WRITE_WEIGHT_BULK, struct.pack("<H", 0) + blob))[-1] == ACK_OK
    assert (await send_frame(dut, OP_RESET))[-1] == ACK_OK

    for idx in range(3):
        xs = np.zeros((8, 8), dtype=np.int8)
        xs[0, :] = X_test[idx]
        assert (await send_frame(dut, OP_SET_CONFIG, bytes([ACT_RELU, shift1, 0])))[-1] == ACK_OK
        assert (await send_frame(dut, OP_LOAD_WEIGHT_TILE, struct.pack("<H", 0)))[-1] == ACK_OK
        assert (await send_frame(dut, OP_WRITE_BIAS, struct.pack("<8i", *[int(v) for v in b1])))[-1] == ACK_OK
        assert (await send_frame(dut, OP_WRITE_ACTIVATION, np.ascontiguousarray(xs.T, dtype=np.int8).tobytes()))[-1] == ACK_OK
        for cmd in (CMD_CLEAR, CMD_COMPUTE, CMD_DRAIN):
            assert (await send_frame(dut, OP_EXEC, bytes([cmd])))[-1] == ACK_OK

        assert (await send_frame(dut, OP_SET_CONFIG, bytes([ACT_LEAKY_RELU, shift2, leak_shift])))[-1] == ACK_OK
        assert (await send_frame(dut, OP_LOAD_WEIGHT_TILE, struct.pack("<H", l2_tile * 8)))[-1] == ACK_OK
        assert (await send_frame(dut, OP_WRITE_BIAS, struct.pack("<8i", *[int(v) for v in b2])))[-1] == ACK_OK
        for cmd in (CMD_CLEAR, CMD_COMPUTE, CMD_DRAIN, CMD_STORE):
            assert (await send_frame(dut, OP_EXEC, bytes([cmd])))[-1] == ACK_OK

        res = await send_frame(dut, OP_READ_RESULT, resp_len=64)
        assert res[-1] == ACK_OK
        tile = np.frombuffer(res[:-1], dtype=np.int8).reshape(8, 8).T
        pred = int(np.argmax(tile[0, :3].astype(np.int32)))
        assert pred == int(y_ref[idx]), f"BRAM path sample {idx} pred={pred} != ref={y_ref[idx]}"

    cyc_bram = struct.unpack("<I", (await send_frame(dut, OP_READ_CYCLES, resp_len=4))[:-1])[0]
    assert cyc_bram > cycles_uart, "BRAM loader cycles should be accounted in perf_cycles"


@cocotb.test()
async def t3_single_col_ops_and_btn1(dut):
    """Verify single-column activation/bias/result ops and debounced BTN1 COMPUTE trigger."""
    await init_and_reset(dut)

    # Clear perf counter
    _ = await send_frame(dut, OP_READ_CYCLES, resp_len=4)

    # Single-column activation write (col 0) & single-column bias write (col 0)
    col_act = np.array([1, 0, 0, 0, 0, 0, 0, 0], dtype=np.int8)
    assert (await send_frame(dut, OP_WRITE_ACTIVATION, bytes([0]) + col_act.tobytes()))[-1] == ACK_OK
    assert (await send_frame(dut, OP_WRITE_BIAS, struct.pack("<Bi", 0, 10)))[-1] == ACK_OK
    assert (await send_frame(dut, OP_READ_RESULT, bytes([0]), resp_len=8))[-1] == ACK_OK

    # Press BTN1 (> DEBOUNCE_CYCLES=4) while UART idle -> triggers CMD_COMPUTE
    dut.btn1_start.value = 1
    await wait_cycles(dut, 12)
    dut.btn1_start.value = 0
    await wait_cycles(dut, 60)

    cyc_resp = await send_frame(dut, OP_READ_CYCLES, resp_len=4)
    assert cyc_resp[-1] == ACK_OK
    btn_cycles = struct.unpack("<I", cyc_resp[:-1])[0]
    assert btn_cycles > 0, "Debounced BTN1 did not trigger TPU COMPUTE"
