package dns

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"testing"
	"testing/synctest"
	"time"

	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/socks"
)

func TestQuery(t *testing.T) {
	q := Query("connectivitycheck.gstatic.com")
	want := "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x11connectivitycheck\x07gstatic\x03com\x00\x00\x01\x00\x01"
	if string(q[2:]) != want {
		t.Fatalf("got %q", q)
	}
	if !IsQuery(q) {
		t.Error("not recognized as a query")
	}
}

func TestIsQuery(t *testing.T) {
	q := Query("example.org")
	for n := range len(q) {
		if IsQuery(q[:n]) {
			t.Errorf("accepted the first %d of %d bytes", n, len(q))
		}
	}
	if IsQuery(fakephone.Answer(q)) {
		t.Error("accepted a response")
	}
	two := bytes.Clone(q)
	two[5] = 2
	if IsQuery(two) {
		t.Error("accepted two questions")
	}
	long := bytes.Clone(q)
	long[headerSize] = 64
	if IsQuery(long) {
		t.Error("accepted a label of 64 bytes")
	}
}

func TestAnswers(t *testing.T) {
	q := Query("Example.org")
	good := fakephone.Answer(q)
	if !Answers(good, q) {
		t.Fatal("rejected the right answer")
	}
	change := func(what string, want bool, f func(b []byte)) {
		b := bytes.Clone(good)
		f(b)
		if Answers(b, q) != want {
			t.Errorf("%s: accepted = %v", what, !want)
		}
	}
	change("other case of the name", true, func(b []byte) { b[headerSize+1] = 'e' })
	change("other ID", false, func(b []byte) { b[0]++ })
	change("other name", false, func(b []byte) { b[headerSize+1] = 'f' })
	change("other type", false, func(b []byte) { b[len(q)-3] = 28 })
	change("not a response", false, func(b []byte) { b[2] &^= flagResponse })
	change("no question", false, func(b []byte) { b[5] = 0 })
	if Answers(good[:len(q)-1], q) {
		t.Error("accepted a truncated message")
	}
}

func withEDNS(query []byte, size uint16) []byte {
	q := bytes.Clone(query)
	q[11]++
	q = append(q, 0, 0, typeOPT)
	q = binary.BigEndian.AppendUint16(q, size)
	return append(q, 0, 0, 0, 0, 0, 0)
}

func TestFit(t *testing.T) {
	q := Query("example.org")
	for _, test := range []struct {
		name  string
		query []byte
		size  int
		fits  bool
	}{
		{"plain, small", q, 512, true},
		{"plain, large", q, 513, false},
		{"EDNS, small", withEDNS(q, 1232), 1232, true},
		{"EDNS, large", withEDNS(q, 1232), 1233, false},
		{"EDNS with a silly size", withEDNS(q, 100), 512, true},
		{"EDNS cut off", withEDNS(q, 1232)[:len(q)+8], 1232, false},
	} {
		answer := make([]byte, test.size)
		copy(answer, fakephone.Answer(test.query))
		got := Fit(answer, test.query)
		if test.fits {
			if !bytes.Equal(got, answer) {
				t.Errorf("%s: changed", test.name)
			}
			continue
		}
		if len(got) != len(q) || got[2]&flagTruncated == 0 || !Answers(got, test.query) {
			t.Errorf("%s: got %q", test.name, got)
		}
	}
}

func TestServFail(t *testing.T) {
	q := withEDNS(Query("example.org"), 1232)
	got := ServFail(q)
	if !Answers(got, q) || got[2] != flagResponse|flagRecursion || got[3] != flagAvailable|serverFailure {
		t.Fatalf("got %q", got)
	}
	if records := got[6:headerSize]; !bytes.Equal(records, make([]byte, 6)) {
		t.Errorf("claims to have records: %v", records)
	}
}

func FuzzMessages(f *testing.F) {
	q := Query("example.org")
	f.Add(q, fakephone.Answer(q))
	f.Add(withEDNS(q, 1232), make([]byte, 2000))
	f.Fuzz(func(t *testing.T, query, answer []byte) {
		if !IsQuery(query) {
			return
		}
		Answers(answer, query)
		Fit(answer, query)
		if !Answers(ServFail(query), query) {
			t.Error("SERVFAIL does not match its query")
		}
	})
}

var (
	resolver1 = netip.MustParseAddrPort("192.0.2.1:53")
	resolver2 = netip.MustParseAddrPort("192.0.2.2:53")
)

// phoneWith returns a server whose internet consists of dial.
func phoneWith(dial func(netip.AddrPort) (net.Conn, error)) *socks.Server {
	phone := &fakephone.Phone{Dial: dial}
	network := &fakephone.Net{}
	network.Listen("192.168.49.9:7890", phone.ServeConn)
	return &socks.Server{Addr: netip.MustParseAddrPort("192.168.49.9:7890"), Dialer: network}
}

func TestFirst(t *testing.T) {
	refuse := func() (net.Conn, error) { return nil, fakephone.Refusal(5) }
	silent := func() (net.Conn, error) {
		near, far := net.Pipe()
		go io.Copy(io.Discard, far)
		return near, nil
	}
	answer := func() (net.Conn, error) { return fakephone.DialDNS(resolver1) }
	for _, test := range []struct {
		name          string
		first, second func() (net.Conn, error)
		ok, refused   bool
		after         time.Duration
	}{
		{"both work", answer, answer, true, false, 0},
		{"the first is silent", silent, answer, true, false, stagger},
		{"the first refuses", refuse, answer, true, false, stagger},
		{"both refuse", refuse, refuse, false, true, stagger},
		{"the first is silent and the second refuses", silent, refuse, false, true, 5 * time.Second},
		{"both are silent", silent, silent, false, false, 5 * time.Second},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				server := phoneWith(func(to netip.AddrPort) (net.Conn, error) {
					if to == resolver1 {
						return test.first()
					}
					return test.second()
				})
				ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
				defer cancel()
				query := Query("example.org")
				start := time.Now()
				got, from, err := First(ctx, server, []netip.AddrPort{resolver1, resolver2}, query)
				if test.ok != (err == nil) || test.ok != Answers(got, query) {
					t.Errorf("got %q, %v", got, err)
				}
				if want := map[bool]netip.AddrPort{true: resolver1, false: resolver2}[test.after == 0]; test.ok && from != want {
					t.Errorf("answered by %v, want %v", from, want)
				}
				if errors.Is(err, socks.ReplyError(5)) != test.refused {
					t.Errorf("got %v", err)
				}
				if d := time.Since(start); d != test.after {
					t.Errorf("took %v, want %v", d, test.after)
				}
			})
		})
	}
}

func TestFirstWithoutResolvers(t *testing.T) {
	if _, _, err := First(t.Context(), nil, nil, Query("example.org")); err != errNoResolver {
		t.Fatalf("got %v", err)
	}
}
