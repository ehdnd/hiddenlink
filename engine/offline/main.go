//go:build darwin

// Offline plays the tablet at the other end of a fake Ethernet cable. It has a
// network stack of its own, so that nothing takes a shortcut through the Mac.
package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

func say(format string, args ...any) {
	fmt.Println(time.Now().Format("15:04:05.000"), "[탭]", fmt.Sprintf(format, args...))
}

func openBPF(device string) (fd, size int) {
	for i := range 256 {
		var err error
		if fd, err = unix.Open(fmt.Sprintf("/dev/bpf%d", i), unix.O_RDWR, 0); err == nil {
			break
		} else if err != unix.EBUSY {
			log.Fatal(err)
		}
	}
	must := func(err error) {
		if err != nil {
			log.Fatal(err)
		}
	}
	_, err := syscall.SetBpfBuflen(fd, 1<<19)
	must(err)
	must(syscall.SetBpfInterface(fd, device))
	must(syscall.SetBpfImmediate(fd, 1))
	must(syscall.SetBpfHeadercmpl(fd, 1))
	must(syscall.SetBpfPromisc(fd, 1))
	must(unix.IoctlSetPointerInt(fd, unix.BIOCSSEESENT, 0))
	size, err = syscall.BpfBuflen(fd)
	must(err)
	return fd, size
}

func main() {
	device, server := os.Args[1], os.Args[2]
	seconds, _ := strconv.Atoi(os.Args[3])
	fd, size := openBPF(device)
	wire := channel.New(4096, 1514, tcpip.LinkAddress("\x02\x00\x00\x00\x00\x02"))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	s.CreateNIC(1, ethernet.New(wire))
	s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{
		Address: tcpip.AddrFrom4([4]byte{172, 20, 10, 2}), PrefixLen: 28}}, stack.AddressProperties{})
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	go func() {
		for {
			p := wire.ReadContext(context.Background())
			unix.Write(fd, p.ToView().AsSlice())
			p.DecRef()
		}
	}()
	go func() {
		b := make([]byte, size)
		for {
			n, err := unix.Read(fd, b)
			if err != nil {
				if err != unix.EINTR {
					time.Sleep(100 * time.Millisecond)
				}
				continue
			}
			for rest := b[:n]; len(rest) >= 18; {
				length, head := int(binary.LittleEndian.Uint32(rest[8:])), int(binary.LittleEndian.Uint16(rest[16:]))
				p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), rest[head:head+length]...))})
				wire.InjectInbound(0, p)
				p.DecRef()
				rest = rest[min(len(rest), (head+length+3)&^3):]
			}
		}
	}()

	host := netip.MustParseAddr(server).As4()
	own := os.Args[4] // where the targets are, in the Mac's own stack
	// open asks the server for a connection to one of the targets.
	open := func(port uint16) (*gonet.TCPConn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		c, err := gonet.DialContextTCP(ctx, s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(host), Port: 7890}, ipv4.ProtocolNumber)
		if err != nil {
			return nil, err
		}
		ip := netip.MustParseAddr(own).As4()
		request := append([]byte{5, 1, 2, 1, 3, 't', 'a', 'b', 6}, "123456"...)
		request = append(append(request, 5, 1, 0, 1), ip[:]...)
		c.Write(binary.BigEndian.AppendUint16(request, port))
		c.SetReadDeadline(time.Now().Add(5 * time.Second))
		var b [14]byte
		if _, err := io.ReadFull(c, b[:]); err != nil || b[5] != 0 {
			c.Close()
			return nil, fmt.Errorf("answer %v, %v", b, err)
		}
		c.SetReadDeadline(time.Time{})
		return c, nil
	}
	keep := func(name string, port uint16, use func(string, io.ReadWriteCloser)) {
		for i := 1; ; i++ {
			c, err := open(port)
			if err != nil {
				time.Sleep(time.Second)
				i--
				continue
			}
			name := fmt.Sprintf("%s %d", name, i)
			say("%s: 이어짐", name)
			use(name, stubborn{c})
			c.Close()
		}
	}
	uploads := 0
	go keep("내려받기", listen(own, func(c io.ReadWriteCloser) { count(c) }), check)
	go keep("올리기", listen(own, func(c io.ReadWriteCloser) { uploads++; check(fmt.Sprintf("올리기 %d", uploads), c) }), func(_ string, c io.ReadWriteCloser) { count(c) })
	time.Sleep(time.Duration(seconds) * time.Second)
}

// stubborn writes again when there was no way for a moment, as the kernel of a tablet does.
type stubborn struct{ io.ReadWriteCloser }

func (c stubborn) Write(b []byte) (int, error) {
	n, err := c.ReadWriteCloser.Write(b)
	for err != nil && strings.Contains(err.Error(), "host") {
		time.Sleep(200 * time.Millisecond)
		var more int
		more, err = c.ReadWriteCloser.Write(b[n:])
		n += more
	}
	return n, err
}

func listen(own string, serve func(io.ReadWriteCloser)) uint16 {
	l, err := net.Listen("tcp4", own+":0")
	if err != nil {
		log.Fatal(err)
	}
	go func() {
		for {
			if c, err := l.Accept(); err == nil {
				go func() { serve(c); c.Close() }()
			}
		}
	}()
	return netip.MustParseAddrPort(l.Addr().String()).Port()
}

// count sends 0, 1, 2 and so on, about 1.6 MB/s.
func count(c io.Writer) {
	for n := uint64(0); ; {
		b := make([]byte, 0, 16<<10)
		for range cap(b) / 8 {
			b = binary.LittleEndian.AppendUint64(b, n)
			n++
		}
		if _, err := c.Write(b); err != nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// check reads the numbers and tells how long nothing came.
func check(name string, c io.ReadWriteCloser) {
	last, in := time.Now(), bufio.NewReaderSize(c, 1<<16)
	for n := uint64(0); ; n++ {
		var b [8]byte
		if _, err := io.ReadFull(in, b[:]); err != nil {
			say("%s: 끊김 %v, %.1f MB까지 받음", name, err, float64(n)/125000)
			return
		}
		if got := binary.LittleEndian.Uint64(b[:]); got != n {
			say("%s: 내용이 틀림", name)
			return
		}
		if gap := time.Since(last); gap > time.Second {
			say("%s: %.1f초 멎었다가 이어짐", name, gap.Seconds())
		}
		last = time.Now()
	}
}
