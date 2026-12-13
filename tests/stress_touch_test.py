#!/usr/bin/env python3
import sys, os, time, socket

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
# Send a series of touch events to running server
print("[*] Testing UDP port 8092 responsiveness...")
sock.sendto(b"move 600 800\n", ("127.0.0.1", 8092))
sock.sendto(b"rel_move 5 5\n", ("127.0.0.1", 8092))
sock.sendto(b"APP_NEXT\n", ("127.0.0.1", 8092))
sock.sendto(b"WIN_FIT 600\n", ("127.0.0.1", 8092))
sock.sendto(b"KEY escape\n", ("127.0.0.1", 8092))
print("[*] Events successfully dispatched without blocking.")
