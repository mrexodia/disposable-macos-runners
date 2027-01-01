"""Connect ten times from one source port. The server closes first every time, so only
the gateway could still remember the previous connection."""
import socket, sys, time
for n in range(10):
    c = socket.socket()
    c.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    c.bind(("", 40000))
    c.settimeout(5)
    c.connect((sys.argv[1], 80))
    c.sendall(b"GET /hello.txt HTTP/1.0\r\n\r\n")
    data = b""
    while chunk := c.recv(65536):
        data += chunk
    assert b"hello" in data
    c.close()
    time.sleep(0.2)  # until the gateway's last ACK arrives, this side still holds the port
print("10 connections")
