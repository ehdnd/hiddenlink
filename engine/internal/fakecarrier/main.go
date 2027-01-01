//go:build darwin

// Command fakecarrier plays a mobile carrier without IPv4 for tests of the
// iPhone server on a Mac: an interface with IPv6 only, and behind it a DNS64, a
// NAT64 and a small internet. It needs root.
//
// It prints the name of the interface and then reads orders until its input
// ends. After "silent" the resolver leaves the question for ipv4only.arpa
// unanswered, from which a phone learns the prefix of the NAT64 (RFC 7050), and
// after "talking" it answers again. After "unusual" the NAT64 no longer knows the
// well-known prefix.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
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
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"

	"hiddenlink/engine/internal/fakephone"
)

const mtu = 1400

var (
	resolver = netip.MustParseAddr("2001:db8:64::1")
	// The NAT64 has a prefix of its own, which the resolver tells, and the
	// well-known one (RFC 6052).
	own       = netip.MustParsePrefix("2001:db8:6464::/96")
	wellKnown = netip.MustParsePrefix("64:ff9b::/96")
	// This address refuses all connections. All others echo, or answer DNS
	// queries on port 53.
	refusing            = netip.MustParseAddr("203.0.113.1")
	isSilent, isUnusual atomic.Bool
)

func main() {
	fd, name, err := openInterface()
	if err != nil {
		log.Fatal(err)
	}
	link := channel.New(1024, mtu, "")
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if err := s.CreateNIC(1, link); err != nil {
		log.Fatal(err)
	}
	s.SetPromiscuousMode(1, true)
	s.SetSpoofing(1, true)
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv6EmptySubnet, NIC: 1}})
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcp.NewForwarder(s, 0, 1024, serveTCP).HandlePacket)
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udp.NewForwarder(s, serveUDP).HandlePacket)
	go send(link, fd)
	go receive(fd, link)
	fmt.Println(name)

	for orders := bufio.NewScanner(os.Stdin); orders.Scan(); {
		log.Print("order ", orders.Text())
		switch orders.Text() {
		case "silent", "talking":
			isSilent.Store(orders.Text() == "silent")
		case "unusual":
			isUnusual.Store(true)
		}
	}
}

func openInterface() (fd int, name string, err error) {
	const control, nameOption = 2, 2 // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
	fd, err = unix.Socket(unix.AF_SYSTEM, unix.SOCK_DGRAM, control)
	if err != nil {
		return 0, "", err
	}
	var info unix.CtlInfo
	copy(info.Name[:], "com.apple.net.utun_control")
	if err = unix.IoctlCtlInfo(fd, &info); err != nil {
		return 0, "", err
	}
	if err = unix.Connect(fd, &unix.SockaddrCtl{ID: info.Id}); err != nil {
		return 0, "", err
	}
	name, err = unix.GetsockoptString(fd, control, nameOption)
	return fd, name, err
}

// On a utun, four bytes with the address family precede every packet.

func send(link *channel.Endpoint, fd int) {
	for {
		packet := link.ReadContext(context.Background())
		unix.Write(fd, append([]byte{0, 0, 0, unix.AF_INET6}, packet.ToView().AsSlice()...))
		packet.DecRef()
	}
}

func receive(fd int, link *channel.Endpoint) {
	b := make([]byte, 65536)
	for {
		n, err := unix.Read(fd, b)
		if err != nil {
			log.Fatal(err)
		}
		if n <= 4 || b[3] != unix.AF_INET6 {
			continue
		}
		packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(bytes.Clone(b[4:n]))})
		link.InjectInbound(ipv6.ProtocolNumber, packet)
		packet.DecRef()
	}
}

// original undoes what the phone did to an IPv4 address.
func original(address tcpip.Address) (v4 netip.Addr, ok bool) {
	v6 := netip.AddrFrom16(address.As16())
	return netip.AddrFrom4([4]byte(v6.AsSlice()[12:])), own.Contains(v6) || wellKnown.Contains(v6) && !isUnusual.Load()
}

func serveTCP(r *tcp.ForwarderRequest) {
	target, port := r.ID().LocalAddress, r.ID().LocalPort
	log.Printf("tcp [%v]:%d", target, port)
	if v4, ok := original(target); !ok || v4 == refusing {
		r.Complete(ok) // packets to nowhere vanish
		return
	}
	var queue waiter.Queue
	endpoint, err := r.CreateEndpoint(&queue)
	r.Complete(err != nil)
	if err != nil {
		return
	}
	conn := gonet.NewTCPConn(&queue, endpoint)
	if port == 53 {
		fakephone.ServeDNS(conn)
		return
	}
	io.Copy(conn, conn)
	conn.Close()
}

func serveUDP(r *udp.ForwarderRequest) bool {
	target, port := r.ID().LocalAddress, r.ID().LocalPort
	isResolver := target == tcpip.AddrFrom16(resolver.As16())
	if !isResolver {
		log.Printf("udp [%v]:%d", target, port)
	}
	answer := bytes.Clone
	if _, ok := original(target); !ok && (!isResolver || port != 53) {
		return true // packets to nowhere vanish
	} else if isResolver {
		answer = lookUp
	} else if port == 53 {
		answer = fakephone.Answer
	}
	var queue waiter.Queue
	endpoint, err := r.CreateEndpoint(&queue)
	if err != nil {
		return true
	}
	go func() {
		conn := gonet.NewUDPConn(&queue, endpoint)
		defer conn.Close()
		b := make([]byte, 2048)
		for {
			conn.SetReadDeadline(time.Now().Add(time.Minute))
			n, err := conn.Read(b)
			if err != nil {
				return
			}
			if reply := answer(b[:n]); reply != nil {
				conn.Write(reply)
			}
		}
	}()
	return true
}

// lookUp plays the DNS64: no name has IPv6 addresses of its own.
func lookUp(query []byte) []byte {
	const aaaa = 28
	reply := fakephone.Answer(query)
	record := len(reply) - 16 // where the only record begins
	addresses, lifetime := [][]byte{reply[record+12:]}, byte(60)
	if binary.BigEndian.Uint16(reply[record-4:]) != aaaa {
		addresses = nil
	} else if bytes.Contains(bytes.ToLower(query), []byte("\x08ipv4only\x04arpa\x00")) {
		log.Print("question for the prefix")
		if isSilent.Load() {
			return nil
		}
		// The phone asks again soon.
		addresses, lifetime = [][]byte{{192, 0, 0, 170}, {192, 0, 0, 171}}, 1
	}
	reply = reply[:record:record]
	reply[7] = byte(len(addresses))
	prefix := own.Addr().As16()
	for _, v4 := range addresses {
		reply = append(reply, 0xc0, 12, 0, aaaa, 0, 1, 0, 0, 0, lifetime, 0, 16)
		reply = append(append(reply, prefix[:12]...), v4...)
	}
	return reply
}
