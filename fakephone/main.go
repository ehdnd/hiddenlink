// Command fakephone stands in for the iPhone app on the far side of a virtual AirDrop link: it answers Bonjour questions
// for _hiddenlink._tcp, serves the experiment's rules on ports 7898 and 7899, and connects to a tablet that announces itself.
package main

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"time"
)

func pattern(i uint32) byte { return byte(i*31 + i>>8) }

func respond(c net.Conn) {
	defer c.Close()
	in := bufio.NewReaderSize(c, 65536)
	size := func() uint32 { var b [4]byte; io.ReadFull(in, b[:]); return binary.BigEndian.Uint32(b[:]) }
	for {
		kind, err := in.ReadByte()
		if err != nil {
			fmt.Println("phone: closed", c.RemoteAddr() != nil, err)
			return
		}
		switch kind {
		case 'E':
			b, _ := in.ReadByte()
			c.Write([]byte{b})
		case 'D':
			n, out := size(), bufio.NewWriterSize(c, 65536)
			for i := uint32(0); i < n; i++ {
				out.WriteByte(pattern(i))
			}
			out.Flush()
		case 'U':
			n, wrong := size(), uint32(0xffffffff)
			for i := uint32(0); i < n; i++ {
				if b, _ := in.ReadByte(); b != pattern(i) && wrong == 0xffffffff {
					wrong = i
				}
			}
			c.Write(binary.BigEndian.AppendUint32([]byte{'K'}, wrong))
		default:
			fmt.Println("phone: unknown command", kind)
			return
		}
	}
}

func serve(port int) {
	l, err := net.Listen("tcp6", fmt.Sprintf("[::]:%d", port))
	if err != nil {
		panic(err)
	}
	for {
		c, err := l.Accept()
		if err != nil {
			panic(err)
		}
		fmt.Println("phone: accepted on", port)
		go respond(c)
	}
}

func labels(name string) (b []byte) {
	for _, l := range strings.Split(name, ".") {
		b = append(append(b, byte(len(l))), l...)
	}
	return append(b, 0)
}

func answer(own net.IP) []byte {
	b := []byte{0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 2}
	record := func(name string, kind uint16, data []byte) {
		b = binary.BigEndian.AppendUint16(append(b, labels(name)...), kind)
		b = binary.BigEndian.AppendUint32(binary.BigEndian.AppendUint16(b, 1), 120)
		b = append(binary.BigEndian.AppendUint16(b, uint16(len(data))), data...)
	}
	record("_hiddenlink._tcp.local", 12, labels("HiddenLink._hiddenlink._tcp.local"))
	record("HiddenLink._hiddenlink._tcp.local", 33, append([]byte{0, 0, 0, 0, 0x1e, 0xda}, labels("phone.local")...))
	record("phone.local", 28, own.To16())
	return b
}

func main() {
	name := os.Args[1]
	go serve(7898)
	go serve(7899)
	for {
		nif, err := net.InterfaceByName(name)
		if err != nil {
			time.Sleep(200 * time.Millisecond)
			continue
		}
		addrs, _ := nif.Addrs()
		var own net.IP
		for _, a := range addrs {
			if ip, _, _ := net.ParseCIDR(a.String()); ip.IsLinkLocalUnicast() {
				own = ip
			}
		}
		if own == nil {
			time.Sleep(200 * time.Millisecond)
			continue
		}
		fmt.Println("phone: link is up")
		group := &net.UDPAddr{IP: net.ParseIP("ff02::fb"), Port: 5353, Zone: name}
		c, err := net.ListenMulticastUDP("udp6", nif, group)
		if err != nil {
			fmt.Println("phone:", err)
			time.Sleep(time.Second)
			continue
		}
		visited, answers := false, 0
		buf := make([]byte, 9000)
		for {
			if _, err := net.InterfaceByIndex(nif.Index); err != nil {
				break
			}
			c.SetReadDeadline(time.Now().Add(time.Second))
			n, from, err := c.ReadFromUDP(buf)
			if err != nil {
				continue
			}
			text := string(buf[:n])
			if n > 12 && buf[2]&0x80 == 0 && strings.Contains(text, "\x0b_hiddenlink\x04_tcp") {
				to := group
				if buf[n-2]&0x80 != 0 || from.Port != 5353 { // wants a direct answer
					to = from
				}
				if _, err := c.WriteToUDP(answer(own), to); err != nil {
					fmt.Println("phone:", err)
				}
				answers++
			} else if n > 12 && buf[2]&0x80 != 0 && strings.Contains(text, "\x0f_hiddenlink-tab\x04_tcp") && !visited {
				visited = true
				fmt.Println("phone: found the tablet after", answers, "answers")
				go func(ip net.IP) {
					u, err := net.DialUDP("udp6", nil, &net.UDPAddr{IP: ip, Port: 7897, Zone: name})
					if err == nil {
						for i := 0; i < 2000; i++ {
							u.Write(make([]byte, 1200))
							time.Sleep(time.Millisecond)
						}
						u.Close()
					}
					t, err := net.DialTimeout("tcp6", fmt.Sprintf("[%s%%%s]:7897", ip, name), 5*time.Second)
					fmt.Println("phone: entering the tablet:", err)
					if err == nil {
						respond(t)
					}
				}(from.IP)
			}
		}
		c.Close()
		fmt.Println("phone: link is gone")
	}
}
