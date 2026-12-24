import socket, sys
c = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=10)
c.sendall(b"x" * 300000); c.shutdown(socket.SHUT_WR)
print(c.recv(200).decode().strip())
