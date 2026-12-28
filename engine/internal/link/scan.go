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
	// A phone that connects to us is often there again within moments, but some
	// of the connections that it had before are still in the way.
	inboundPause = 100 * time.Millisecond
)

// search tries all candidates again and again. It returns nil when there is new
// input.
func (m *Manager) search(in input, known netip.AddrPort) *socks.Server {
	m.announce(Status{State: Searching}, nil)
	pause := firstPause
	for {
		server, refused, hint := m.round(in, known)
		if server != nil {
			if in.Inbound != nil {
				m.Log("info", "the phone has connected")
			} else {
				m.Log("info", "found a server at %v", server.Addr)
			}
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
			m.announce(Status{State: Searching, Msg: hint}, nil)
			wait = pause
			pause = min(2*pause, maxPause)
		}
		if in.Inbound != nil && hint == "" {
			wait = inboundPause
		}
		select {
		case <-time.After(wait):
		case <-in.ctx.Done():
			return nil
		}
	}
}

// round tries every candidate once. It returns the first server that lets us
// in, or else one that refused, or else the best hint why there is none.
func (m *Manager) round(in input, known netip.AddrPort) (server *socks.Server, refused netip.AddrPort, hint string) {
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
				if in.Inbound != nil {
					server.Dialer, server.Framed = in.Inbound, true
				}
				results <- result{server, server.Login(ctx, timeout)}
			}
		}()
	}

	best := 0
	for range candidates {
		r := <-results
		switch {
		case r.err == nil:
			if server == nil {
				server = r.server
				cancel() // the rest ends quickly
			}
		case errors.Is(r.err, socks.ErrAuth) && r.server.Addr.IsValid():
			refused = r.server.Addr
		default:
			// With several hosts of the same kind, take the same one in every round.
			text, weight := explainMiss(r.server.Addr, r.err)
			if weight > best || weight == best && text < hint {
				hint, best = text, weight
			}
		}
	}
	return server, refused, hint
}

func explainMiss(addr netip.AddrPort, err error) (text string, weight int) {
	if !addr.IsValid() { // the phone connects to us
		if errors.Is(err, socks.ErrProtocol) || errors.Is(err, socks.ErrAuth) {
			return fmt.Sprintf("the phone has connected, but %v", err), 2
		}
		return "", 0
	}
	switch {
	case errors.Is(err, syscall.EPERM), errors.Is(err, syscall.EACCES):
		return "the system denies access to the local network", 3
	case errors.Is(err, socks.ErrNoAnswer), errors.Is(err, socks.ErrProtocol):
		return fmt.Sprintf("%v: %v", addr, err), 2
	case errors.Is(err, syscall.ECONNREFUSED):
		return fmt.Sprintf("%v is there, but nothing listens on port %d", addr.Addr(), addr.Port()), 1
	default:
		return "", 0
	}
}

// fits reports whether a server from before can be the right one now.
func (in input) fits(server *socks.Server) bool {
	if in.Inbound != nil {
		return server.Dialer == in.Inbound
	}
	return in.allows(server.Addr)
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

// candidates lists the addresses to try, the known one first. A phone that
// connects to us has no address that matters.
func (in input) candidates(known netip.AddrPort) []netip.AddrPort {
	if in.Inbound != nil {
		return []netip.AddrPort{{}}
	}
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
