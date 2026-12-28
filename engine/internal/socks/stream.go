package socks

import (
	"encoding/binary"
	"io"
	"net"
)

// Stream is a TCP connection to a destination beyond the server.
type Stream interface {
	net.Conn
	// CloseWrite passes on that nothing more will come. The other direction stays open.
	CloseWrite() error
	// Reset breaks both directions off, so that nobody takes what has arrived for everything.
	Reset()
}

// plainStream leaves the ends of its directions to TCP.
type plainStream struct{ net.Conn }

func (s plainStream) CloseWrite() error { return s.Conn.(interface{ CloseWrite() error }).CloseWrite() }
func (s plainStream) Reset()            { breakOff(s.Conn) }

const maxFrame = 64 << 10

// framedStream marks the ends itself, on connections that only end as a whole.
// Each direction is a series of frames: a length of four bytes and as much
// content. The length 0 is the end.
type framedStream struct {
	net.Conn
	left  int  // bytes of the current frame that are still to come
	ended bool // there was the length 0
	out   []byte
}

func (s *framedStream) Read(b []byte) (int, error) {
	if s.left == 0 && !s.ended {
		var head [4]byte
		if _, err := io.ReadFull(s.Conn, head[:]); err != nil {
			return 0, early(err)
		}
		size := binary.BigEndian.Uint32(head[:])
		if size > maxFrame {
			return 0, ErrProtocol
		}
		s.left, s.ended = int(size), size == 0
	}
	if s.ended {
		return 0, io.EOF
	}
	n, err := s.Conn.Read(b[:min(len(b), s.left)])
	s.left -= n
	return n, early(err)
}

// early is for an end that came before the length 0.
func early(err error) error {
	if err == io.EOF {
		return io.ErrUnexpectedEOF
	}
	return err
}

func (s *framedStream) Write(b []byte) (int, error) {
	sent := 0
	for sent < len(b) {
		part := b[sent:min(len(b), sent+maxFrame)]
		s.out = append(binary.BigEndian.AppendUint32(s.out[:0], uint32(len(part))), part...)
		if _, err := s.Conn.Write(s.out); err != nil {
			return sent, err
		}
		sent += len(part)
	}
	return sent, nil
}

func (s *framedStream) CloseWrite() error {
	_, err := s.Conn.Write(make([]byte, 4))
	return err
}

func (s *framedStream) Reset() { breakOff(s.Conn) }

// breakOff closes a connection without the usual goodbye.
func breakOff(conn net.Conn) {
	if inner, ok := conn.(interface{ NetConn() net.Conn }); ok { // TLS
		conn = inner.NetConn()
	}
	if tcp, ok := conn.(*net.TCPConn); ok {
		tcp.SetLinger(0)
	}
	conn.Close()
}
