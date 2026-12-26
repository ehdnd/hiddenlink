package adb

import (
	"crypto/rand"
	"crypto/sha512"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"math/big"
	"slices"

	"filippo.io/edwards25519"
)

// BoringSSL의 SPAKE2(Ed25519)와 바이트 단위로 같은 구현. 표준 문서의 SPAKE2와는 다르다.
// 두 점은 "edwards25519 point generation seed (M)", "... (N)"의 SHA-256에서 나온다.
var (
	pointM = mustPoint("5ada7e4bf6ddd9adb6626d32131c6b5c51a1e347a3478f53cfcf441b88eed12e")
	pointN = mustPoint("10e3df0ae37d8e7a99b5fe74b44672103dbddcbd06af680d71329a11693bc778")
	// Ed25519 점들의 소수 위수.
	groupOrder, _ = new(big.Int).SetString("7237005577332262213973186563042994240857116359379907606001950938285454250989", 10)
)

// 이름에는 끝의 NUL까지 들어간다.
const (
	clientName = "adb pair client\x00"
	serverName = "adb pair server\x00"
)

type spake2 struct {
	client       bool
	passwordHash [sha512.Size]byte
	password     *edwards25519.Scalar // 실제 비밀번호 스칼라의 1/8
	private      *edwards25519.Scalar // 실제 비밀 스칼라의 1/8
	message      []byte
}

func newSpake2(client bool, password []byte) (*spake2, error) {
	var seed [64]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, err
	}
	private, err := edwards25519.NewScalar().SetUniformBytes(seed[:])
	if err != nil {
		return nil, err
	}
	s := &spake2{client: client, passwordHash: sha512.Sum512(password), private: private}
	if s.password, err = passwordScalar(s.passwordHash[:]); err != nil {
		return nil, err
	}
	public := edwards25519.NewIdentityPoint().ScalarBaseMult(private)
	public.MultByCofactor(public)
	s.message = public.Add(public, s.mask(client)).Bytes()
	return s, nil
}

// passwordScalar는 해시를 위수로 나눈 나머지에 위수의 배수를 더해 8의 배수로 만든 값의 1/8이다.
func passwordScalar(hash []byte) (*edwards25519.Scalar, error) {
	little := slices.Clone(hash)
	slices.Reverse(little)
	w := new(big.Int).Mod(new(big.Int).SetBytes(little), groupOrder)
	order := new(big.Int).Set(groupOrder)
	for bit := range 3 {
		if w.Bit(bit) == 1 {
			w.Add(w, order)
		}
		order.Lsh(order, 1)
	}
	w.Rsh(w, 3)
	encoded := w.FillBytes(make([]byte, 32))
	slices.Reverse(encoded)
	return edwards25519.NewScalar().SetCanonicalBytes(encoded)
}

func (s *spake2) mask(ofClient bool) *edwards25519.Point {
	point := pointN
	if ofClient {
		point = pointM
	}
	mask := edwards25519.NewIdentityPoint().ScalarMult(s.password, point)
	return mask.MultByCofactor(mask)
}

// key는 상대의 메시지로 64바이트 공유 키를 만든다. 비밀번호가 달라도 오류 없이 다른 키가 나온다.
func (s *spake2) key(peer []byte) ([]byte, error) {
	point, err := edwards25519.NewIdentityPoint().SetBytes(peer)
	if err != nil {
		return nil, errors.New("invalid pairing message")
	}
	point.Subtract(point, s.mask(!s.client))
	shared := edwards25519.NewIdentityPoint().ScalarMult(s.private, point)
	shared.MultByCofactor(shared)

	first, second := s.message, peer
	if !s.client {
		first, second = peer, s.message
	}
	hash := sha512.New()
	for _, part := range [][]byte{
		[]byte(clientName), []byte(serverName), first, second, shared.Bytes(), s.passwordHash[:],
	} {
		hash.Write(binary.LittleEndian.AppendUint64(nil, uint64(len(part))))
		hash.Write(part)
	}
	return hash.Sum(nil), nil
}

func mustPoint(encoded string) *edwards25519.Point {
	raw, err := hex.DecodeString(encoded)
	if err != nil {
		panic(err)
	}
	point, err := edwards25519.NewIdentityPoint().SetBytes(raw)
	if err != nil {
		panic(err)
	}
	return point
}
