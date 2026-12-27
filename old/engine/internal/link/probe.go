package link

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"time"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/socks"
)

const (
	probeName       = "connectivitycheck.gstatic.com"
	internetTimeout = 6 * time.Second
	udpTimeout      = 2 * time.Second        // for each way
	udpRepeat       = 500 * time.Millisecond // datagrams get lost
)

// probeInternet measures how long a DNS query over TCP takes.
func probeInternet(ctx context.Context, server *socks.Server, resolvers []netip.AddrPort) (time.Duration, error) {
	ctx, cancel := context.WithTimeout(ctx, internetTimeout)
	defer cancel()
	start := time.Now()
	_, _, err := dns.First(ctx, server, resolvers, dns.Query(probeName))
	return time.Since(start), err
}

// explain describes a failed internet probe without details that change every time.
func explain(err error) string {
	var refused socks.ReplyError
	if errors.As(err, &refused) {
		return refused.Error()
	}
	return "no DNS server answers"
}

// canPipeline tries a complete handshake in one segment.
func canPipeline(ctx context.Context, server *socks.Server, resolvers []netip.AddrPort) bool {
	_, err := probeInternet(ctx, server.Pipelining(), resolvers)
	return err == nil
}

// probeUDP finds out how datagrams get through the server.
func probeUDP(ctx context.Context, server *socks.Server, resolvers []netip.AddrPort) socks.UDPMode {
	for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPAssociate} {
		if udpWorks(ctx, server, mode, resolvers) {
			return mode
		}
	}
	return socks.UDPNone
}

func udpWorks(ctx context.Context, server *socks.Server, mode socks.UDPMode, resolvers []netip.AddrPort) bool {
	ctx, cancel := context.WithTimeout(ctx, udpTimeout)
	defer cancel()
	conn, err := server.OpenPacketConn(ctx, mode, resolvers[0])
	if err != nil {
		return false
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()

	query := dns.Query(probeName)
	go func() {
		for i := 0; ; i++ {
			if conn.Send(query, resolvers[i%len(resolvers)]) != nil {
				return
			}
			select {
			case <-time.After(udpRepeat):
			case <-ctx.Done():
				return
			}
		}
	}()
	for {
		answer, from, err := conn.Receive()
		if err != nil {
			return false
		}
		if slices.Contains(resolvers, from) && dns.Answers(answer, query) {
			return true
		}
	}
}
