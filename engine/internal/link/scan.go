package link

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"syscall"
	"time"

	"hiddenlink/engine/internal/socks"
)

const (
	scanWorkers = 128
	scanTimeout = 700 * time.Millisecond // to connect to an address where a phone might be
	// To connect to an address where a server was: long enough for the system to
	// repeat a lost packet.
	knownTimeout = 3 * time.Second

	firstPause = time.Second // between rounds
	maxPause   = 5 * time.Second
	authPause  = 5 * time.Second // between attempts with a code that was refused
)

// search tries all candidates again and again. It returns nil when there is new
// input.
func (m *Manager) search(in input, known netip.AddrPort) *socks.Server {
	m.announce(Status{State: Searching}, nil)
	pause := firstPause
	for {
		server, refused, miss := m.round(in, known)
		if server != nil {
			m.Log("info", "found a server at %v", server.Addr)
			return server
		}
		if in.ctx.Err() != nil {
			return nil
		}
		wait := authPause
		if refused.IsValid() {
			known = refused
			m.announce(Status{State: AuthFailed, Addr: refused}, nil)
		} else {
			m.announce(Status{State: Searching, Why: miss.why, Msg: miss.text}, nil)
			wait = pause
			pause = min(2*pause, maxPause)
		}
		select {
		case <-time.After(wait):
		case <-in.ctx.Done():
			return nil
		}
	}
}

// round tries every candidate once. It returns the first server that lets us
// in, or else one that refused, or else the best explanation why there is none.
func (m *Manager) round(in input, known netip.AddrPort) (server *socks.Server, refused netip.AddrPort, best miss) {
	ctx, cancel := context.WithCancel(in.ctx)
	defer cancel()

	candidates := in.candidates(known)
	queue := make(chan netip.AddrPort, len(candidates))
	for _, addr := range candidates {
		queue <- addr
	}
	close(queue)

	type result struct {
		server *socks.Server
		err    error
	}
	results := make(chan result)
	for range min(scanWorkers, len(candidates)) {
		go func() {
			for addr := range queue {
				timeout := scanTimeout
				if addr == known || addr == in.Fixed {
					timeout = knownTimeout
				}
				server := &socks.Server{Addr: addr, User: in.User, Pass: in.Pass, Dialer: m.Dialer}
				results <- result{server, server.Login(ctx, timeout)}
			}
		}()
	}

	for range candidates {
		r := <-results
		switch {
		case r.err == nil:
			if server == nil {
				server = r.server
				cancel() // the rest ends quickly
			}
		case errors.Is(r.err, socks.ErrAuth):
			refused = r.server.Addr
		default:
			// With several hosts of the same kind, take the same one in every round.
			miss := explainMiss(r.server.Addr, r.err)
			if miss.weight > best.weight || miss.weight == best.weight && miss.text < best.text {
				best = miss
			}
		}
	}
	return server, refused, best
}

// miss explains why there is no server at an address.
type miss struct {
	why    Why
	text   string
	weight int // the heaviest one of a round counts
}

func explainMiss(addr netip.AddrPort, err error) miss {
	var odd syscall.Errno
	switch {
	case errors.Is(err, syscall.EPERM), errors.Is(err, syscall.EACCES):
		return miss{"", "the system denies access to the local network", 6}
	case errors.Is(err, socks.ErrBlocked):
		return miss{Blocked, fmt.Sprintf("%v: %v", addr, socks.ErrBlocked), 5}
	case errors.Is(err, socks.ErrClosed):
		return miss{Closed, fmt.Sprintf("%v: %v", addr, socks.ErrClosed), 4}
	case errors.Is(err, socks.ErrNoAnswer), errors.Is(err, socks.ErrProtocol):
		return miss{Silent, fmt.Sprintf("%v: %v", addr, err), 3}
	case errors.Is(err, syscall.ECONNREFUSED):
		return miss{Refused, fmt.Sprintf("%v is there, but nothing listens on port %d", addr.Addr(), addr.Port()), 2}
	case errors.Is(err, syscall.EHOSTUNREACH), errors.Is(err, syscall.ETIMEDOUT):
		return miss{} // nobody is there, as at most addresses
	case errors.As(err, &odd):
		return miss{"", fmt.Sprintf("%v: %v", addr, odd), 1}
	default:
		return miss{}
	}
}

// allows reports whether the server may be at addr.
func (in input) allows(addr netip.AddrPort) bool {
	if in.Fixed.IsValid() {
		return addr == in.Fixed
	}
	return addr.Port() == in.Port && slices.ContainsFunc(in.nets, func(net netip.Prefix) bool {
		return net.Contains(addr.Addr())
	})
}

// candidates lists the addresses to try, the known one first.
func (in input) candidates(known netip.AddrPort) []netip.AddrPort {
	if in.Fixed.IsValid() {
		return []netip.AddrPort{in.Fixed}
	}
	seen := map[netip.Addr]bool{}
	for _, net := range in.nets {
		seen[net.Addr()] = true // our own
	}
	var list []netip.AddrPort
	add := func(host netip.Addr) {
		if !seen[host] {
			seen[host] = true
			list = append(list, netip.AddrPortFrom(host, in.Port))
		}
	}
	if in.allows(known) {
		add(known.Addr())
	}
	for _, net := range in.nets {
		for _, host := range hosts(net) {
			add(host)
		}
	}
	return list
}

// hosts lists the addresses of a network, without those for the network itself
// and for broadcasts. Of a very large network it takes the part around our own
// address.
func hosts(net netip.Prefix) []netip.Addr {
	if net.Bits() < 22 {
		net = netip.PrefixFrom(net.Addr(), 24)
	}
	var list []netip.Addr
	for host := net.Masked().Addr(); net.Contains(host); host = host.Next() {
		list = append(list, host)
	}
	if len(list) > 2 {
		list = list[1 : len(list)-1]
	}
	return list
}
