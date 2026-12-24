#!/usr/bin/env python3
"""Stand-in for a VM: a Linux TAP device whose frames go over a datagram
socketpair, exactly the transport `tart run --net-fd` gives vmgate."""
import fcntl, os, select, socket, struct, subprocess, sys

TUNSETIFF, IFF_TAP, IFF_NO_PI = 0x400454CA, 0x0002, 0x1000
ifname, netns, vmgate_args = sys.argv[1], sys.argv[2], sys.argv[3:]

tap = os.open("/dev/net/tun", os.O_RDWR)
fcntl.ioctl(tap, TUNSETIFF, struct.pack("16sH", ifname.encode(), IFF_TAP | IFF_NO_PI))
subprocess.check_call(["ip", "link", "set", ifname, "netns", netns])
subprocess.check_call(["ip", "netns", "exec", netns, "ip", "link", "set", ifname, "up"])

vm_end, gw_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
for s in (vm_end, gw_end):
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
gate = subprocess.Popen(["../../build/vmgate", "-vm-fd", str(gw_end.fileno())] + vmgate_args,
                        pass_fds=[gw_end.fileno()])
gw_end.close()
print("bridge ready", flush=True)
try:
    while gate.poll() is None:
        r, _, _ = select.select([tap, vm_end], [], [], 1.0)
        if tap in r:
            vm_end.send(os.read(tap, 65536))
        if vm_end in r:
            os.write(tap, vm_end.recv(65536))
finally:
    gate.terminate()
