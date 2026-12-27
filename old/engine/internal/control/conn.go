// Package control is the channel between the engine and the app that started
// it: newline-delimited JSON over a unix stream socket, with file descriptors
// attached to the bytes of a line.
package control

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"slices"

	"golang.org/x/sys/unix"
)

const (
	maxLine  = 64 << 10
	readSize = 4 << 10
	maxFDs   = 8 // per read; the kernel closes what does not fit
)

var errLineTooLong = errors.New("line longer than 64 KB")

// Conn is not safe for concurrent reads. One other goroutine may write.
type Conn struct {
	sock *net.UnixConn
	oob  []byte

	buf   []byte // received bytes, starting with the line returned last
	taken int    // length of the line returned last, newline included
	base  int64  // offset of buf[0] in the stream
	fds   []receivedFD
}

// receivedFD remembers where in the stream a descriptor arrived. The kernel
// ends a read at the write that carried the descriptor, so the last byte of
// that read belongs to the line the descriptor was sent with.
type receivedFD struct {
	fd   int
	last int64
}

// Dial connects to the abstract unix socket with the given name.
func Dial(name string) (*Conn, error) {
	// The net package turns a leading @ into the NUL byte of the abstract namespace.
	sock, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: "@" + name, Net: "unix"})
	if err != nil {
		return nil, err
	}
	return New(sock), nil
}

// New wraps a connected stream socket.
func New(sock *net.UnixConn) *Conn {
	return &Conn{sock: sock, oob: make([]byte, unix.CmsgSpace(4*maxFDs))}
}

// ReadLine returns the next line without its newline, or io.EOF when the other
// side has closed the connection. The slice is valid until the next call.
// Descriptors that came with an earlier line and were not taken are closed.
func (c *Conn) ReadLine() ([]byte, error) {
	c.dropTaken()
	searched := 0
	for {
		if i := bytes.IndexByte(c.buf[searched:], '\n'); i >= 0 {
			c.taken = searched + i + 1
			return c.buf[:c.taken-1], nil
		}
		searched = len(c.buf)
		if searched >= maxLine {
			return nil, errLineTooLong
		}
		if err := c.fill(); err != nil {
			return nil, err
		}
	}
}

// TakeFD hands over the descriptor that came with the line returned last.
func (c *Conn) TakeFD() (fd int, ok bool) {
	if len(c.fds) == 0 {
		return -1, false
	}
	fd = c.fds[0].fd
	c.fds = c.fds[1:]
	return fd, true
}

// Write sends v as one line.
func (c *Conn) Write(v any) error {
	line, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = c.sock.Write(append(line, '\n'))
	return err
}

// Close closes the socket and every descriptor that was not taken.
func (c *Conn) Close() error {
	for _, r := range c.fds {
		unix.Close(r.fd)
	}
	c.fds = nil
	return c.sock.Close()
}

func (c *Conn) dropTaken() {
	c.base += int64(c.taken)
	c.buf = slices.Delete(c.buf, 0, c.taken)
	c.taken = 0
	for len(c.fds) > 0 && c.fds[0].last < c.base {
		unix.Close(c.fds[0].fd)
		c.fds = c.fds[1:]
	}
}

func (c *Conn) fill() error {
	c.buf = slices.Grow(c.buf, readSize)
	have := len(c.buf)
	n, oobn, _, _, err := c.sock.ReadMsgUnix(c.buf[have:have+readSize], c.oob)
	// A reset means that the other side was closed before it had read everything.
	if errors.Is(err, io.EOF) || errors.Is(err, unix.ECONNRESET) {
		return io.EOF
	}
	if err != nil {
		return err
	}
	c.buf = c.buf[:have+n]

	messages, err := unix.ParseSocketControlMessage(c.oob[:oobn])
	if err != nil {
		return err
	}
	for i := range messages {
		fds, err := unix.ParseUnixRights(&messages[i])
		if err != nil {
			continue // some other kind of ancillary data
		}
		for _, fd := range fds {
			c.fds = append(c.fds, receivedFD{fd, c.base + int64(len(c.buf)) - 1})
		}
	}
	return nil
}
