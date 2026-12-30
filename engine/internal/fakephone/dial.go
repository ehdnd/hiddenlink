package fakephone

import (
	"context"
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"
)

// Tablet is what the QR code on a tablet tells the phone that connects to it.
type Tablet struct {
	Addr   string
	Pin    [32]byte // SHA-256 of the uncompressed point that is its key
	Secret []byte
}

const codePrefix = "hiddenlink://tab?k="

// Code returns the text of the QR code.
func (t Tablet) Code() string {
	return codePrefix + base64.RawURLEncoding.EncodeToString(append(t.Pin[:], t.Secret...))
}

// ParseTablet reads the text of a QR code. It does not say where the tablet is.
func ParseTablet(code string) (Tablet, error) {
	k, ok := strings.CutPrefix(code, codePrefix)
	b, err := base64.RawURLEncoding.DecodeString(k)
	if !ok || err != nil || len(b) != 64 {
		return Tablet{}, errors.New("this is not the code of a tablet")
	}
	return Tablet{Pin: [32]byte(b), Secret: b[32:]}, nil
}

// Pin returns what a Tablet with this key has as its Pin.
func Pin(key *ecdsa.PublicKey) [32]byte {
	point, err := key.Bytes()
	if err != nil {
		panic(err)
	}
	return sha256.Sum256(point)
}

// Greet makes a connection that the tablet can use later.
func Greet(ctx context.Context, tablet Tablet) (*tls.Conn, error) {
	tcp, err := new(net.Dialer).DialContext(ctx, "tcp", tablet.Addr)
	if err != nil {
		return nil, err
	}
	conn := tls.Client(tcp, &tls.Config{
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, // the key is compared below
		VerifyConnection: func(state tls.ConnectionState) error {
			key, ok := state.PeerCertificates[0].PublicKey.(*ecdsa.PublicKey)
			if !ok || Pin(key) != tablet.Pin {
				return errors.New("this is another tablet")
			}
			return nil
		},
	})
	err = conn.HandshakeContext(ctx)
	if err == nil {
		_, err = conn.Write(append([]byte{1}, tablet.Secret...))
	}
	if err != nil {
		tcp.Close()
		return nil, err
	}
	return conn, nil
}

// Keep plays a phone that connects to the tablet: until ctx ends, there are
// spare connections, and it serves those that the tablet uses.
func (p *Phone) Keep(ctx context.Context, tablet Tablet, spare int) {
	slots := make(chan struct{}, spare)
	for {
		select {
		case slots <- struct{}{}:
			go p.keepOne(ctx, tablet, sync.OnceFunc(func() { <-slots }))
		case <-ctx.Done():
			return
		}
	}
}

func (p *Phone) keepOne(ctx context.Context, tablet Tablet, used func()) {
	defer used()
	conn, err := Greet(ctx, tablet)
	if err != nil {
		time.Sleep(50 * time.Millisecond)
		return
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { reset(conn) })
	defer stop()
	first := make([]byte, 1)
	p.Spare.Add(1)
	_, err = conn.Read(first)
	p.Spare.Add(-1)
	if err != nil {
		return
	}
	used()
	p.ServeConn(&begun{conn, first})
}

// begun is a connection of which somebody has read the first bytes.
type begun struct {
	*tls.Conn
	first []byte
}

func (c *begun) Read(b []byte) (int, error) {
	if len(c.first) > 0 {
		n := copy(b, c.first)
		c.first = c.first[n:]
		return n, nil
	}
	return c.Conn.Read(b)
}

// framed is a connection that marks the ends of both directions itself.
type framed struct {
	net.Conn
	r    io.Reader
	left int // bytes of the current frame that are still to come
}

func (c *framed) Read(b []byte) (int, error) {
	if c.left == 0 {
		head := take(c.r, 4)
		if head == nil {
			return 0, io.ErrUnexpectedEOF
		}
		if c.left = int(binary.BigEndian.Uint32(head)); c.left == 0 {
			return 0, io.EOF
		}
	}
	n, err := c.r.Read(b[:min(len(b), c.left)])
	c.left -= n
	if err == io.EOF {
		err = io.ErrUnexpectedEOF
	}
	return n, err
}

func (c *framed) Write(b []byte) (int, error) {
	if len(b) == 0 {
		return 0, nil
	}
	_, err := c.Conn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(b))), b...))
	return len(b), err
}

func (c *framed) CloseWrite() error {
	_, err := c.Conn.Write(make([]byte, 4))
	return err
}

func (c *framed) NetConn() net.Conn { return c.Conn }
