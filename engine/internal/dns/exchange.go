package dns

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net/netip"
	"time"

	"hiddenlink/engine/internal/socks"
)

// stagger is the head start of each resolver over the next one.
const stagger = 400 * time.Millisecond

var errNoResolver = errors.New("no DNS server is configured")

// First asks the resolvers over TCP through the server, each one a little later
// than the one before, and returns the first answer and who gave it. If nobody
// answers, the error contains that of every resolver.
func First(ctx context.Context, server *socks.Server, resolvers []netip.AddrPort, query []byte) ([]byte, netip.AddrPort, error) {
	if len(resolvers) == 0 {
		return nil, netip.AddrPort{}, errNoResolver
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	type result struct {
		answer []byte
		from   netip.AddrPort
		err    error
	}
	results := make(chan result, len(resolvers))
	for i, resolver := range resolvers {
		go func() {
			select {
			case <-time.After(time.Duration(i) * stagger):
				answer, err := exchange(ctx, server, resolver, query)
				results <- result{answer, resolver, err}
			case <-ctx.Done():
				results <- result{nil, resolver, ctx.Err()}
			}
		}()
	}

	var errs []error
	for range resolvers {
		r := <-results
		if r.err == nil {
			return r.answer, r.from, nil
		}
		errs = append(errs, r.err)
	}
	return nil, netip.AddrPort{}, errors.Join(errs...)
}

func exchange(ctx context.Context, server *socks.Server, resolver netip.AddrPort, query []byte) ([]byte, error) {
	conn, err := server.Connect(ctx, resolver)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()

	if err := WriteMessage(conn, query); err != nil {
		return nil, err
	}
	for {
		answer, err := ReadMessage(conn)
		if err != nil {
			return nil, err
		}
		if Answers(answer, query) {
			return answer, nil
		}
	}
}

// ReadMessage reads one message in the framing of DNS over TCP.
func ReadMessage(r io.Reader) ([]byte, error) {
	var size [2]byte
	if _, err := io.ReadFull(r, size[:]); err != nil {
		return nil, err
	}
	msg := make([]byte, binary.BigEndian.Uint16(size[:]))
	_, err := io.ReadFull(r, msg)
	return msg, err
}

// WriteMessage writes one message in the framing of DNS over TCP.
func WriteMessage(w io.Writer, msg []byte) error {
	framed := binary.BigEndian.AppendUint16(make([]byte, 0, 2+len(msg)), uint16(len(msg)))
	_, err := w.Write(append(framed, msg...))
	return err
}
