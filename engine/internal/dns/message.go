// Package dns has just enough DNS to forward queries, to probe resolvers and to
// say that something went wrong.
package dns

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"slices"
	"strings"
)

const (
	headerSize = 12
	plainLimit = 512 // largest answer over UDP for clients without EDNS
	typeOPT    = 41

	flagResponse  = 0x80 // in byte 2
	flagTruncated = 0x02
	flagRecursion = 0x01
	flagAvailable = 0x80 // recursion available, in byte 3
	serverFailure = 2
	noSuchName    = 3
	codeMask      = 0x0f // in byte 3
)

// NewID returns an unpredictable message ID.
func NewID() uint16 {
	var b [2]byte
	rand.Read(b[:])
	return binary.BigEndian.Uint16(b[:])
}

// Query builds a question for the IPv4 address of name.
func Query(name string) []byte {
	b := binary.BigEndian.AppendUint16(nil, NewID())
	b = append(b, flagRecursion, 0, 0, 1, 0, 0, 0, 0, 0, 0)
	for label := range strings.SplitSeq(name, ".") {
		b = append(b, byte(len(label)))
		b = append(b, label...)
	}
	return append(b, 0, 0, 1, 0, 1) // the root, type A, class IN
}

// IsQuery reports whether msg is a question we can forward.
func IsQuery(msg []byte) bool {
	_, ok := questionEnd(msg)
	return ok && msg[2]&flagResponse == 0
}

// Answers reports whether msg is a response to query.
func Answers(msg, query []byte) bool {
	end, ok := questionEnd(query)
	if !ok || len(msg) < end || msg[2]&flagResponse == 0 {
		return false
	}
	name := end - 4 // type and class follow
	return bytes.Equal(msg[:2], query[:2]) &&
		bytes.Equal(msg[4:6], query[4:6]) &&
		equalNames(msg[headerSize:name], query[headerSize:name]) &&
		bytes.Equal(msg[name:end], query[name:end])
}

// IsUseful reports whether a response says something about the name, and not only
// that the server cannot or does not want to answer.
func IsUseful(msg []byte) bool {
	return len(msg) >= headerSize && (msg[3]&codeMask == 0 || msg[3]&codeMask == noSuchName)
}

// ServFail is the answer when no resolver can be reached.
func ServFail(query []byte) []byte {
	return emptyAnswer(query, 0, serverFailure)
}

// Fit returns the answer if the client of query can take it over UDP, and
// otherwise one that makes the client ask again over TCP.
func Fit(answer, query []byte) []byte {
	if len(answer) <= sizeLimit(query) {
		return answer
	}
	return emptyAnswer(query, flagTruncated, 0)
}

func emptyAnswer(query []byte, flag, code byte) []byte {
	end, _ := questionEnd(query)
	b := bytes.Clone(query[:end])
	const opcode = 0x78
	b[2] = flagResponse | b[2]&(opcode|flagRecursion) | flag
	b[3] = flagAvailable | code
	clear(b[6:headerSize]) // no records
	return b
}

// sizeLimit returns the largest answer that the client accepts over UDP. With
// EDNS it says so in the class field of an additional OPT record.
func sizeLimit(query []byte) int {
	i, ok := questionEnd(query)
	records := binary.BigEndian.Uint16(query[6:]) + binary.BigEndian.Uint16(query[8:]) + binary.BigEndian.Uint16(query[10:])
	for ; ok && records > 0; records-- {
		if i, ok = nameEnd(query, i); !ok || len(query) < i+10 {
			break
		}
		if binary.BigEndian.Uint16(query[i:]) == typeOPT {
			return max(plainLimit, int(binary.BigEndian.Uint16(query[i+2:])))
		}
		i += 10 + int(binary.BigEndian.Uint16(query[i+8:]))
	}
	return plainLimit
}

// questionEnd returns the offset behind the question. ok is false for damaged
// messages and for those without exactly one question.
func questionEnd(msg []byte) (end int, ok bool) {
	if len(msg) < headerSize || binary.BigEndian.Uint16(msg[4:]) != 1 {
		return 0, false
	}
	i, ok := nameEnd(msg, headerSize)
	if !ok || len(msg) < i+4 {
		return 0, false
	}
	return i + 4, true
}

func nameEnd(msg []byte, i int) (end int, ok bool) {
	for i < len(msg) {
		switch size := int(msg[i]); {
		case size == 0:
			return i + 1, true
		case size >= 0xc0: // a pointer to the rest of the name
			return i + 2, true
		case size > 63:
			return 0, false
		default:
			i += 1 + size
		}
	}
	return 0, false
}

// equalNames ignores the case of ASCII letters. The lengths in front of the
// labels are smaller than any letter.
func equalNames(a, b []byte) bool {
	lower := func(c byte) byte {
		if 'A' <= c && c <= 'Z' {
			return c + 'a' - 'A'
		}
		return c
	}
	return slices.EqualFunc(a, b, func(x, y byte) bool { return lower(x) == lower(y) })
}
