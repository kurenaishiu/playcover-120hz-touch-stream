#!/usr/bin/env python3
"""Smoke test for PlayTools RemoteTouchBridge AF_UNIX DGRAM socket."""

import os
import socket
import struct
import time

SOCK_PATH = os.path.expanduser("~/Library/Containers/io.playcover.PlayCover/touch_bridge.sock")
MAGIC = 0x50545443  # 'PTTC'

EVENT_DOWN = 0x01
EVENT_UP = 0x02
EVENT_MOVE = 0x03
EVENT_CANCEL = 0x04
EVENT_CANCEL_ALL = 0x05

FMT = "<IBBHIffffI"  # 32 bytes packed


def send_pkt(sock, seq, event_type, pointer_id, x, y, pressure=1.0, major_rad=10.0):
    pkt = struct.pack(FMT, MAGIC, event_type, 0, 0, pointer_id, x, y, pressure, major_rad, seq)
    assert len(pkt) == 32
    sock.sendto(pkt, SOCK_PATH)


def main():
    if not os.path.exists(SOCK_PATH):
        print(f"Socket not found at {SOCK_PATH} (is the PlayCover app running?)")
        return 1

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    try:
        seq = 1
        # Simulate 2 simultaneous fingers
        send_pkt(sock, seq, EVENT_DOWN, 1, 0.15, 0.78); seq += 1
        send_pkt(sock, seq, EVENT_DOWN, 2, 0.85, 0.78); seq += 1
        time.sleep(0.05)
        send_pkt(sock, seq, EVENT_MOVE, 1, 0.16, 0.78); seq += 1
        send_pkt(sock, seq, EVENT_MOVE, 2, 0.84, 0.78); seq += 1
        time.sleep(0.05)
        send_pkt(sock, seq, EVENT_UP, 1, 0.16, 0.78); seq += 1
        send_pkt(sock, seq, EVENT_UP, 2, 0.84, 0.78); seq += 1
        time.sleep(0.02)
        send_pkt(sock, seq, EVENT_CANCEL_ALL, 0, 0.0, 0.0); seq += 1
        print(f"Sent {seq - 1} test packets to {SOCK_PATH} successfully.")
    finally:
        sock.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
