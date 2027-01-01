//go:build darwin

// Command fakecarrier plays a cellular network without IPv4 for the iPhone
// server on a Mac: a utun interface with IPv6 only, a DNS64 resolver, and a
// NAT64 that reaches the real internet over the Mac's IPv4. It needs root.
//
// The first line on stdout is the name of the interface. Commands on stdin:
// "dns on|off" (the resolver answers at all), "arpa on|off" (it answers for
// ipv4only.arpa), "arpa none" (it says that there is no such name).
package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

const mtu = 1400

var (
	resolver = netip.MustParseAddr("2001:db8:64::1")
	prefix   = netip.MustParsePrefix("2001:db8:6464::/96")
	silent   = map[string]bool{} // IPv4 addresses that never answer

	dnsOn   atomic.Bool
	arpa    atomic.Value // "on", "off" or "none"
	started = time.Now()
)

func say(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "%8.3f %s\n", time.Since(started).Seconds(), fmt.Sprintf(format, args...))
}

func main() {
	dnsOn.Store(true)
	arpa.Store("on")
	for _, argument := range os.Args[1:] {
		if address, ok := strings.CutPrefix(argument, "silent="); ok {
			silent[address] = true
		} else {
			command(argument)
		}
	}
	fd, name, err := openUtun()
	if err != nil {
		log.Fatal(err)
	}
	link := channel.New(1024, mtu, "")
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol6},
	})
	if err := s.CreateNIC(1, link); err != nil {
		log.Fatal(err)
	}
	s.SetPromiscuousMode(1, true)
	s.SetSpoofing(1, true)
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv6EmptySubnet, NIC: 1}})
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcp.NewForwarder(s, 0, 1024, serveTCP).HandlePacket)
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udp.NewForwarder(s, serveUDP).HandlePacket)
	go func() {
		for {
			packet := link.ReadContext(context.Background())
			view := packet.ToView()
			unix.Write(fd, append([]byte{0, 0, 0, unix.AF_INET6}, view.AsSlice()...))
			packet.DecRef()
		}
	}()
	go func() {
		b := make([]byte, 4+65535)
		for {
			n, err := unix.Read(fd, b)
			if err != nil {
				log.Fatal(err)
			}
			if n < 4 || b[3] != unix.AF_INET6 {
				continue
			}
			packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), b[4:n]...))})
			link.InjectInbound(ipv6.ProtocolNumber, packet)
			packet.DecRef()
		}
	}()
	fmt.Println(name)
	say("interface %s", name)
	lines := bufio.NewScanner(os.Stdin)
	for lines.Scan() {
		command(lines.Text())
	}
	select {}
}

func command(line string) {
	what, value, _ := strings.Cut(strings.TrimSpace(line), " ")
	switch what {
	case "dns":
		dnsOn.Store(value == "on")
	case "arpa":
		arpa.Store(value)
	default:
		log.Fatalf("unknown command %q", line)
	}
	say("command %s", line)
}

func openUtun() (int, string, error) {
	const control, interfaceName = 2, 2 // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
	fd, err := unix.Socket(unix.AF_SYSTEM, unix.SOCK_DGRAM, control)
	if err != nil {
		return 0, "", err
	}
	info := &unix.CtlInfo{}
	copy(info.Name[:], "com.apple.net.utun_control")
	if err := unix.IoctlCtlInfo(fd, info); err != nil {
		return 0, "", err
	}
	if err := unix.Connect(fd, &unix.SockaddrCtl{ID: info.Id}); err != nil {
		return 0, "", err
	}
	name, err := unix.GetsockoptString(fd, control, interfaceName)
	return fd, name, err
}

// embedded returns the IPv4 address inside a NAT64 address.
func embedded(address tcpip.Address) (netip.Addr, bool) {
	a := netip.AddrFrom16(address.As16())
	b := a.As16()
	return netip.AddrFrom4([4]byte(b[12:])), prefix.Contains(a)
}

func serveTCP(r *tcp.ForwarderRequest) {
	id := r.ID()
	v4, ok := embedded(id.LocalAddress)
	say("tcp to %v port %d", netip.AddrFrom16(id.LocalAddress.As16()), id.LocalPort)
	if !ok {
		r.Complete(true)
		return
	}
	if silent[v4.String()] {
		r.Complete(false)
		return
	}
	out, err := net.DialTimeout("tcp4", netip.AddrPortFrom(v4, id.LocalPort).String(), 5*time.Second)
	if err != nil {
		r.Complete(true)
		return
	}
	queue := &waiter.Queue{}
	endpoint, failure := r.CreateEndpoint(queue)
	r.Complete(failure != nil)
	if failure != nil {
		out.Close()
		return
	}
	in := gonet.NewTCPConn(queue, endpoint)
	go func() {
		io.Copy(out, in)
		out.(*net.TCPConn).CloseWrite()
	}()
	io.Copy(in, out)
	in.Close()
	out.Close()
}

func serveUDP(r *udp.ForwarderRequest) bool {
	id := r.ID()
	queue := &waiter.Queue{}
	endpoint, err := r.CreateEndpoint(queue)
	if err != nil {
		return true
	}
	in := gonet.NewUDPConn(queue, endpoint)
	v4, ok := embedded(id.LocalAddress)
	go func() {
		defer in.Close()
		b := make([]byte, 2048)
		if netip.AddrFrom16(id.LocalAddress.As16()) == resolver && id.LocalPort == 53 {
			for {
				in.SetReadDeadline(time.Now().Add(10 * time.Second))
				n, err := in.Read(b)
				if err != nil {
					return
				}
				query := append([]byte(nil), b[:n]...)
				go func() {
					if reply := answer(query); reply != nil {
						in.Write(reply)
					}
				}()
			}
		}
		say("udp to %v port %d", netip.AddrFrom16(id.LocalAddress.As16()), id.LocalPort)
		if !ok || silent[v4.String()] {
			return
		}
		out, err := net.Dial("udp4", netip.AddrPortFrom(v4, id.LocalPort).String())
		if err != nil {
			return
		}
		defer out.Close()
		go func() {
			b := make([]byte, 2048)
			for {
				n, err := out.Read(b)
				if err != nil {
					return
				}
				in.Write(b[:n])
			}
		}()
		for {
			in.SetReadDeadline(time.Now().Add(10 * time.Second))
			n, err := in.Read(b)
			if err != nil {
				return
			}
			out.Write(b[:n])
		}
	}()
	return true
}

var upstream = &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, "udp4", "8.8.8.8:53")
}}

// answer plays a DNS64 that always makes up the IPv6 addresses. It returns nil
// for silence.
func answer(query []byte) []byte {
	name, kind, end := question(query)
	if end == 0 {
		return nil
	}
	isArpa := strings.EqualFold(name, "ipv4only.arpa")
	how := arpa.Load().(string)
	if !dnsOn.Load() || isArpa && how == "off" {
		say("dns %d %s: no answer", kind, name)
		return nil
	}
	reply := append([]byte(nil), query[:end]...)
	binary.BigEndian.PutUint16(reply[2:], 0x8180)
	copy(reply[4:], []byte{0, 1, 0, 0, 0, 0, 0, 0})
	if isArpa && how == "none" {
		reply[3] |= 3
		say("dns %d %s: no such name", kind, name)
		return reply
	}
	var found []netip.Addr
	if isArpa {
		found = []netip.Addr{netip.MustParseAddr("192.0.0.170"), netip.MustParseAddr("192.0.0.171")}
	} else if kind == 1 || kind == 28 {
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		found, _ = upstream.LookupNetIP(ctx, "ip4", name)
		cancel()
	}
	for _, address := range found {
		raw := address.Unmap().AsSlice()
		if kind == 28 {
			base := prefix.Addr().As16()
			raw = append(base[:12:12], raw...)
		} else if kind != 1 {
			continue
		}
		reply = append(reply, 0xc0, 12, 0, byte(kind), 0, 1, 0, 0, 0, 60, 0, byte(len(raw)))
		reply = append(reply, raw...)
		reply[7]++
	}
	say("dns %d %s: %d answers", kind, name, reply[7])
	return reply
}

// question returns the name and type that a DNS query asks for, and where the
// question ends.
func question(query []byte) (name string, kind uint16, end int) {
	if len(query) < 17 {
		return "", 0, 0
	}
	var labels []string
	at := 12
	for at < len(query) && query[at] != 0 {
		next := at + 1 + int(query[at])
		if next >= len(query) {
			return "", 0, 0
		}
		labels = append(labels, string(query[at+1:next]))
		at = next
	}
	if at+5 > len(query) {
		return "", 0, 0
	}
	return strings.Join(labels, "."), binary.BigEndian.Uint16(query[at+1:]), at + 5
}
