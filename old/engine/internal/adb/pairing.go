package adb

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"time"
)

const (
	pairingVersion = 1
	typeSpake2     = 0
	typePeerInfo   = 1
	peerInfoSize   = 8192
	peerInfoRSAKey = 0
	exporterLabel  = "adb-label\x00"
	pairingTimeout = 10 * time.Second
)

// ErrWrongCode는 페어링 코드가 틀렸을 때 나온다.
var ErrWrongCode = errors.New("wrong pairing code")

// Pair는 '페어링 코드로 기기 페어링' 창이 열려 있는 동안 addr의 페어링 서버에 키를 등록한다.
func Pair(ctx context.Context, addr, code string, key *Key) error {
	ctx, cancel := context.WithTimeout(ctx, pairingTimeout)
	defer cancel()
	dialer := tls.Dialer{Config: key.tlsConfig()}
	raw, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return err
	}
	defer raw.Close()
	defer context.AfterFunc(ctx, func() { raw.Close() })()
	conn := raw.(*tls.Conn)
	channel, err := agreeOnKey(conn, code, true)
	if err != nil {
		return err
	}
	info := make([]byte, peerInfoSize)
	info[0] = peerInfoRSAKey
	copy(info[1:], key.publicKey())
	if err := writePairing(conn, typePeerInfo, channel.seal(info)); err != nil {
		return err
	}
	// 코드가 틀리면 adbd는 우리 정보를 풀지 못하고 연결을 끊는다.
	reply, err := readPairing(conn, typePeerInfo)
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || isReset(err) {
		return ErrWrongCode
	} else if err != nil {
		return err
	}
	if _, err := channel.open(reply); err != nil {
		return ErrWrongCode
	}
	return nil
}

func isReset(err error) bool {
	var op *net.OpError
	return errors.As(err, &op) && !op.Timeout()
}

// agreeOnKey는 코드와 이 TLS 연결에만 있는 값으로 SPAKE2를 하고 암호 채널을 만든다.
func agreeOnKey(conn *tls.Conn, code string, client bool) (*sealedChannel, error) {
	state := conn.ConnectionState()
	bound, err := state.ExportKeyingMaterial(exporterLabel, nil, 64)
	if err != nil {
		return nil, err
	}
	exchange, err := newSpake2(client, append([]byte(code), bound...))
	if err != nil {
		return nil, err
	}
	if err := writePairing(conn, typeSpake2, exchange.message); err != nil {
		return nil, err
	}
	peer, err := readPairing(conn, typeSpake2)
	if err != nil {
		return nil, err
	}
	secret, err := exchange.key(peer)
	if err != nil {
		return nil, err
	}
	return newSealedChannel(secret)
}

func writePairing(w io.Writer, kind byte, payload []byte) error {
	packet := binary.BigEndian.AppendUint32([]byte{pairingVersion, kind}, uint32(len(payload)))
	_, err := w.Write(append(packet, payload...))
	return err
}

func readPairing(r io.Reader, kind byte) ([]byte, error) {
	var header [6]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(header[2:])
	if header[0] != pairingVersion || header[1] != kind || size == 0 || size > 2*peerInfoSize {
		return nil, fmt.Errorf("unexpected pairing packet % x", header)
	}
	payload := make([]byte, size)
	_, err := io.ReadFull(r, payload)
	return payload, err
}

type sealedChannel struct {
	aead       cipher.AEAD
	sent, read uint64
}

func newSealedChannel(secret []byte) (*sealedChannel, error) {
	key, err := hkdf.Key(sha256.New, secret, nil, "adb pairing_auth aes-128-gcm key", 16)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	return &sealedChannel{aead: aead}, err
}

func (c *sealedChannel) seal(plain []byte) []byte {
	out := c.aead.Seal(nil, c.nonce(c.sent), plain, nil)
	c.sent++
	return out
}

func (c *sealedChannel) open(sealed []byte) ([]byte, error) {
	out, err := c.aead.Open(nil, c.nonce(c.read), sealed, nil)
	c.read++
	return out, err
}

func (c *sealedChannel) nonce(sequence uint64) []byte {
	return append(binary.LittleEndian.AppendUint64(nil, sequence), 0, 0, 0, 0)
}
