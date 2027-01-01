#!/bin/bash
# End-to-end test of vmgate with a Linux network namespace standing in for the VM.
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
PROXY_KIND=${1:-microsocks}
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL  $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
G="ip netns exec guest"

cleanup() {
  pkill -f tapbridge.py; pkill -x microsocks; pkill -x wireproxy; pkill -x wireguard; pkill -x danted; pkill -x dnsd-bin
  pkill -f "http.server 80"; pkill -f halfclose-server.py; pkill -f accept-close.py; pkill -f "nc -l"
  sleep 0.3
  pkill -x openssl; ip link del m0 2>/dev/null  # deleting only the namespace removes it later, in the background
  ip netns del guest 2>/dev/null; ip netns del wan 2>/dev/null; ip link del wgsrv 2>/dev/null
  ip addr del 93.184.216.34/32 dev lo 2>/dev/null; ip addr del 1.1.1.1/32 dev lo 2>/dev/null
}
trap cleanup EXIT
cleanup >/dev/null 2>&1

ip addr add 93.184.216.34/32 dev lo; ip addr add 1.1.1.1/32 dev lo
./dnsd-bin 1.1.1.1:53 > dnsd.log 2>&1 &
(cd www && exec python3 -m http.server 80 --bind 93.184.216.34) > http.log 2>&1 &
for i in $(seq 100); do nc -z 93.184.216.34 80 && break; sleep 0.2; done
python3 halfclose-server.py 93.184.216.34 9001 &
python3 accept-close.py 93.184.216.34 443 &

# vpn.test sits behind a link that silently drops packets over 1420 bytes on the way in, like a VPN
# tunnel whose "packet too big" messages get lost. Without offloads the server sends real 1500-byte packets.
ip netns add wan; ip link add m0 type veth peer name w0 netns wan
ip addr add 93.184.216.41/30 dev m0; ip link set m0 mtu 1420 up
ip -n wan addr add 93.184.216.42/30 dev w0; ip -n wan link set w0 up
ip netns exec wan ethtool -K w0 tso off gso off >/dev/null
openssl req -x509 -newkey rsa:4096 -nodes -keyout wan.key -out wan.pem -days 2 \
  -subj /CN=vpn.test -addext subjectAltName=DNS:vpn.test 2>/dev/null
ip netns exec wan openssl s_server -quiet -www -accept 443 -cert wan.pem -key wan.key > wan.log 2>&1 &

if [ "$PROXY_KIND" = wireproxy ]; then
  # WireGuard "VPN server" in this namespace (userspace wireguard-go), wireproxy as the client.
  umask 077; wg genkey > srv.key; wg genkey > cli.key
  mkdir -p /var/run/wireguard
  WG_PROCESS_FOREGROUND=1 LOG_LEVEL=error wireguard -f wgsrv > wgsrv.log 2>&1 &
  sleep 0.7
  wg set wgsrv private-key srv.key listen-port 51820 peer "$(wg pubkey < cli.key)" allowed-ips 10.77.0.2/32
  ip addr add 10.77.0.1/24 dev wgsrv; ip link set wgsrv up
  cat > wireproxy.conf <<CONF
[Interface]
PrivateKey = $(cat cli.key)
Address = 10.77.0.2/32
DNS = 1.1.1.1

[Peer]
PublicKey = $(wg pubkey < srv.key)
Endpoint = 127.0.0.1:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25

[Socks5]
BindAddress = 127.0.0.1:1080
CONF
  wireproxy -c wireproxy.conf > socks.log 2>&1 &
  export VMGATE_PROXY='socks5://127.0.0.1:1080'
elif [ "$PROXY_KIND" = microsocks ]; then
  microsocks -i 127.0.0.1 -p 1080 -u ci -P s3cret > socks.log 2>&1 &
  export VMGATE_PROXY='socks5://ci:s3cret@127.0.0.1:1080'
else
  cat > danted.conf <<CONF
logoutput: stderr
internal: 127.0.0.1 port = 1080
external: lo
external: m0
external.rotation: route
socksmethod: none
clientmethod: none
user.unprivileged: nobody
client pass { from: 0.0.0.0/0 to: 0.0.0.0/0 }
socks pass { from: 0.0.0.0/0 to: 0.0.0.0/0 }
CONF
  danted -f danted.conf > socks.log 2>&1 &
  export VMGATE_PROXY='socks5://127.0.0.1:1080'
fi
sleep 0.7

echo "== proxy: $PROXY_KIND =="
echo "-- self-test mode"
out=$($ROOT/build/vmgate -check github.com 2>&1); echo "$out" | sed 's/^/   /'
check "self-test passes with good settings" '[ "$(echo "$out" | grep -c "^ok")" = 3 ]'
if [ "$PROXY_KIND" = microsocks ]; then
  out=$(VMGATE_PROXY='socks5://ci:wrong@127.0.0.1:1080' $ROOT/build/vmgate -check github.com 2>&1)
  check "self-test reports a bad password" 'echo "$out" | grep -q "rejected the username or password"'
fi
out=$(VMGATE_PROXY='socks5://127.0.0.1:1' $ROOT/build/vmgate -check github.com 2>&1)
check "self-test reports an unreachable proxy" 'echo "$out" | grep -q "proxy unreachable"'

ip netns add guest
mkdir -p /etc/netns/guest; : > /etc/netns/guest/resolv.conf
$G ip link set lo up
python3 tapbridge.py tap0 guest > bridge.log 2>&1 &
BRIDGE=$!
for i in $(seq 20); do grep -q "bridge ready" bridge.log && break; sleep 0.2; done

echo "-- DHCP"
rm -f /tmp/lease.txt
$G udhcpc -i tap0 -n -q -t 5 -s "$PWD/udhcpc-script.sh" > dhcp.log 2>&1
cat /tmp/lease.txt 2>/dev/null | sed 's/^/   /'
check "DHCP lease inside the subnet"        'grep -q "ip=192.168.127.2 mask=24" /tmp/lease.txt'
check "DHCP names the gateway as router"    'grep -q "router=192.168.127.1" /tmp/lease.txt'
check "DHCP names the gateway as resolver"  'grep -q "dns=192.168.127.1" /tmp/lease.txt'

echo "-- DNS"
check "A record over UDP"   '[ "$($G dig +short +notcp example.test)" = 93.184.216.34 ]'
check "A record over TCP"   '[ "$($G dig +short +tcp example.test)" = 93.184.216.34 ]'
check "upstream saw the query arrive over TCP from the proxy" 'grep -q "query example.test. A from" dnsd.log'
check "AAAA answered locally with no records" '$G dig AAAA example.test | grep -q "status: NOERROR" && ! grep -q "AAAA" dnsd.log'
check "large answer is truncated over UDP"   '$G dig +notcp +ignore TXT big.test | grep -q "flags:.* tc"'
check "large answer is complete over TCP"    '[ "$($G dig +short TXT big.test | wc -l)" = 40 ]'
check "unknown name returns NXDOMAIN"        '$G dig nope.test | grep -q "status: NXDOMAIN"'

echo "-- TCP through the proxy"
check "HTTP GET by name" '[ "$($G curl -s --max-time 10 http://example.test/hello.txt)" = "hello through the proxy" ]'
t0=$(date +%s.%N)
sum=$($G curl -s --max-time 120 http://example.test/big.bin | sha256sum | cut -c1-16)
t1=$(date +%s.%N)
check "200 MiB download arrives intact" '[ "$sum" = "$(sha256sum www/big.bin | cut -c1-16)" ]'
python3 -c "print('   download rate: %.0f Mbit/s (Python relay in the test harness is the bottleneck)' % (200*8/($t1-$t0)))"
(nc -l 93.184.216.34 9000 > /tmp/up.bin) & sleep 0.3
$G nc -N 93.184.216.34 9000 < www/big.bin; sleep 0.5
check "200 MiB upload arrives intact" '[ "$(sha256sum /tmp/up.bin | cut -c1-16)" = "$(sha256sum www/big.bin | cut -c1-16)" ]'
check "half-close: reply still arrives after the guest stops sending" '[ "$($G python3 halfclose-client.py 93.184.216.34 9001)" = "got 300000 bytes after your FIN" ]'
check "a source port can be reused at once" '[ "$($G python3 reuse-port.py 93.184.216.34)" = "10 connections" ]'
# Dante sets up one connection at a time, so this takes 8 s or more with it.
pids=(); for i in $(seq 100); do ( $G curl -s --max-time 45 http://example.test/hello.txt | grep -q hello && echo y ) & pids+=($!); done > /tmp/par.txt; wait "${pids[@]}"
sleep 1; check "100 parallel requests all succeed" '[ "$(grep -c y /tmp/par.txt)" = 100 ]'
t0=$(date +%s.%N); $G curl -s --max-time 10 http://93.184.216.34:81/ >/dev/null; rc=$?; t1=$(date +%s.%N)
check "closed remote port fails fast (curl exit $rc)" '[ $rc = 7 ] && python3 -c "import sys; sys.exit(0 if ($t1-$t0) < 3 else 1)"'

echo "-- things that must not work"
$G curl -s --max-time 5 http://10.9.9.9/ >/dev/null; rc=$?
check "private address refused (curl exit $rc)" '[ $rc = 7 ]'
$G curl -s --max-time 5 http://private.test/ >/dev/null; rc=$?
check "name that resolves to a private address refused (curl exit $rc)" '[ $rc = 7 ]'
$G curl -s --max-time 5 http://192.168.127.1:80/ >/dev/null; rc=$?
check "gateway itself offers nothing but DNS (curl exit $rc)" '[ $rc = 7 ]'
$G curl -s --max-time 5 http://169.254.169.254/ >/dev/null; rc=$?
check "link-local metadata address refused (curl exit $rc)" '[ $rc = 7 ]'
check "blocked attempts are logged" 'grep -q "tcp BLOCKED 10.9.9.9:80" bridge.log'
$G dig @8.8.8.8 +notcp +tries=1 +time=2 example.test > /tmp/udp.txt 2>&1
check "UDP to the outside goes nowhere" '! grep -q "status: NOERROR" /tmp/udp.txt'
$G ping -c1 -W2 8.8.8.8 > /tmp/ping.txt 2>&1; echo "   ping 8.8.8.8 -> exit $? ($(grep -c "bytes from" /tmp/ping.txt) replies)"

if [ "$PROXY_KIND" != wireproxy ]; then  # its VPN server does not route to other namespaces
  echo "-- VPN that drops full-size packets"
  https_check() { CURL_CA_BUNDLE=$PWD/wan.pem python3 https-check.py "$@"; }
  # Proxy host's card at 1500: it invites segments of 1460 bytes, which do not fit the tunnel.
  ip route add 93.184.216.42/32 dev m0 advmss 1460
  out=$(https_check vpn.test); echo "   $out"
  check "runner self-test blames the packet size" 'echo "$out" | grep -q "^connected to vpn.test, but .* full-size packets"'
  # Card at 1420: same link, but now the server is asked for segments that fit.
  ip route del 93.184.216.42/32 dev m0
  out=$(https_check vpn.test)
  check "runner self-test passes once the proxy host's MTU fits" '[ -z "$out" ]'
  out=$(https_check missing.test); echo "   $out"
  check "other HTTPS failures do not blame the packet size" 'echo "$out" | grep -q "^missing.test: " && ! echo "$out" | grep -q full-size'
fi

echo "-- lifecycle"
GATE=$(pgrep -x vmgate)
kill -9 $BRIDGE; sleep 5
check "gateway exits when its parent dies" '! kill -0 $GATE 2>/dev/null'
echo "   $(grep "down:" bridge.log | tail -1)"

echo; echo "RESULT $PROXY_KIND: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
