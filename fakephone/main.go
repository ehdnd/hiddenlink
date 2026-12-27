// Command fakephone stands in for the iPhone app on the far side of a virtual AirDrop link: it answers Bonjour questions
// for _hiddenlink._tcp, serves the experiment's rules on ports 7898 and 7899, connects to a tablet that announces its TCP
// service, and pours UDP into one that announces its UDP service.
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

// enter connects to the tablet. A fresh interface has no usable address for a second or two, so it tries again.
func enter(tablet string) {
	for i := 0; i < 5; i++ {
		c, err := net.DialTimeout("tcp6", tablet, 5*time.Second)
		if err == nil {
			fmt.Println("phone: entered the tablet")
			respond(c)
			return
		}
		fmt.Println("phone: entering the tablet:", err)
		time.Sleep(time.Second)
	}
}

// flood sends 5, 20 and 60 Mbit/s for two seconds each. The first byte of a datagram tells which.
func flood(tablet string) {
	u, err := net.Dial("udp6", tablet)
	if err != nil {
		fmt.Println("phone: flood:", err)
		return
	}
	defer u.Close()
	data, sent, refused := make([]byte, 1200), 0, 0
	for step, mbits := range []int{5, 20, 60} {
		data[0] = byte(step + 1)
		for start, bytes := time.Now(), 0; time.Since(start) < 2*time.Second; time.Sleep(time.Millisecond) {
			for due := int(time.Since(start).Seconds() * float64(mbits) * 1e6 / 8); bytes < due; bytes += len(data) {
				if _, err := u.Write(data); err != nil {
					refused++
				}
				sent += len(data)
			}
		}
	}
	fmt.Println("phone: poured", sent, "bytes, refused", refused)
}

// everyone counts what the tablet sends to multicast groups and answers the tablet alone, like LabShout.swift.
func everyone(nif *net.Interface) {
	c, err := net.ListenMulticastUDP("udp6", nif, &net.UDPAddr{IP: net.ParseIP("ff12::686c"), Port: 7899, Zone: nif.Name})
	if err != nil {
		fmt.Println("phone: everyone:", err)
		return
	}
	defer c.Close()
	c.SetReadBuffer(4 << 20)
	var counts [3]uint32
	buf := make([]byte, 2048)
	for {
		if _, err := net.InterfaceByIndex(nif.Index); err != nil {
			return
		}
		c.SetReadDeadline(time.Now().Add(time.Second))
		n, from, err := c.ReadFromUDP(buf)
		if err != nil {
			continue
		}
		if n == 2 && (buf[0] == 'Q' || buf[0] == 'Z') {
			answer := []byte{'A', buf[1]}
			for _, count := range counts {
				answer = binary.BigEndian.AppendUint32(answer, count)
			}
			c.WriteToUDP(answer, from)
			if buf[0] == 'Z' {
				fmt.Println("phone: starts over, had", counts)
				counts = [3]uint32{}
			}
		} else if n > 2 && buf[0] >= 1 && buf[0] <= 3 {
			counts[buf[0]-1] += uint32(n)
		}
	}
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
		go everyone(nif)
		entered, flooded, answers := false, false, 0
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
				continue
			}
			tablet := fmt.Sprintf("[%s%%%s]:7897", from.IP, name)
			if n > 12 && buf[2]&0x80 != 0 && strings.Contains(text, "\x0f_hiddenlink-tab\x04_tcp") && !entered {
				entered = true
				fmt.Println("phone: found the tablet after", answers, "answers")
				go enter(tablet)
			}
			if n > 12 && buf[2]&0x80 != 0 && strings.Contains(text, "\x0f_hiddenlink-tab\x04_udp") && !flooded {
				flooded = true
				go flood(tablet)
			}
		}
		c.Close()
		fmt.Println("phone: link is gone")
	}
}
