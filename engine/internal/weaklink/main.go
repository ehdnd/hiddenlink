//go:build darwin

// Command weaklink (an experiment): a Mac sends several downloads over a slow interface to a tablet played by gVisor.
// How long does a new connection wait meanwhile, and does the receive window of the tablet matter? It needs root.
package main

import (
	"bytes"
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

const mtu = 1500

var (
	phone  = netip.MustParseAddr("192.168.49.77")
	tablet = netip.MustParseAddr("192.168.49.1")
)

func main() {
	rate := flag.Float64("rate", 5, "Mbit/s that the radio takes from the interface, 0 for no limit")
	ring := flag.Int("ring", 16<<10, "bytes that wait in the radio, behind the queues of the system")
	window := flag.Int("window", 1<<20, "receive buffer of the tablet")
	n := flag.Int("n", 8, "downloads")
	seconds := flag.Int("t", 20, "seconds")
	limit := flag.Duration("patience", 4500*time.Millisecond, "after this time a request has failed")
	trip := flag.Duration("trip", 5*time.Millisecond, "one way")
	verbose := flag.Bool("v", false, "show the queue")
	flag.Parse()

	fd, name, err := openInterface()
	if err != nil {
		log.Fatal(err)
	}
	run("ifconfig", name, phone.String(), tablet.String(), "mtu", fmt.Sprint(mtu), "up")
	if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF, *ring); err != nil {
		log.Print("ring: ", err)
	}

	link := channel.New(4096, mtu, "")
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	if err := s.CreateNIC(1, link); err != nil {
		log.Fatal(err)
	}
	s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddrFrom4(tablet.As4()).WithPrefix()}, stack.AddressProperties{})
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	sizes := tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: *window, Max: *window}
	s.SetTransportProtocolOption(tcp.ProtocolNumber, &sizes)
	sack := tcpip.TCPSACKEnabled(true)
	s.SetTransportProtocolOption(tcp.ProtocolNumber, &sack)
	moderate := tcpip.TCPModerateReceiveBufferOption(false)
	s.SetTransportProtocolOption(tcp.ProtocolNumber, &moderate)
	go send(link, fd, *trip)
	go receive(fd, link, *trip, *rate)

	listener, err := net.Listen("tcp4", phone.String()+":7891")
	if err != nil {
		log.Fatal(err)
	}
	go serve(listener)

	to := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(phone.As4()), Port: 7891}
	var received atomic.Int64
	for range *n {
		go func() {
			conn, err := gonet.DialContextTCP(context.Background(), s, to, ipv4.ProtocolNumber)
			if err != nil {
				log.Print("download: ", err)
				return
			}
			conn.Write([]byte("B"))
			b := make([]byte, 1<<20)
			for {
				k, err := conn.Read(b)
				received.Add(int64(k))
				if err != nil {
					return
				}
			}
		}()
	}
	time.Sleep(4 * time.Second)
	received.Store(0)
	start := time.Now()
	var mu sync.Mutex
	var waits []time.Duration
	failed := 0
	var wg sync.WaitGroup
	for time.Since(start) < time.Duration(*seconds)*time.Second {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), *limit)
			defer cancel()
			began := time.Now()
			conn, err := gonet.DialContextTCP(ctx, s, to, ipv4.ProtocolNumber)
			if err == nil {
				conn.SetDeadline(began.Add(*limit))
				conn.Write([]byte("S"))
				_, err = io.ReadFull(conn, make([]byte, 100))
				conn.Close()
			}
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				failed++
			} else {
				waits = append(waits, time.Since(began))
			}
		}()
		time.Sleep(250 * time.Millisecond)
	}
	speed := float64(received.Load()) * 8 / time.Since(start).Seconds() / 1e6
	wg.Wait()
	sort.Slice(waits, func(i, j int) bool { return waits[i] < waits[j] })
	at := func(p float64) int64 {
		if len(waits) == 0 {
			return -1
		}
		return waits[int(p*float64(len(waits)-1))].Milliseconds()
	}
	fmt.Printf("RESULT rate %-4g ring %3d KB n %-2d window %4d KB: %6.1f Mbit/s, new requests: %d of %d failed, median %d ms, p95 %d, max %d\n",
		*rate, *ring>>10, *n, *window>>10, speed, failed, failed+len(waits), at(0.5), at(0.95), at(1))
	if *verbose {
		fmt.Print(run("netstat", "-I", name, "-qq"))
		fmt.Print(run("ifconfig", "-v", name))
	}
	os.Exit(0)
}

func run(command ...string) string {
	out, err := exec.Command(command[0], command[1:]...).CombinedOutput()
	if err != nil {
		return fmt.Sprintf("%v: %v %s\n", command, err, out)
	}
	return string(out)
}

func serve(listener net.Listener) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go func() {
			defer conn.Close()
			kind := make([]byte, 1)
			if _, err := io.ReadFull(conn, kind); err != nil {
				return
			}
			if kind[0] == 'S' {
				conn.Write(make([]byte, 100))
				io.Copy(io.Discard, conn)
				return
			}
			for block := make([]byte, 64<<10); ; {
				if _, err := conn.Write(block); err != nil {
					return
				}
			}
		}()
	}
}

func openInterface() (fd int, name string, err error) {
	const control, nameOption = 2, 2 // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
	fd, err = unix.Socket(unix.AF_SYSTEM, unix.SOCK_DGRAM, control)
	if err != nil {
		return 0, "", err
	}
	var info unix.CtlInfo
	copy(info.Name[:], "com.apple.net.utun_control")
	if err = unix.IoctlCtlInfo(fd, &info); err != nil {
		return 0, "", err
	}
	if err = unix.Connect(fd, &unix.SockaddrCtl{ID: info.Id}); err != nil {
		return 0, "", err
	}
	name, err = unix.GetsockoptString(fd, control, nameOption)
	return fd, name, err
}

// The air: every packet arrives after the time that one way takes.

func send(link *channel.Endpoint, fd int, trip time.Duration) {
	type late struct {
		at time.Time
		b  []byte
	}
	queue := make(chan late, 65536)
	go func() {
		for p := range queue {
			time.Sleep(time.Until(p.at))
			unix.Write(fd, p.b)
		}
	}()
	for {
		packet := link.ReadContext(context.Background())
		queue <- late{time.Now().Add(trip), append([]byte{0, 0, 0, unix.AF_INET}, packet.ToView().AsSlice()...)}
		packet.DecRef()
	}
}

func receive(fd int, link *channel.Endpoint, trip time.Duration, rate float64) {
	type late struct {
		at time.Time
		b  []byte
	}
	queue := make(chan late, 65536)
	go func() {
		for p := range queue {
			time.Sleep(time.Until(p.at))
			packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(p.b)})
			link.InjectInbound(ipv4.ProtocolNumber, packet)
			packet.DecRef()
		}
	}()
	b := make([]byte, 65536)
	var free time.Time // when the radio has sent what it has taken
	for {
		n, err := unix.Read(fd, b)
		if err != nil {
			log.Fatal(err)
		}
		if rate > 0 {
			if now := time.Now(); free.Before(now.Add(-5 * time.Millisecond)) {
				free = now.Add(-5 * time.Millisecond)
			}
			free = free.Add(time.Duration(float64(n-4) * 8 / rate * 1000))
			time.Sleep(time.Until(free))
		}
		if n > 4 && b[3] == unix.AF_INET {
			queue <- late{time.Now().Add(trip), bytes.Clone(b[4:n])}
		}
	}
}
