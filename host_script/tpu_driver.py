"""
Host-side UART driver for the Arty A7-35T TPU FPGA subsystem.

Matches fpga/rtl/host_controller.sv 11-opcode request/response framing:
    Frame: [OPCODE:1][LEN:1][PAYLOAD:LEN] -> [RESP_DATA...][ACK:1]
"""

from __future__ import annotations

import struct
from typing import Protocol

import numpy as np

# Protocol Opcodes
OP_SET_CONFIG = 0x01
OP_WRITE_ACTIVATION = 0x02
OP_WRITE_BIAS = 0x03
OP_EXEC = 0x04
OP_READ_RESULT = 0x05
OP_RESET = 0x06
OP_PING = 0x07
OP_WRITE_WEIGHT_BULK = 0x08
OP_WRITE_WEIGHT = 0x09
OP_LOAD_WEIGHT_TILE = 0x0A
OP_READ_CYCLES = 0x0B

# Response ACKs
ACK_OK = 0xAA
ACK_ERR = 0xEE
ACK_PING = 0xA5

# TPU Control Commands
CMD_COMPUTE = 0
CMD_DRAIN = 1
CMD_STORE = 2
CMD_CLEAR = 3

# TPU Activation Functions
ACT_RELU = 0
ACT_LEAKY_RELU = 1
ACT_BYPASS = 2
ACT_BINARY_STEP = 3

ROWS = 8
COLS = 8


class ByteTransport(Protocol):
    def write(self, data: bytes) -> int: ...
    def read(self, size: int) -> bytes: ...
    def reset_input_buffer(self) -> None: ...
    def close(self) -> None: ...


class SerialTransport:
    """pyserial-backed UART transport."""

    def __init__(self, port: str, baud: int = 921600, timeout: float = 2.0) -> None:
        import serial  # imported lazily so unit tests without pyserial can mock transport

        self._ser = serial.Serial(port=port, baudrate=baud, timeout=timeout)
        self._ser.reset_input_buffer()

    def write(self, data: bytes) -> int:
        written = self._ser.write(data)
        self._ser.flush()
        return int(written)

    def read(self, size: int) -> bytes:
        buf = bytearray()
        while len(buf) < size:
            chunk = self._ser.read(size - len(buf))
            if not chunk:
                raise TimeoutError(
                    f"UART read timeout: expected {size} bytes, got {len(buf)}"
                )
            buf.extend(chunk)
        return bytes(buf)

    def reset_input_buffer(self) -> None:
        self._ser.reset_input_buffer()

    def close(self) -> None:
        self._ser.close()


def pack_weight_matrix_to_bram(W: np.ndarray, base_tile: int = 0) -> tuple[bytes, int]:
    """Pack an (in_dim, out_dim) INT8 weight matrix into contiguous 64B BRAM tiles.

    Each 8x8 tile is stored column-major (col 0 rows 0..7, ..., col 7 rows 0..7)
    to match weight_mem.sv's 64-bit word layout and weight_buffer.sv's wr_data.
    Returns (packed_bytes, next_tile_index).
    """
    if W.ndim != 2 or W.shape[0] % ROWS != 0 or W.shape[1] % COLS != 0:
        raise ValueError(f"Weight matrix shape {W.shape} must be multiples of 8x8")

    n_inner = W.shape[0] // ROWS
    n_col_groups = W.shape[1] // COLS
    chunks: list[bytes] = []
    for cg in range(n_col_groups):
        for ip in range(n_inner):
            tile = W[ip * ROWS : (ip + 1) * ROWS, cg * COLS : (cg + 1) * COLS]
            chunks.append(np.ascontiguousarray(tile.T, dtype=np.int8).tobytes())
    return b"".join(chunks), base_tile + n_col_groups * n_inner


class TPUProtocolError(RuntimeError):
    """Raised when the FPGA responds with ACK_ERR or an unexpected ACK."""


class TPUDriver:
    """High-level driver for the Arty A7-35T TPU FPGA wrapper."""

    def __init__(self, transport: ByteTransport) -> None:
        self.txrx = transport

    @classmethod
    def open_serial(
        cls, port: str, baud: int = 921600, timeout: float = 2.0
    ) -> "TPUDriver":
        return cls(SerialTransport(port=port, baud=baud, timeout=timeout))

    def close(self) -> None:
        self.txrx.close()

    def _send_frame(
        self, opcode: int, payload: bytes = b"", resp_len: int = 0, expected_ack: int = ACK_OK
    ) -> bytes:
        if len(payload) > 255:
            raise ValueError(f"Payload length {len(payload)} exceeds 255-byte frame limit")
        frame = bytes([opcode & 0xFF, len(payload)]) + payload
        self.txrx.write(frame)
        resp = self.txrx.read(resp_len + 1)
        ack = resp[-1]
        if ack != expected_ack:
            raise TPUProtocolError(
                f"Opcode 0x{opcode:02X} returned ACK=0x{ack:02X} (expected 0x{expected_ack:02X})"
            )
        return resp[:-1]

    def ping(self) -> None:
        self._send_frame(OP_PING, b"", resp_len=0, expected_ack=ACK_PING)

    def reset(self) -> None:
        """Soft-reset the TPU core (preserves 64 KB weight BRAM and perf counter)."""
        self._send_frame(OP_RESET, b"", resp_len=0, expected_ack=ACK_OK)

    def set_config(self, act_sel: int, shift_amount: int, leak_shift: int = 0) -> None:
        payload = bytes([act_sel & 0x03, shift_amount & 0x1F, leak_shift & 0x07])
        self._send_frame(OP_SET_CONFIG, payload)

    def write_activation_tile(self, X_block: np.ndarray) -> None:
        """Write an (<=8, 8) INT8 activation block in a single 64-byte burst."""
        if X_block.ndim == 1:
            X_block = X_block[np.newaxis, :]
        n_rows, n_cols = X_block.shape
        if n_rows > ROWS or n_cols != COLS:
            raise ValueError(f"Activation block shape {X_block.shape} invalid (max 8x8)")
        padded = np.zeros((ROWS, COLS), dtype=np.int8)
        padded[:n_rows, :] = X_block.astype(np.int8)
        payload = np.ascontiguousarray(padded.T, dtype=np.int8).tobytes()
        self._send_frame(OP_WRITE_ACTIVATION, payload)

    def write_activation_col(self, col: int, col_vals: np.ndarray) -> None:
        col_bytes = np.asarray(col_vals, dtype=np.int8).reshape(ROWS).tobytes()
        self._send_frame(OP_WRITE_ACTIVATION, bytes([col & 0x07]) + col_bytes)

    def write_bias_tile(self, b_chunk: np.ndarray) -> None:
        if len(b_chunk) != COLS:
            raise ValueError(f"Expected 8 biases, got {len(b_chunk)}")
        payload = struct.pack("<8i", *[int(v) for v in b_chunk])
        self._send_frame(OP_WRITE_BIAS, payload)

    def write_bias_col(self, col: int, bias_val: int) -> None:
        payload = struct.pack("<Bi", col & 0x07, int(bias_val))
        self._send_frame(OP_WRITE_BIAS, payload)

    def write_weight_tile_uart(self, W_tile: np.ndarray) -> None:
        """Legacy direct UART write of one 8x8 weight tile (64B burst)."""
        if W_tile.shape != (ROWS, COLS):
            raise ValueError(f"Expected (8, 8) weight tile, got {W_tile.shape}")
        payload = np.ascontiguousarray(W_tile.T, dtype=np.int8).tobytes()
        self._send_frame(OP_WRITE_WEIGHT, payload)

    def write_weight_bulk(self, byte_addr: int, data: bytes, chunk_size: int = 240) -> None:
        """Upload raw weight bytes into the 64 KB BRAM starting at byte_addr."""
        if byte_addr < 0 or byte_addr + len(data) > 65536:
            raise ValueError(
                f"BRAM write [{byte_addr}, {byte_addr + len(data)}) exceeds 64 KB"
            )
        if not 1 <= chunk_size <= 253:
            raise ValueError("chunk_size must be between 1 and 253 bytes")
        offset = 0
        while offset < len(data):
            chunk = data[offset : offset + chunk_size]
            header = struct.pack("<H", byte_addr + offset)
            self._send_frame(OP_WRITE_WEIGHT_BULK, header + chunk)
            offset += len(chunk)

    def load_weight_tile(self, word_addr: int) -> None:
        """Trigger autonomous weight_loader for 8x8 tile at 64-bit word_addr."""
        if not 0 <= word_addr <= 8191 - 7:
            raise ValueError(f"Invalid tile word_addr {word_addr}")
        payload = struct.pack("<H", word_addr)
        self._send_frame(OP_LOAD_WEIGHT_TILE, payload)

    def exec_cmd(self, cmd: int) -> None:
        self._send_frame(OP_EXEC, bytes([cmd & 0x03]))

    def read_result_tile(self) -> np.ndarray:
        """Read full 8x8 INT8 result bank as shape (8, 8) [row, col]."""
        raw = self._send_frame(OP_READ_RESULT, b"", resp_len=64)
        return np.frombuffer(raw, dtype=np.int8).reshape(COLS, ROWS).T.copy()

    def read_result_col(self, col: int) -> np.ndarray:
        raw = self._send_frame(OP_READ_RESULT, bytes([col & 0x07]), resp_len=8)
        return np.frombuffer(raw, dtype=np.int8).copy()

    def read_cycles(self) -> int:
        """Snapshot and clear the 32-bit hardware compute+loader cycle counter."""
        raw = self._send_frame(OP_READ_CYCLES, b"", resp_len=4)
        return int(struct.unpack("<I", raw)[0])

    def run_layer_batch(
        self,
        X_batch: np.ndarray,
        W: np.ndarray,
        b: np.ndarray,
        shift: int,
        act_sel: int,
        leak_shift: int = 0,
        weight_mode: str = "bram",
        bram_base_tile: int = 0,
    ) -> np.ndarray:
        """Run one tiled layer for up to 8 samples [n_samples, in_dim] -> [n_samples, out_dim]."""
        if X_batch.ndim == 1:
            X_batch = X_batch[np.newaxis, :]
        n_samples, in_dim = X_batch.shape
        out_dim = W.shape[1]
        if not 1 <= n_samples <= ROWS:
            raise ValueError(f"Batch size must be 1..8, got {n_samples}")
        if W.shape[0] != in_dim or in_dim % ROWS != 0 or out_dim % COLS != 0:
            raise ValueError(f"Incompatible shapes X={X_batch.shape}, W={W.shape}")

        n_inner = in_dim // ROWS
        n_col_groups = out_dim // COLS
        self.set_config(act_sel=act_sel, shift_amount=shift, leak_shift=leak_shift)

        output = np.zeros((n_samples, out_dim), dtype=np.int8)
        for cg in range(n_col_groups):
            self.write_bias_tile(b[cg * COLS : (cg + 1) * COLS])
            self.exec_cmd(CMD_CLEAR)

            for ip in range(n_inner):
                if weight_mode == "bram":
                    tile_idx = bram_base_tile + cg * n_inner + ip
                    self.load_weight_tile(tile_idx * 8)
                elif weight_mode == "uart":
                    w_tile = W[ip * ROWS : (ip + 1) * ROWS, cg * COLS : (cg + 1) * COLS]
                    self.write_weight_tile_uart(w_tile)
                else:
                    raise ValueError(f"Unsupported weight_mode: {weight_mode}")

                x_chunk = X_batch[:, ip * ROWS : (ip + 1) * ROWS]
                self.write_activation_tile(x_chunk)
                self.exec_cmd(CMD_COMPUTE)

            self.exec_cmd(CMD_DRAIN)
            self.exec_cmd(CMD_STORE)
            tile_out = self.read_result_tile()
            output[:, cg * COLS : (cg + 1) * COLS] = tile_out[:n_samples, :]

        return output
