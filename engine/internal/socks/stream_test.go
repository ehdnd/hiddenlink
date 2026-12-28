package socks

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"math/rand/v2"
	"net"
	"syscall"
	"testing"
	"testing/iotest"
	"time"
)

// connectFramed returns a stream from Connect and the server's end of its connection.
func connectFramed(t *testing.T) (Stream, *net.TCPConn) {
	t.Helper()
	conns := make(chan *net.TCPConn, 1)
	s := serve(t, func(conn net.Conn) {
		io.ReadFull(conn, make([]byte, 4)) // the greeting
		conn.Write([]byte{version, methodNone})
		want := []byte("\x05\x81\x00\x01\xc0\x00\x02\x01\x00\x50")
		got := make([]byte, len(want))
		if io.ReadFull(conn, got); !bytes.Equal(got, want) {
			t.Errorf("requested %q, want %q", got, want)
		}
		conn.Write([]byte("\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00"))
		conns <- conn.(*net.TCPConn)
	}, "123456")
	s.Framed = true
	stream, err := s.Connect(t.Context(), anywhere)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stream.Close() })
	server := <-conns
	t.Cleanup(func() { server.Close() })
	server.SetDeadline(time.Now().Add(5 * time.Second))
	return stream, server
}

func frame(content string) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(content))), content...)
}

func TestFramedWrite(t *testing.T) {
	stream, server := connectFramed(t)
	big := make([]byte, 2*maxFrame+1000)
	for i := range big {
		big[i] = byte(rand.Uint32())
	}
	go func() {
		for _, content := range [][]byte{[]byte("hello"), nil, big} {
			if n, err := stream.Write(content); n != len(content) || err != nil {
				t.Errorf("wrote %d of %d bytes: %v", n, len(content), err)
			}
		}
		stream.CloseWrite()
	}()
	want := frame("hello") // and nothing at all for nothing, which would be the end
	want = append(want, frame(string(big[:maxFrame]))...)
	want = append(want, frame(string(big[maxFrame:2*maxFrame]))...)
	want = append(want, frame(string(big[2*maxFrame:]))...)
	want = append(want, 0, 0, 0, 0)
	got := make([]byte, len(want))
	if _, err := io.ReadFull(server, got); err != nil || !bytes.Equal(got, want) {
		t.Fatalf("got other bytes than expected, %v", err)
	}
	// The other direction is still open.
	server.Write(frame("answer"))
	server.Write(frame(""))
	if got, err := io.ReadAll(stream); string(got) != "answer" || err != nil {
		t.Errorf("got %q, %v", got, err)
	}
}

func TestFramedRead(t *testing.T) {
	full := bytes.Repeat([]byte("0123456789abcdef"), maxFrame/16)
	for _, c := range []struct {
		name    string
		in      []byte
		content string
		err     error // nil stands for a proper end
	}{
		{"nothing", frame(""), "", nil},
		{"some frames", append(append(frame("one"), frame("two")...), frame("")...), "onetwo", nil},
		{"more after the end", append(append(frame("one"), frame("")...), frame("two")...), "one", nil},
		{"the longest frame", append(frame(string(full)), frame("")...), string(full), nil},
		{"a longer one", frame(string(full) + "x"), "", ErrProtocol},
		{"a web server", []byte("HTTP/1.1 400 Bad Request\r\n\r\n"), "", ErrProtocol},
		{"an end before anything", nil, "", io.ErrUnexpectedEOF},
		{"an end between two frames", frame("one"), "one", io.ErrUnexpectedEOF},
		{"an end within a length", append(frame("one"), 0, 0), "one", io.ErrUnexpectedEOF},
		{"an end within a frame", frame("three")[:6], "th", io.ErrUnexpectedEOF},
	} {
		for how, wrap := range map[string]func(io.Reader) io.Reader{
			"at once": func(r io.Reader) io.Reader { return r }, "byte by byte": iotest.OneByteReader,
			"with the error": iotest.DataErrReader,
		} {
			stream := &framedStream{Conn: readerConn{Reader: wrap(bytes.NewReader(c.in))}}
			got, err := io.ReadAll(stream)
			if string(got) != c.content || !errors.Is(err, c.err) {
				t.Errorf("%s, %s: got %.20q (%d bytes), %v", c.name, how, got, len(got), err)
			}
			if _, again := stream.Read(make([]byte, 1)); c.err == nil && again != io.EOF {
				t.Errorf("%s, %s: after the end: %v", c.name, how, again)
			}
		}
	}
}

// readerConn is a connection that can only be read.
type readerConn struct {
	io.Reader
	net.Conn
}

func (c readerConn) Read(b []byte) (int, error) { return c.Reader.Read(b) }

func TestFramedReset(t *testing.T) {
	stream, server := connectFramed(t)
	stream.Write([]byte("half"))
	stream.Reset()
	if got, err := io.ReadAll(server); !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("got %q, %v", got, err)
	}

	stream, server = connectFramed(t)
	server.Write(frame("half")[:6])
	server.SetLinger(0)
	server.Close()
	if got, err := io.ReadAll(stream); !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("the other way round: got %q, %v", got, err)
	}
}
