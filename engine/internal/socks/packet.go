package socks

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// UDPMode is the way datagrams travel to a server.
type UDPMode string

const (
	UDPUnknown   UDPMode = "" // not probed yet
	UDPNone      UDPMode = "none"
	UDPOverTCP   UDPMode = "uot"
	UDPAssociate UDPMode = "assoc"
)

// PacketConn is one UDP socket on the far side of the server.
type PacketConn interface {
	// Send must not be called concurrently.
	Send(payload []byte, to netip.AddrPort) error
	// Receive returns the next datagram. The payload is valid until the next call.
	Receive() (payload []byte, from netip.AddrPort, err error)
	// Pause returns how long the system is still going to wait before it sends
	// unanswered datagrams again, or 0 if it is not waiting for the server.
	Pause() time.Duration
	Close() error
}

// OpenPacketConn opens a UDP socket on the far side. The first destination is
// only a hint for the server; datagrams may go anywhere.
func (s *Server) OpenPacketConn(ctx context.Context, mode UDPMode, first netip.AddrPort) (PacketConn, error) {
	switch mode {
	case UDPOverTCP:
		return s.openUoT(ctx, first)
	case UDPAssociate:
		return s.associate(ctx)
	default:
		return nil, errors.New("the server has no UDP")
	}
}

// uotDomain is the destination that sing-box and HL-SOCKS servers recognize as
// "UDP over TCP, version 2".
const uotDomain = "sp.v2.udp-over-tcp.arpa"

// Address types inside UoT frames. They differ from those of SOCKS.
const (
	frameIPv4   = 0
	frameIPv6   = 1
	frameDomain = 2
)

type uotConn struct {
	net.Conn
	r      *bufio.Reader
	header []byte // the UoT request; travels in front of the first datagram
	out    []byte
	in     []byte
}

func (s *Server) openUoT(ctx context.Context, first netip.AddrPort) (PacketConn, error) {
	conn, _, err := s.request(ctx, cmdConnect, appendDomain(nil, uotDomain, 0))
	if err != nil {
		return nil, err
	}
	return newUoTConn(conn, first), nil
}

func newUoTConn(conn net.Conn, first netip.AddrPort) *uotConn {
	const manyDestinations = 0
	return &uotConn{
		Conn:   conn,
		r:      bufio.NewReaderSize(conn, 16<<10),
		header: appendAddr([]byte{manyDestinations}, first),
	}
}

func (c *uotConn) Send(payload []byte, to netip.AddrPort) error {
	b := append(c.out[:0], c.header...)
	if to.Addr().Is4() {
		b = append(b, frameIPv4)
	} else {
		b = append(b, frameIPv6)
	}
	b = append(b, to.Addr().AsSlice()...)
	b = binary.BigEndian.AppendUint16(b, to.Port())
	b = binary.BigEndian.AppendUint16(b, uint16(len(payload)))
	c.out = append(b, payload...)
	c.header = nil
	_, err := c.Write(c.out)
	return err
}

func (c *uotConn) Receive() ([]byte, netip.AddrPort, error) {
	for {
		atyp, err := c.r.ReadByte()
		if err != nil {
			return nil, netip.AddrPort{}, err
		}
		switch atyp {
		case frameIPv4:
			atyp = atypIPv4
		case frameIPv6:
			atyp = atypIPv6
		case frameDomain:
			atyp = atypDomain
		default:
			return nil, netip.AddrPort{}, ErrProtocol
		}
		from, err := readAddr(c.r, atyp)
		if err != nil {
			return nil, netip.AddrPort{}, err
		}
		var size [2]byte
		if _, err := io.ReadFull(c.r, size[:]); err != nil {
			return nil, netip.AddrPort{}, err
		}
		n := int(binary.BigEndian.Uint16(size[:]))
		if n > cap(c.in) {
			c.in = make([]byte, n)
		}
		payload := c.in[:n]
		if _, err := io.ReadFull(c.r, payload); err != nil {
			return nil, netip.AddrPort{}, err
		}
		if from.Addr().IsValid() {
			return payload, from, nil
		}
	}
}

// Pause looks at the TCP connection. Every attempt without an answer doubles the
// time to the next one, so that a server that is back after a while does not
// hear from us for about as long again.
func (c *uotConn) Pause() time.Duration {
	conn, ok := c.Conn.(syscall.Conn)
	if !ok {
		return 0
	}
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0
	}
	var info *unix.TCPInfo
	raw.Control(func(fd uintptr) {
		info, _ = unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
	})
	if info == nil {
		return 0
	}
	return pause(info)
}

func pause(info *unix.TCPInfo) time.Duration {
	if info.Unacked == 0 || info.Backoff == 0 {
		return 0
	}
	rto, last := time.Duration(info.Rto)*time.Microsecond, time.Duration(info.Last_data_sent)*time.Millisecond
	if last > rto {
		rto *= 2 // the last attempts did not even leave our own queue, but have doubled the time as well
	}
	return max(0, rto-last)
}

// associateConn is a UDP ASSOCIATE. It lives as long as its control connection.
type associateConn struct {
	control net.Conn
	relay   net.Conn
	out     []byte
	in      []byte
}

func (s *Server) associate(ctx context.Context) (PacketConn, error) {
	anywhere := netip.AddrPortFrom(netip.IPv4Unspecified(), 0)
	control, bound, err := s.request(ctx, cmdAssociate, appendAddr(nil, anywhere))
	if err != nil {
		return nil, err
	}
	// Only the port of the reply is used: proxy apps on phones report 0.0.0.0 or
	// their cellular address, but the relay always runs next to the server.
	relay, err := s.Dialer.DialContext(ctx, "udp4", netip.AddrPortFrom(s.Addr.Addr(), bound.Port()).String())
	if err != nil {
		control.Close()
		return nil, err
	}
	go func() {
		io.Copy(io.Discard, control)
		relay.Close()
	}()
	return &associateConn{control: control, relay: relay, in: make([]byte, 64<<10)}, nil
}

func (c *associateConn) Send(payload []byte, to netip.AddrPort) error {
	b := appendAddr(append(c.out[:0], 0, 0, 0), to)
	c.out = append(b, payload...)
	_, err := c.relay.Write(c.out)
	return err
}

func (c *associateConn) Receive() ([]byte, netip.AddrPort, error) {
	for {
		n, err := c.relay.Read(c.in)
		if err != nil {
			return nil, netip.AddrPort{}, err
		}
		if payload, from, ok := parseRelayed(c.in[:n]); ok {
			return payload, from, nil
		}
	}
}

func (c *associateConn) Pause() time.Duration { return 0 }

func (c *associateConn) Close() error {
	c.relay.Close()
	return c.control.Close()
}

// parseRelayed takes the SOCKS header off a relayed datagram. Fragments and
// datagrams from a domain name cannot be delivered.
func parseRelayed(b []byte) (payload []byte, from netip.AddrPort, ok bool) {
	if len(b) < 4 || b[2] != 0 {
		return nil, netip.AddrPort{}, false
	}
	r := bytes.NewReader(b[4:])
	from, err := readAddr(r, b[3])
	if err != nil || !from.Addr().IsValid() {
		return nil, netip.AddrPort{}, false
	}
	return b[len(b)-r.Len():], from, true
}
