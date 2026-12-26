// Package adb는 탭 자신의 무선 디버깅(adbd)에 접속한다. 여섯 자리 코드로 한 번 페어링하면
// 그 뒤로는 저장한 키만으로 셸 명령을 실행할 수 있다.
package adb

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"io/fs"
	"math/big"
	"os"
	"slices"
	"time"
)

const (
	keyBits = 2048
	// 무선 디버깅 화면의 '페어링된 기기' 목록에 이 이름으로 보인다.
	keyName = "hiddenlink"
)

// Key는 adbd가 페어링할 때 기억하는 신원이다.
type Key struct {
	private *rsa.PrivateKey
	cert    tls.Certificate
}

// LoadKey는 path의 키를 읽는다. 없거나 망가졌으면 새로 만들어 저장한다. 새 키는 페어링부터 해야 한다.
func LoadKey(path string) (*Key, error) {
	raw, err := os.ReadFile(path)
	if err == nil {
		if block, _ := pem.Decode(raw); block != nil {
			if private, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
				return newKey(private)
			}
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	return createKey(path)
}

func createKey(path string) (*Key, error) {
	private, err := rsa.GenerateKey(rand.Reader, keyBits)
	if err != nil {
		return nil, err
	}
	block := pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(private)}
	// 쓰다가 끊겨도 반쪽짜리 키가 남지 않게 다 쓴 뒤에 이름을 바꾼다.
	partial := path + ".new"
	if err := os.WriteFile(partial, pem.EncodeToMemory(&block), 0o600); err != nil {
		return nil, err
	}
	if err := os.Rename(partial, path); err != nil {
		return nil, err
	}
	return newKey(private)
}

func newKey(private *rsa.PrivateKey) (*Key, error) {
	subject := pkix.Name{Country: []string{"US"}, Organization: []string{"Android"}, CommonName: "Adb"}
	template := x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               subject,
		NotBefore:             time.Unix(0, 0),
		NotAfter:              time.Date(2100, 1, 1, 0, 0, 0, 0, time.UTC),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, &private.PublicKey, private)
	if err != nil {
		return nil, err
	}
	return &Key{private: private, cert: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: private}}, nil
}

// tlsConfig는 서버 인증서를 검증하지 않는다. adbd의 인증서는 자체 서명이고, 상대는 항상 이 탭의 루프백이다.
// 페어링 때는 코드가, 그 뒤에는 저장된 키가 서로를 확인한다.
func (k *Key) tlsConfig() *tls.Config {
	return &tls.Config{
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true,
		// adbd는 자기가 아는 키의 목록을 CA 이름으로 보낸다. 목록과 상관없이 항상 이 키를 낸다.
		GetClientCertificate: func(*tls.CertificateRequestInfo) (*tls.Certificate, error) {
			return &k.cert, nil
		},
	}
}

// publicKey는 adb_keys 파일에 쓰이는 형식의 공개 키다.
func (k *Key) publicKey() string {
	n := k.private.N
	word := new(big.Int).Lsh(big.NewInt(1), 32)
	inverse := new(big.Int).ModInverse(new(big.Int).Mod(n, word), word)
	n0inv := new(big.Int).Sub(word, inverse)
	rr := new(big.Int).Exp(big.NewInt(2), big.NewInt(2*keyBits), n)

	var out []byte
	out = binary.LittleEndian.AppendUint32(out, keyBits/32)
	out = binary.LittleEndian.AppendUint32(out, uint32(n0inv.Uint64()))
	out = append(out, littleEndian(n)...)
	out = append(out, littleEndian(rr)...)
	out = binary.LittleEndian.AppendUint32(out, uint32(k.private.E))
	return base64.StdEncoding.EncodeToString(out) + " " + keyName
}

func littleEndian(n *big.Int) []byte {
	out := n.FillBytes(make([]byte, keyBits/8))
	slices.Reverse(out)
	return out
}
