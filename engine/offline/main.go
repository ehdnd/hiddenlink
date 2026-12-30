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
	"net/netip"
	"os"
	"strconv"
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
	dial := func(port uint16) *gonet.TCPConn {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		c, err := gonet.DialContextTCP(ctx, s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(host), Port: port}, ipv4.ProtocolNumber)
		if err != nil {
			say("접속 못 함 %d: %v", port, err)
			return nil
		}
		return c
	}
	keep := func(name string, once func(string)) {
		for i := 1; ; i++ {
			once(fmt.Sprintf("%s %d", name, i))
			time.Sleep(time.Second)
		}
	}
	go keep("주고받기", func(name string) { talk(name, dial(8001)) })
	go keep("내려받기", func(name string) { download(name, dial(8002)) })
	time.Sleep(time.Duration(seconds) * time.Second)
}

// watchGap tells how long nothing came.
func watchGap(name string, last *time.Time) {
	if gap := time.Since(*last); gap > time.Second {
		say("%s: %.1f초 멎었다가 이어짐", name, gap.Seconds())
	}
	*last = time.Now()
}

func talk(name string, c *gonet.TCPConn) {
	if c == nil {
		return
	}
	defer c.Close()
	say("%s: 이어짐", name)
	go func() {
		for i := 0; ; i++ {
			if _, err := fmt.Fprintf(c, "%d\n", i); err != nil {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()
	last, lines := time.Now(), bufio.NewScanner(c)
	i := 0
	for ; lines.Scan(); i++ {
		if lines.Text() != strconv.Itoa(i) {
			say("%s: 순서가 틀림 %q, 기다린 것은 %d", name, lines.Text(), i)
			return
		}
		watchGap(name, &last)
	}
	say("%s: 끊김 %v, %d번까지 받음", name, lines.Err(), i)
}

func download(name string, c *gonet.TCPConn) {
	if c == nil {
		return
	}
	defer c.Close()
	say("%s: 이어짐", name)
	last, in, n := time.Now(), bufio.NewReaderSize(c, 1<<16), uint64(0)
	for {
		var b [8]byte
		if _, err := io.ReadFull(in, b[:]); err != nil {
			say("%s: 끊김 %v, %d바이트까지 받음", name, err, n*8)
			return
		}
		if got := binary.LittleEndian.Uint64(b[:]); got != n {
			say("%s: 내용이 틀림", name)
			return
		}
		n++
		watchGap(name, &last)
	}
}
