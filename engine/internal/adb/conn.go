package adb

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"time"
)

const (
	cmdConnect  = 0x4e584e43 // CNXN
	cmdStartTLS = 0x534c5453 // STLS
	cmdOpen     = 0x4e45504f // OPEN
	cmdOkay     = 0x59414b4f // OKAY
	cmdClose    = 0x45534c43 // CLSE
	cmdWrite    = 0x45545257 // WRTE

	protocolVersion = 0x01000001 // 이 버전부터 체크섬을 쓰지 않는다.
	tlsVersion      = 0x01000000
	maxPayload      = 256 << 10
	headerSize      = 24
	localID         = 1
	loginTimeout    = 10 * time.Second
)

// ErrNotPaired는 adbd가 이 키를 모를 때 나온다. 다시 페어링해야 한다.
var ErrNotPaired = errors.New("adbd does not know this key")

type packet struct {
	command, arg0, arg1 uint32
	data                []byte
}

// Shell은 무선 디버깅 포트에 접속해 명령을 실행하고 끝날 때까지의 출력을 돌려준다.
func Shell(ctx context.Context, addr, command string, key *Key) (string, error) {
	var dialer net.Dialer
	raw, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return "", err
	}
	defer raw.Close()
	defer context.AfterFunc(ctx, func() { raw.Close() })()
	raw.SetDeadline(time.Now().Add(loginTimeout))
	conn, err := login(raw, key)
	if err != nil {
		return "", contextError(ctx, err)
	}
	raw.SetDeadline(time.Time{})
	output, err := run(conn, command)
	return output, contextError(ctx, err)
}

func contextError(ctx context.Context, err error) error {
	if err != nil && ctx.Err() != nil {
		return ctx.Err()
	}
	return err
}

// login은 평문으로 인사한 뒤 TLS로 올린다. adbd는 TLS 인증서의 키로 상대를 알아본다.
func login(raw net.Conn, key *Key) (io.ReadWriter, error) {
	if err := writePacket(raw, packet{cmdConnect, protocolVersion, maxPayload, []byte("host::\x00")}); err != nil {
		return nil, err
	}
	reply, err := readPacket(raw)
	if err != nil {
		return nil, err
	}
	if reply.command != cmdStartTLS {
		return nil, fmt.Errorf("adbd did not offer TLS (%#x)", reply.command)
	}
	if err := writePacket(raw, packet{command: cmdStartTLS, arg0: tlsVersion}); err != nil {
		return nil, err
	}
	conn := tls.Client(raw, key.tlsConfig())
	if err := conn.Handshake(); err != nil {
		return nil, err
	}
	// TLS 1.3에서는 서버가 우리 인증서를 거절해도 핸드셰이크가 아니라 첫 읽기에서 드러난다.
	if reply, err = readPacket(conn); err != nil {
		var alert tls.AlertError
		if errors.As(err, &alert) || errors.Is(err, io.EOF) || isReset(err) {
			return nil, ErrNotPaired
		}
		return nil, err
	}
	if reply.command != cmdConnect {
		return nil, fmt.Errorf("unexpected packet %#x after login", reply.command)
	}
	return conn, nil
}

func run(conn io.ReadWriter, command string) (string, error) {
	if err := writePacket(conn, packet{cmdOpen, localID, 0, []byte("shell:" + command + "\x00")}); err != nil {
		return "", err
	}
	var output strings.Builder
	for {
		p, err := readPacket(conn)
		if err != nil {
			return output.String(), err
		}
		switch p.command {
		case cmdOkay:
		case cmdWrite:
			output.Write(p.data)
			if err := writePacket(conn, packet{command: cmdOkay, arg0: localID, arg1: p.arg0}); err != nil {
				return output.String(), err
			}
		case cmdClose:
			if p.arg0 == 0 {
				return "", errors.New("adbd refused to open a shell")
			}
			return output.String(), nil
		default:
			return output.String(), fmt.Errorf("unexpected packet %#x", p.command)
		}
	}
}

func writePacket(w io.Writer, p packet) error {
	out := make([]byte, 0, headerSize+len(p.data))
	for _, field := range []uint32{p.command, p.arg0, p.arg1, uint32(len(p.data)), 0, ^p.command} {
		out = binary.LittleEndian.AppendUint32(out, field)
	}
	_, err := w.Write(append(out, p.data...))
	return err
}

func readPacket(r io.Reader) (packet, error) {
	var header [headerSize]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return packet{}, err
	}
	field := func(i int) uint32 { return binary.LittleEndian.Uint32(header[4*i:]) }
	p := packet{command: field(0), arg0: field(1), arg1: field(2)}
	if field(5) != ^p.command || field(3) > maxPayload {
		return packet{}, errors.New("malformed adb packet")
	}
	p.data = make([]byte, field(3))
	_, err := io.ReadFull(r, p.data)
	return p, err
}
