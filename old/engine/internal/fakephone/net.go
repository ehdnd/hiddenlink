package fakephone

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"syscall"
	"time"
)

// Net is an in-memory network for one kind of peer: whatever listens on a TCP
// address. It satisfies the dialer interface of the code under test and works
// with a fake clock.
type Net struct {
	mu    sync.Mutex
	hosts map[netip.AddrPort]func(net.Conn)
	dials map[netip.AddrPort]int
}

// Listen makes serve handle connections to addr. A nil serve plays a host
// without a listener on that port.
func (n *Net) Listen(addr string, serve func(net.Conn)) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.hosts == nil {
		n.hosts = map[netip.AddrPort]func(net.Conn){}
	}
	n.hosts[netip.MustParseAddrPort(addr)] = serve
}

// Remove takes the host off the network; it no longer answers at all.
func (n *Net) Remove(addr string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	delete(n.hosts, netip.MustParseAddrPort(addr))
}

// Dials returns how often each address was dialed since the last call.
func (n *Net) Dials() map[netip.AddrPort]int {
	n.mu.Lock()
	defer n.mu.Unlock()
	d := n.dials
	n.dials = nil
	return d
}

func (n *Net) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	addr, err := netip.ParseAddrPort(address)
	if err != nil {
		return nil, err
	}
	n.mu.Lock()
	if n.dials == nil {
		n.dials = map[netip.AddrPort]int{}
	}
	n.dials[addr]++
	serve, present := n.hosts[addr]
	n.mu.Unlock()
	if !present {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if serve == nil {
		return nil, syscall.ECONNREFUSED
	}
	near, far := net.Pipe()
	go serve(far)
	return near, nil
}

// Answer builds the response of a resolver: one A record for whatever was asked.
func Answer(query []byte) []byte {
	end := 12
	for query[end] != 0 {
		end += 1 + int(query[end])
	}
	end += 5
	r := append([]byte{}, query[:end]...)
	r[2], r[3] = 0x81, 0x80
	copy(r[4:12], []byte{0, 1, 0, 1, 0, 0, 0, 0})
	return append(r, 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1)
}

// ServeDNS answers length-prefixed queries on a TCP connection.
func ServeDNS(conn net.Conn) {
	defer conn.Close()
	for {
		size := make([]byte, 2)
		if _, err := io.ReadFull(conn, size); err != nil {
			return
		}
		query := make([]byte, binary.BigEndian.Uint16(size))
		if _, err := io.ReadFull(conn, query); err != nil {
			return
		}
		answer := Answer(query)
		if _, err := conn.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(answer))), answer...)); err != nil {
			return
		}
	}
}

// DialDNS is a Dial for phones whose internet consists of resolvers only.
func DialDNS(netip.AddrPort) (net.Conn, error) {
	near, far := net.Pipe()
	go ServeDNS(far)
	return near, nil
}

// ListenInternet opens a UDP socket to an internet where every address has a
// resolver on port 53 and echoes what arrives on the other ports.
func ListenInternet() (net.PacketConn, error) {
	return newPacketConn(func(payload []byte, port int) []byte {
		if port == 53 {
			return Answer(payload)
		}
		return bytes.Clone(payload)
	}), nil
}

// ListenNothing opens a socket to an internet that swallows all datagrams.
func ListenNothing() (net.PacketConn, error) { return newPacketConn(nil), nil }

type packetConn struct {
	answer func(payload []byte, port int) []byte
	in     chan datagram
	closed chan struct{}
	once   sync.Once
}

type datagram struct {
	payload []byte
	from    net.Addr
}

func newPacketConn(answer func([]byte, int) []byte) *packetConn {
	return &packetConn{answer: answer, in: make(chan datagram, 64), closed: make(chan struct{})}
}

func (c *packetConn) WriteTo(b []byte, to net.Addr) (int, error) {
	if c.answer != nil {
		select {
		case c.in <- datagram{c.answer(b, to.(*net.UDPAddr).Port), to}:
		default: // like a full socket buffer
		}
	}
	return len(b), nil
}

func (c *packetConn) ReadFrom(b []byte) (int, net.Addr, error) {
	select {
	case d := <-c.in:
		return copy(b, d.payload), d.from, nil
	case <-c.closed:
		return 0, nil, net.ErrClosed
	}
}

func (c *packetConn) Close() error {
	c.once.Do(func() { close(c.closed) })
	return nil
}

func (c *packetConn) LocalAddr() net.Addr              { return &net.UDPAddr{} }
func (c *packetConn) SetDeadline(time.Time) error      { return errors.ErrUnsupported }
func (c *packetConn) SetReadDeadline(time.Time) error  { return errors.ErrUnsupported }
func (c *packetConn) SetWriteDeadline(time.Time) error { return errors.ErrUnsupported }
