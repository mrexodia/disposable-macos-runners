// vmgate is a userspace network gateway for one virtual machine.
//
// The VM's network card is a connected Unix datagram socket that carries raw
// Ethernet frames, one per datagram (Tart: `tart run --net-fd=N`). vmgate holds
// the other end of that socket and is the only network the VM can see:
//
//   - DHCP: hands the VM an address, itself as router and itself as resolver.
//   - DNS:  answers on the gateway address and forwards each query over TCP,
//     through the SOCKS5 proxy, to one upstream resolver.
//   - TCP:  every connection the VM opens is re-dialled through the SOCKS5
//     proxy. Private and special-purpose destinations are refused.
//   - Everything else (UDP, IPv6, ICMP to the outside) goes nowhere.
//
// Nothing inside the VM can change this, because none of it runs in the VM.
package main

import (
	"context"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/services/dhcp"
	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"github.com/miekg/dns"
	"github.com/sirupsen/logrus"
	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

const nicID = 1

// ---------------------------------------------------------------------------
// SOCKS5 client (RFC 1928 CONNECT, RFC 1929 username/password).
// Hand-rolled so the result is a *net.TCPConn and half-close keeps working.
// ---------------------------------------------------------------------------

type socksDialer struct {
	addr      string // host:port of the proxy
	user      string
	pass      string
	hasAuth   bool
	timeout   time.Duration
	netDialer net.Dialer
}

func newSocksDialer(raw string, timeout time.Duration) (*socksDialer, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return nil, fmt.Errorf("proxy URL: %w", err)
	}
	if u.Scheme != "socks5" && u.Scheme != "socks5h" {
		return nil, fmt.Errorf("proxy URL must start with socks5://, got %q", u.Scheme)
	}
	if u.Port() == "" {
		return nil, errors.New("proxy URL needs an explicit port")
	}
	d := &socksDialer{addr: u.Host, timeout: timeout}
	if u.User != nil {
		d.user = u.User.Username()
		d.pass, _ = u.User.Password()
		d.hasAuth = true
		if len(d.user) > 255 || len(d.pass) > 255 {
			return nil, errors.New("proxy username and password are limited to 255 bytes each")
		}
	}
	d.netDialer = net.Dialer{Timeout: timeout, KeepAlive: 30 * time.Second}
	return d, nil
}

// dial opens a TCP connection to dst through the proxy.
func (d *socksDialer) dial(ctx context.Context, dst netip.AddrPort) (*net.TCPConn, error) {
	ctx, cancel := context.WithTimeout(ctx, d.timeout)
	defer cancel()
	raw, err := d.netDialer.DialContext(ctx, "tcp", d.addr)
	if err != nil {
		return nil, fmt.Errorf("proxy unreachable: %w", err)
	}
	c := raw.(*net.TCPConn)
	if dl, ok := ctx.Deadline(); ok {
		_ = c.SetDeadline(dl)
	}
	if err := d.handshake(c, dst); err != nil {
		c.Close()
		return nil, err
	}
	_ = c.SetDeadline(time.Time{})
	return c, nil
}

func (d *socksDialer) handshake(c net.Conn, dst netip.AddrPort) error {
	methods := []byte{0x00}
	if d.hasAuth {
		methods = []byte{0x00, 0x02}
	}
	if _, err := c.Write(append([]byte{0x05, byte(len(methods))}, methods...)); err != nil {
		return err
	}
	var sel [2]byte
	if _, err := io.ReadFull(c, sel[:]); err != nil {
		return fmt.Errorf("proxy greeting: %w", err)
	}
	if sel[0] != 0x05 {
		return fmt.Errorf("proxy is not SOCKS5 (version byte %#x)", sel[0])
	}
	switch sel[1] {
	case 0x00:
	case 0x02:
		if !d.hasAuth {
			return errors.New("proxy demands a username and password")
		}
		req := []byte{0x01, byte(len(d.user))}
		req = append(req, d.user...)
		req = append(req, byte(len(d.pass)))
		req = append(req, d.pass...)
		if _, err := c.Write(req); err != nil {
			return err
		}
		var st [2]byte
		if _, err := io.ReadFull(c, st[:]); err != nil {
			return fmt.Errorf("proxy auth: %w", err)
		}
		if st[1] != 0x00 {
			return errors.New("proxy rejected the username or password")
		}
	default:
		return fmt.Errorf("proxy offered no usable auth method (%#x)", sel[1])
	}

	a4 := dst.Addr().As4()
	req := []byte{0x05, 0x01, 0x00, 0x01, a4[0], a4[1], a4[2], a4[3], 0, 0}
	binary.BigEndian.PutUint16(req[8:], dst.Port())
	if _, err := c.Write(req); err != nil {
		return err
	}
	var hdr [4]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return fmt.Errorf("proxy reply: %w", err)
	}
	if hdr[1] != 0x00 {
		return fmt.Errorf("proxy refused %s: %s", dst, socksReply(hdr[1]))
	}
	var skip int
	switch hdr[3] {
	case 0x01:
		skip = 4 + 2
	case 0x04:
		skip = 16 + 2
	case 0x03:
		var l [1]byte
		if _, err := io.ReadFull(c, l[:]); err != nil {
			return err
		}
		skip = int(l[0]) + 2
	default:
		return fmt.Errorf("proxy reply has unknown address type %#x", hdr[3])
	}
	_, err := io.CopyN(io.Discard, c, int64(skip))
	return err
}

func socksReply(code byte) string {
	names := map[byte]string{
		1: "general failure", 2: "not allowed by ruleset", 3: "network unreachable",
		4: "host unreachable", 5: "connection refused", 6: "TTL expired",
		7: "command not supported", 8: "address type not supported",
	}
	if s, ok := names[code]; ok {
		return s
	}
	return "code " + strconv.Itoa(int(code))
}

// ---------------------------------------------------------------------------
// Destination policy
// ---------------------------------------------------------------------------

var specialPurpose = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("10.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("169.254.0.0/16"),
	netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.168.0.0/16"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("224.0.0.0/4"),
	netip.MustParsePrefix("240.0.0.0/4"),
}

type gateway struct {
	dial         func(ctx context.Context, dst netip.AddrPort) (*net.TCPConn, error)
	upstreamDNS  netip.AddrPort
	subnet       netip.Prefix
	allowPrivate bool
	slots        chan struct{}
	logConns     bool

	connsOK      atomic.Int64
	connsBlocked atomic.Int64
	connsFailed  atomic.Int64
}

func (g *gateway) allowed(a netip.Addr) bool {
	if !a.Is4() || g.subnet.Contains(a) {
		return false
	}
	if g.allowPrivate {
		return !a.IsUnspecified() && !a.IsMulticast()
	}
	for _, p := range specialPurpose {
		if p.Contains(a) {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// TCP: every guest connection is re-dialled through the proxy
// ---------------------------------------------------------------------------

func (g *gateway) handleTCP(r *tcp.ForwarderRequest) {
	id := r.ID()
	ip, _ := netip.AddrFromSlice(id.LocalAddress.AsSlice())
	dst := netip.AddrPortFrom(ip.Unmap(), id.LocalPort)

	if !g.allowed(dst.Addr()) {
		g.connsBlocked.Add(1)
		log.Printf("tcp BLOCKED %s (private or special-purpose destination)", dst)
		r.Complete(true)
		return
	}
	select {
	case g.slots <- struct{}{}:
	default:
		g.connsFailed.Add(1)
		log.Printf("tcp REFUSED %s (connection limit reached)", dst)
		r.Complete(true)
		return
	}
	release := func() { <-g.slots }

	out, err := g.dial(context.Background(), dst)
	if err != nil {
		g.connsFailed.Add(1)
		log.Printf("tcp FAILED %s: %v", dst, err)
		r.Complete(true)
		release()
		return
	}
	var wq waiter.Queue
	ep, tcpErr := r.CreateEndpoint(&wq)
	r.Complete(false)
	if tcpErr != nil {
		out.Close()
		release()
		return
	}
	g.connsOK.Add(1)
	in := gonet.NewTCPConn(&wq, ep)
	start := time.Now()
	up, down := relay(in, out)
	release()
	if g.logConns {
		log.Printf("tcp %s up=%d down=%d dur=%s", dst, up, down, time.Since(start).Round(time.Millisecond))
	}
}

type halfCloser interface {
	net.Conn
	CloseWrite() error
}

// relay copies both directions and propagates half-close, so a peer that
// finishes sending still receives the rest of the answer.
func relay(guest, remote halfCloser) (up, down int64) {
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		up, _ = io.Copy(remote, guest)
		_ = remote.CloseWrite()
	}()
	go func() {
		defer wg.Done()
		down, _ = io.Copy(guest, remote)
		_ = guest.CloseWrite()
	}()
	wg.Wait()
	guest.Close()
	remote.Close()
	return up, down
}

// ---------------------------------------------------------------------------
// DNS: answered on the gateway address, forwarded over TCP through the proxy
// ---------------------------------------------------------------------------

func (g *gateway) serveDNS(w dns.ResponseWriter, req *dns.Msg) {
	fail := func(rcode int) {
		m := new(dns.Msg)
		m.SetRcode(req, rcode)
		_ = w.WriteMsg(m)
	}
	if len(req.Question) != 1 {
		fail(dns.RcodeFormatError)
		return
	}
	q := req.Question[0]
	// The VM has no IPv6 route. Answer AAAA with "no such record" locally so
	// clients do not wait on a second proxied lookup for every name.
	if q.Qtype == dns.TypeAAAA {
		fail(dns.RcodeSuccess)
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	c, err := g.dial(ctx, g.upstreamDNS)
	if err != nil {
		log.Printf("dns FAILED %s %s: %v", q.Name, dns.TypeToString[q.Qtype], err)
		fail(dns.RcodeServerFailure)
		return
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	dc := &dns.Conn{Conn: c}
	if err := dc.WriteMsg(req); err != nil {
		fail(dns.RcodeServerFailure)
		return
	}
	resp, err := dc.ReadMsg()
	if err != nil {
		log.Printf("dns FAILED %s %s: %v", q.Name, dns.TypeToString[q.Qtype], err)
		fail(dns.RcodeServerFailure)
		return
	}
	if _, overUDP := w.RemoteAddr().(*net.UDPAddr); overUDP {
		size := dns.MinMsgSize
		if o := req.IsEdns0(); o != nil && int(o.UDPSize()) > size {
			size = int(o.UDPSize())
		}
		resp.Truncate(size)
	}
	if g.logConns {
		log.Printf("dns %s %s -> %s (%d answers)", q.Name, dns.TypeToString[q.Qtype], dns.RcodeToString[resp.Rcode], len(resp.Answer))
	}
	_ = w.WriteMsg(resp)
}

// ---------------------------------------------------------------------------
// Stack assembly
// ---------------------------------------------------------------------------

type config struct {
	subnet     netip.Prefix
	gatewayIP  netip.Addr
	gatewayMAC string
	mtu        int
	debug      bool
}

func buildStack(cfg config, g *gateway) (*tap.Switch, error) {
	pool, err := tap.NewIPPool(cfg.subnet.String())
	if err != nil {
		return nil, err
	}
	if err := pool.Reserve(cfg.gatewayIP.String(), cfg.gatewayMAC); err != nil {
		return nil, err
	}
	link, err := tap.NewLinkEndpoint(cfg.debug, uint32(cfg.mtu), cfg.gatewayMAC, cfg.gatewayIP.String(), nil)
	if err != nil {
		return nil, err
	}
	sw := tap.NewSwitch(cfg.debug)
	link.Connect(sw)
	sw.Connect(link)

	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
	})
	sack := tcpip.TCPSACKEnabled(true)
	_ = s.SetTransportProtocolOption(tcp.ProtocolNumber, &sack)
	moderate := tcpip.TCPModerateReceiveBufferOption(true)
	_ = s.SetTransportProtocolOption(tcp.ProtocolNumber, &moderate)
	// A forwarder ignores a new connection whose addresses and ports are still
	// in TIME-WAIT, so a VM that reuses a port would hang for up to a minute.
	// The state guards against stray packets, and a local socket has none.
	timeWait := tcpip.TCPTimeWaitTimeoutOption(0)
	if e := s.SetTransportProtocolOption(tcp.ProtocolNumber, &timeWait); e != nil {
		return nil, errors.New(e.String())
	}

	if e := s.CreateNIC(nicID, link); e != nil {
		return nil, errors.New(e.String())
	}
	gw := tcpip.AddrFrom4(cfg.gatewayIP.As4())
	if e := s.AddProtocolAddress(nicID, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: gw.WithPrefix(),
	}, stack.AddressProperties{}); e != nil {
		return nil, errors.New(e.String())
	}
	// Accept packets addressed to any destination, and answer as that
	// destination: this is what lets the forwarder terminate guest TCP.
	s.SetSpoofing(nicID, true)
	s.SetPromiscuousMode(nicID, true)

	sub, err := tcpip.NewSubnet(
		tcpip.AddrFrom4(cfg.subnet.Masked().Addr().As4()),
		tcpip.MaskFromBytes(net.CIDRMask(cfg.subnet.Bits(), 32)),
	)
	if err != nil {
		return nil, err
	}
	s.SetRouteTable([]tcpip.Route{{Destination: sub, NIC: nicID}})

	// TCP to anywhere: through the proxy. No UDP or ICMP forwarder is
	// installed, so those packets end at the gateway.
	fwd := tcp.NewForwarder(s, 0, 256, g.handleTCP)
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, fwd.HandlePacket)

	// DHCP.
	dhcpServer, err := dhcp.New(&types.Configuration{
		Debug:             cfg.debug,
		MTU:               cfg.mtu,
		Subnet:            cfg.subnet.String(),
		GatewayIP:         cfg.gatewayIP.String(),
		GatewayMacAddress: cfg.gatewayMAC,
	}, s, pool)
	if err != nil {
		return nil, fmt.Errorf("dhcp: %w", err)
	}
	go func() { log.Printf("dhcp server stopped: %v", dhcpServer.Serve()) }()

	// DNS on the gateway address, UDP and TCP.
	bind := tcpip.FullAddress{NIC: nicID, Addr: gw, Port: 53}
	udpConn, err := gonet.DialUDP(s, &bind, nil, ipv4.ProtocolNumber)
	if err != nil {
		return nil, fmt.Errorf("dns udp: %w", err)
	}
	tcpLn, err := gonet.ListenTCP(s, bind, ipv4.ProtocolNumber)
	if err != nil {
		return nil, fmt.Errorf("dns tcp: %w", err)
	}
	h := dns.HandlerFunc(g.serveDNS)
	go func() {
		log.Printf("dns udp stopped: %v", (&dns.Server{PacketConn: udpConn, Handler: h}).ActivateAndServe())
	}()
	go func() {
		log.Printf("dns tcp stopped: %v", (&dns.Server{Listener: tcpLn, Handler: h}).ActivateAndServe())
	}()

	return sw, nil
}

// ---------------------------------------------------------------------------
// VM socket
// ---------------------------------------------------------------------------

type vmAddr struct{}

func (vmAddr) Network() string { return "unixgram" }
func (vmAddr) String() string  { return "vm-nic" }

// vmConn gives the socketpair end stable, non-nil addresses for logging.
type vmConn struct{ net.Conn }

func (vmConn) LocalAddr() net.Addr  { return vmAddr{} }
func (vmConn) RemoteAddr() net.Addr { return vmAddr{} }

func openVMSocket(fd int) (net.Conn, error) {
	typ, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_TYPE)
	if err != nil {
		return nil, fmt.Errorf("fd %d is not a socket: %w", fd, err)
	}
	if typ != unix.SOCK_DGRAM {
		return nil, fmt.Errorf("fd %d must be a datagram socket", fd)
	}
	// Same sizing Tart's own Softnet integration uses: Apple asks for a
	// receive buffer of at least twice, ideally four times, the send buffer.
	if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_SNDBUF, 1<<20); err != nil {
		log.Printf("warning: SO_SNDBUF: %v", err)
	}
	if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF, 4<<20); err != nil {
		log.Printf("warning: SO_RCVBUF: %v", err)
	}
	f := os.NewFile(uintptr(fd), "vm-nic")
	defer f.Close()
	c, err := net.FileConn(f)
	if err != nil {
		return nil, err
	}
	return vmConn{c}, nil
}

// ---------------------------------------------------------------------------
// Self-test: proves the proxy path works before any VM is involved
// ---------------------------------------------------------------------------

func selfCheck(g *gateway, name string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	c, err := g.dial(ctx, g.upstreamDNS)
	if err != nil {
		return fmt.Errorf("step 1, resolver %s through proxy: %w", g.upstreamDNS, err)
	}
	fmt.Printf("ok   1/3 reached resolver %s through the proxy\n", g.upstreamDNS)
	q := new(dns.Msg)
	q.SetQuestion(dns.Fqdn(name), dns.TypeA)
	dc := &dns.Conn{Conn: c}
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	if err := dc.WriteMsg(q); err != nil {
		return fmt.Errorf("step 2, DNS query: %w", err)
	}
	resp, err := dc.ReadMsg()
	c.Close()
	if err != nil {
		return fmt.Errorf("step 2, DNS answer: %w", err)
	}
	var target netip.Addr
	for _, rr := range resp.Answer {
		if a, ok := rr.(*dns.A); ok {
			target, _ = netip.AddrFromSlice(a.A.To4())
			break
		}
	}
	if !target.IsValid() {
		return fmt.Errorf("step 2, no A record for %s (rcode %s)", name, dns.RcodeToString[resp.Rcode])
	}
	fmt.Printf("ok   2/3 resolved %s to %s through the proxy\n", name, target)

	c2, err := g.dial(ctx, netip.AddrPortFrom(target, 443))
	if err != nil {
		return fmt.Errorf("step 3, TCP to %s:443: %w", target, err)
	}
	c2.Close()
	fmt.Printf("ok   3/3 opened TCP to %s:443 through the proxy\n", target)
	return nil
}

// ---------------------------------------------------------------------------

func main() {
	var (
		vmFD         = flag.Int("vm-fd", -1, "inherited file descriptor: connected Unix datagram socket carrying the VM's Ethernet frames")
		proxyURL     = flag.String("proxy", "", "SOCKS5 proxy, socks5://[user:pass@]host:port (or set VMGATE_PROXY, which keeps credentials out of the process list)")
		upstream     = flag.String("dns", "1.1.1.1:53", "resolver reached over TCP through the proxy, as ip:port")
		subnetStr    = flag.String("subnet", "192.168.127.0/24", "private subnet shown to the VM")
		gwStr        = flag.String("gateway-ip", "192.168.127.1", "gateway (and DNS) address shown to the VM")
		gwMAC        = flag.String("gateway-mac", "5a:94:ef:e4:0c:dd", "gateway MAC address")
		mtu          = flag.Int("mtu", 1500, "MTU")
		maxConns     = flag.Int("max-conns", 1024, "maximum concurrent proxied TCP connections")
		timeout      = flag.Duration("connect-timeout", 20*time.Second, "timeout for proxy connect and handshake")
		allowPrivate = flag.Bool("allow-private", false, "allow private and special-purpose destinations (off: they are refused)")
		quiet        = flag.Bool("quiet", false, "do not log one line per connection and DNS query")
		debug        = flag.Bool("debug", false, "dump every Ethernet frame (very verbose)")
		check        = flag.String("check", "", "self-test: resolve this name and connect to it on port 443 through the proxy, then exit")
	)
	flag.Parse()
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	log.SetPrefix("vmgate ")
	logrus.SetLevel(logrus.WarnLevel)
	if *debug {
		logrus.SetLevel(logrus.DebugLevel)
	}

	if *proxyURL == "" {
		*proxyURL = os.Getenv("VMGATE_PROXY")
	}
	if *proxyURL == "" {
		log.Fatal("no proxy: pass -proxy or set VMGATE_PROXY")
	}
	d, err := newSocksDialer(*proxyURL, *timeout)
	if err != nil {
		log.Fatal(err)
	}
	up, err := netip.ParseAddrPort(*upstream)
	if err != nil || !up.Addr().Is4() {
		log.Fatalf("-dns must be an IPv4 ip:port, got %q", *upstream)
	}
	subnet, err := netip.ParsePrefix(*subnetStr)
	if err != nil {
		log.Fatalf("-subnet: %v", err)
	}
	gwIP, err := netip.ParseAddr(*gwStr)
	if err != nil || !subnet.Contains(gwIP) {
		log.Fatalf("-gateway-ip must be inside -subnet")
	}

	g := &gateway{
		dial:         d.dial,
		upstreamDNS:  up,
		subnet:       subnet,
		allowPrivate: *allowPrivate,
		slots:        make(chan struct{}, *maxConns),
		logConns:     !*quiet,
	}

	if *check != "" {
		if err := selfCheck(g, *check); err != nil {
			fmt.Println("FAIL", err)
			os.Exit(1)
		}
		return
	}

	if *vmFD < 0 {
		log.Fatal("-vm-fd is required")
	}
	conn, err := openVMSocket(*vmFD)
	if err != nil {
		log.Fatal(err)
	}
	sw, err := buildStack(config{subnet: subnet, gatewayIP: gwIP, gatewayMAC: *gwMAC, mtu: *mtu, debug: *debug}, g)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("up: subnet=%s gateway=%s dns-upstream=%s proxy=%s private-destinations=%v",
		subnet, gwIP, up, d.addr, map[bool]string{true: "allowed", false: "refused"}[*allowPrivate])

	// A datagram socket never reports end-of-file, so the VM going away is
	// not visible here. Exit on a signal, or when the parent process is gone.
	parent := os.Getppid()
	done := make(chan os.Signal, 1)
	signal.Notify(done, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		for range time.Tick(2 * time.Second) {
			if os.Getppid() != parent {
				log.Print("parent process is gone, exiting")
				done <- syscall.SIGTERM
				return
			}
		}
	}()
	go func() {
		err := sw.Accept(context.Background(), conn, types.VfkitProtocol)
		log.Printf("VM socket closed: %v", err)
		done <- syscall.SIGTERM
	}()

	<-done
	log.Printf("down: connections ok=%d failed=%d blocked=%d", g.connsOK.Load(), g.connsFailed.Load(), g.connsBlocked.Load())
}
