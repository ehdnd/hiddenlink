// Package socks is the client side of HL-SOCKS: SOCKS5 with username and
// password, and UDP either inside a TCP stream (UoT v2) or through UDP
// ASSOCIATE.
package socks

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	connectTimeout = 4 * time.Second  // the server is one Wi-Fi hop away
	loginTimeout   = 3 * time.Second  // greeting and authentication
	replyTimeout   = 12 * time.Second // the server itself gives up on a destination after 10 s
)

const (
	version     = 5
	authVersion = 1

	methodNone     = 0x00
	methodPassword = 0x02
	methodRefused  = 0xff

	cmdConnect   = 1
	cmdAssociate = 3

	atypIPv4   = 1
	atypDomain = 3
	atypIPv6   = 4
)

var (
	// ErrAuth means that a SOCKS5 server is there but does not let us in.
	ErrAuth = errors.New("the server refused the credentials")
	// ErrNoAnswer means that something accepts connections but stays silent.
	ErrNoAnswer = errors.New("the server accepts connections but does not answer")
	// ErrProtocol means that the other side does not speak SOCKS5.
	ErrProtocol = errors.New("the server does not speak SOCKS5")
	// ErrClosed means that something accepts connections and ends them without
	// an answer.
	ErrClosed = errors.New("the server closes the connection without an answer")
	// ErrBlocked means that it does so once it has the code, which the iPhone
	// does after too many wrong ones.
	ErrBlocked = errors.New("the server closes the connection instead of checking the code")
)

// ReplyError is the refusal of a single request. The server itself is fine.
type ReplyError byte

// NetworkUnreachable is what the server replies when it has no route at all.
const NetworkUnreachable ReplyError = 3

func (e ReplyError) Error() string {
	return fmt.Sprintf("the server refused the request with code %d", byte(e))
}

// Dialer is satisfied by *net.Dialer.
type Dialer interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
}

// Server is one SOCKS5 server. It is safe for concurrent use.
type Server struct {
	Addr   netip.AddrPort
	User   string
	Pass   string // empty = no credentials known yet
	Dialer Dialer
	// Failed, if set, is told when a request fails in a way that says something
	// about the server and not just about one destination. It must not block.
	Failed func(error)

	method    atomic.Uint32 // the authentication method the server chose last
	pipelined atomic.Bool   // send the whole handshake in one segment
}

// Pipelining returns a copy of s that sends whole handshakes in one segment.
// It is meant for finding out whether the server can take that.
func (s *Server) Pipelining() *Server {
	trial := &Server{Addr: s.Addr, User: s.User, Pass: s.Pass, Dialer: s.Dialer}
	trial.method.Store(s.method.Load())
	trial.pipelined.Store(true)
	return trial
}

// SetPipelined makes later handshakes use a single segment, which saves two
// round trips. The first failure turns it off again.
func (s *Server) SetPipelined() { s.pipelined.Store(true) }

// Pipelined reports whether handshakes use a single segment.
func (s *Server) Pipelined() bool { return s.pipelined.Load() }

// Login checks that the server is there and lets us in.
func (s *Server) Login(ctx context.Context, timeout time.Duration) error {
	conn, err := s.dial(ctx, timeout)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	return s.login(conn)
}

// Connect opens a TCP stream to target through the server.
func (s *Server) Connect(ctx context.Context, target netip.AddrPort) (net.Conn, error) {
	conn, _, err := s.request(ctx, cmdConnect, appendAddr(nil, target))
	return conn, err
}

// request connects, logs in and sends one request. The returned address is the
// one in the server's reply.
func (s *Server) request(ctx context.Context, cmd byte, target []byte) (net.Conn, netip.AddrPort, error) {
	conn, err := s.dial(ctx, connectTimeout)
	if err != nil {
		s.report(ctx, err)
		return nil, netip.AddrPort{}, err
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })

	err = s.submit(ctx, conn, append([]byte{version, cmd, 0}, target...))
	if err != nil {
		stop()
		conn.Close()
		s.report(ctx, err)
		return nil, netip.AddrPort{}, err
	}
	bound, err := readReply(conn)
	if err == NetworkUnreachable {
		s.report(ctx, err)
	}
	if !stop() {
		err = ctx.Err()
	}
	if err != nil {
		conn.Close()
		return nil, netip.AddrPort{}, err
	}
	return conn, bound, nil
}

func (s *Server) report(ctx context.Context, err error) {
	if s.Failed != nil && ctx.Err() != context.Canceled {
		s.Failed(err)
	}
}

func (s *Server) dial(ctx context.Context, timeout time.Duration) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	return s.Dialer.DialContext(ctx, "tcp4", s.Addr.String())
}

// submit logs in and sends the request.
func (s *Server) submit(ctx context.Context, conn net.Conn, request []byte) error {
	if !s.pipelined.Load() {
		if err := s.login(conn); err != nil {
			return err
		}
		_, err := conn.Write(request)
		return err
	}
	err := s.submitPipelined(conn, request)
	if err != nil && ctx.Err() == nil {
		s.pipelined.Store(false)
	}
	return err
}

// login goes step by step and accepts either authentication method.
func (s *Server) login(conn net.Conn) error {
	conn.SetDeadline(time.Now().Add(loginTimeout))
	if _, err := conn.Write([]byte{version, 2, methodNone, methodPassword}); err != nil {
		return explain(err, ErrClosed)
	}
	method, err := readMethod(conn)
	if err != nil {
		return err
	}
	s.method.Store(uint32(method))
	if method == methodNone {
		return nil
	}
	if s.Pass == "" {
		return ErrAuth
	}
	if _, err := conn.Write(s.credentials()); err != nil {
		return explain(err, ErrClosed)
	}
	return readAuthStatus(conn)
}

// submitPipelined sends the greeting, the credentials and the request at once.
// It offers only the method the server chose before, because the bytes that
// follow depend on it.
func (s *Server) submitPipelined(conn net.Conn, request []byte) error {
	conn.SetDeadline(time.Now().Add(loginTimeout))
	want := byte(s.method.Load())
	out := []byte{version, 1, want}
	if want == methodPassword {
		out = append(out, s.credentials()...)
	}
	if _, err := conn.Write(append(out, request...)); err != nil {
		return err
	}
	method, err := readMethod(conn)
	if err != nil {
		return err
	}
	if method != want {
		return ErrProtocol
	}
	if method == methodNone {
		return nil
	}
	return readAuthStatus(conn)
}

func (s *Server) credentials() []byte {
	b := append([]byte{authVersion, byte(len(s.User))}, s.User...)
	b = append(b, byte(len(s.Pass)))
	return append(b, s.Pass...)
}

func readMethod(r io.Reader) (byte, error) {
	var b [2]byte
	if _, err := io.ReadFull(r, b[:1]); err != nil {
		return 0, explain(err, ErrClosed)
	}
	if b[0] != version {
		return 0, ErrProtocol
	}
	if _, err := io.ReadFull(r, b[1:]); err != nil {
		return 0, explain(err, ErrClosed)
	}
	switch b[1] {
	case methodNone, methodPassword:
		return b[1], nil
	case methodRefused:
		return 0, ErrAuth
	default:
		return 0, ErrProtocol
	}
}

func readAuthStatus(r io.Reader) error {
	var b [2]byte
	if _, err := io.ReadFull(r, b[:]); err != nil {
		return explain(err, ErrBlocked)
	}
	if b[1] != 0 {
		return ErrAuth
	}
	return nil
}

// explain adds meaning to a failure on an open connection. What it means when
// the other side has ended the connection depends on the moment.
func explain(err, ended error) error {
	switch {
	case errors.Is(err, os.ErrDeadlineExceeded):
		return ErrNoAnswer
	case err == io.EOF, err == io.ErrUnexpectedEOF, errors.Is(err, syscall.ECONNRESET), errors.Is(err, syscall.EPIPE):
		return fmt.Errorf("%w: %w", ended, err)
	default:
		return err
	}
}

// readReply reads exactly the reply, because the destination's first bytes may
// follow in the same segment. After success the connection has no deadline.
func readReply(conn net.Conn) (netip.AddrPort, error) {
	conn.SetDeadline(time.Now().Add(replyTimeout))
	var head [4]byte
	if _, err := io.ReadFull(conn, head[:]); err != nil {
		return netip.AddrPort{}, err
	}
	if head[0] != version {
		return netip.AddrPort{}, ErrProtocol
	}
	if head[1] != 0 {
		return netip.AddrPort{}, ReplyError(head[1])
	}
	bound, err := readAddr(conn, head[3])
	if err != nil {
		return netip.AddrPort{}, err
	}
	return bound, conn.SetDeadline(time.Time{})
}

// appendAddr appends a in the encoding of SOCKS requests.
func appendAddr(b []byte, a netip.AddrPort) []byte {
	if a.Addr().Is4() {
		b = append(b, atypIPv4)
	} else {
		b = append(b, atypIPv6)
	}
	b = append(b, a.Addr().AsSlice()...)
	return binary.BigEndian.AppendUint16(b, a.Port())
}

func appendDomain(b []byte, name string, port uint16) []byte {
	b = append(b, atypDomain, byte(len(name)))
	b = append(b, name...)
	return binary.BigEndian.AppendUint16(b, port)
}

// readAddr reads the address and port that follow an address type. The result
// has no valid IP address when the type is a domain name.
func readAddr(r io.Reader, atyp byte) (netip.AddrPort, error) {
	size := 0
	switch atyp {
	case atypIPv4:
		size = 4
	case atypIPv6:
		size = 16
	case atypDomain:
		var n [1]byte
		if _, err := io.ReadFull(r, n[:]); err != nil {
			return netip.AddrPort{}, err
		}
		size = int(n[0])
	default:
		return netip.AddrPort{}, ErrProtocol
	}
	b := make([]byte, size+2)
	if _, err := io.ReadFull(r, b); err != nil {
		return netip.AddrPort{}, err
	}
	var ip netip.Addr
	if atyp != atypDomain {
		ip, _ = netip.AddrFromSlice(b[:size])
	}
	return netip.AddrPortFrom(ip.Unmap(), binary.BigEndian.Uint16(b[size:])), nil
}
