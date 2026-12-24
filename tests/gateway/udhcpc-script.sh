#!/bin/sh
# Minimal udhcpc hook: apply the lease and record what the server offered.
[ "$1" = "bound" ] || [ "$1" = "renew" ] || exit 0
ip addr flush dev "$interface"
ip addr add "$ip/$mask" dev "$interface"
[ -n "$mtu" ] && ip link set "$interface" mtu "$mtu"
for r in $router; do ip route add default via "$r" dev "$interface"; done
: > /etc/resolv.conf
for d in $dns; do echo "nameserver $d" >> /etc/resolv.conf; done
echo "LEASE ip=$ip mask=$mask router=$router dns=$dns mtu=$mtu lease=$lease" > /tmp/lease.txt
