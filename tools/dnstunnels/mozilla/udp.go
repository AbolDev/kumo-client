package mozilla

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"strconv"
	"sync"

	"golang.org/x/net/http2/hpack"
)

// A UDP flow through the proxy: CONNECT-UDP (RFC 9298) over HTTP/2. The request is an extended CONNECT (RFC 8441) whose path
// names the destination; its stream then carries capsules (RFC 9297), and each packet is the payload of a DATAGRAM capsule
// with the context 0.

// maxCapsule bounds a capsule: a UDP packet and the number of its context.
const maxCapsule = 65535 + 16

// UDPConn is the packets of one destination, both ways.
type UDPConn struct {
	s  *stream
	br *bufio.Reader

	wmu sync.Mutex
}

// DialUDP opens a flow to host:port through the proxy.
func (cl *Client) DialUDP(ctx context.Context, host string, port int) (*UDPConn, error) {
	if !UDPPortAllowed(port) {
		return nil, errors.New("the proxy of Mozilla does not carry UDP to this port")
	}
	path := "/.well-known/masque/udp/" + pathSegment(host) + "/" + pathSegment(strconv.Itoa(port)) + "/"
	s, err := cl.open(ctx, cl.udp, func(token string) []hpack.HeaderField {
		return []hpack.HeaderField{
			{Name: ":method", Value: "CONNECT"},
			{Name: ":protocol", Value: "connect-udp"},
			{Name: ":scheme", Value: "https"},
			{Name: ":authority", Value: cl.authority()},
			{Name: ":path", Value: path},
			{Name: "capsule-protocol", Value: "?1"},
			{Name: "proxy-authorization", Value: "Bearer " + token, Sensitive: true},
			{Name: "user-agent", Value: cl.cfg.UserAgent},
		}
	})
	if err != nil {
		return nil, err
	}
	return &UDPConn{s: s, br: bufio.NewReaderSize(s, 4096)}, nil
}

// pathSegment percent-encodes everything but the unreserved characters of RFC 3986.
func pathSegment(s string) string {
	const hex = "0123456789ABCDEF"
	var b []byte
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case 'a' <= c && c <= 'z', 'A' <= c && c <= 'Z', '0' <= c && c <= '9', c == '-', c == '.', c == '_', c == '~':
			b = append(b, c)
		default:
			b = append(b, '%', hex[c>>4], hex[c&15])
		}
	}
	return string(b)
}

// WritePacket sends one packet.
func (u *UDPConn) WritePacket(p []byte) error {
	capsule := appendVarint(make([]byte, 0, len(p)+8), 0) // the type: DATAGRAM
	capsule = appendVarint(capsule, uint64(len(p)+1))
	capsule = append(capsule, 0) // the context: 0
	capsule = append(capsule, p...)
	u.wmu.Lock()
	defer u.wmu.Unlock()
	_, err := u.s.Write(capsule)
	return err
}

// ReadPacket waits for the next packet; capsules of other kinds are skipped.
func (u *UDPConn) ReadPacket() ([]byte, error) {
	for {
		kind, err := readVarint(u.br)
		if err != nil {
			return nil, err
		}
		size, err := readVarint(u.br)
		if err != nil {
			return nil, err
		}
		if size > maxCapsule {
			return nil, errors.New("a capsule is too large")
		}
		body := make([]byte, size)
		if _, err := io.ReadFull(u.br, body); err != nil {
			return nil, err
		}
		if kind != 0 || len(body) == 0 {
			continue
		}
		ctxID, n := parseVarint(body)
		if n == 0 || ctxID != 0 {
			continue
		}
		return body[n:], nil
	}
}

func (u *UDPConn) Close() error { return u.s.Close() }

func (u *UDPConn) LocalAddr() net.Addr { return u.s.LocalAddr() }

// appendVarint appends v as a variable-length integer of QUIC (RFC 9000, 16).
func appendVarint(b []byte, v uint64) []byte {
	switch {
	case v < 1<<6:
		return append(b, byte(v))
	case v < 1<<14:
		return append(b, 0x40|byte(v>>8), byte(v))
	case v < 1<<30:
		return append(b, 0x80|byte(v>>24), byte(v>>16), byte(v>>8), byte(v))
	default:
		return append(b, 0xc0|byte(v>>56), byte(v>>48), byte(v>>40), byte(v>>32), byte(v>>24), byte(v>>16), byte(v>>8), byte(v))
	}
}

// parseVarint reads one from the start of b: its value and its length (0 when b is too short).
func parseVarint(b []byte) (uint64, int) {
	if len(b) == 0 {
		return 0, 0
	}
	n := 1 << (b[0] >> 6)
	if len(b) < n {
		return 0, 0
	}
	v := uint64(b[0] & 0x3f)
	for i := 1; i < n; i++ {
		v = v<<8 | uint64(b[i])
	}
	return v, n
}

func readVarint(r io.ByteReader) (uint64, error) {
	first, err := r.ReadByte()
	if err != nil {
		return 0, err
	}
	n := 1 << (first >> 6)
	v := uint64(first & 0x3f)
	for i := 1; i < n; i++ {
		b, err := r.ReadByte()
		if err != nil {
			return 0, err
		}
		v = v<<8 | uint64(b)
	}
	return v, nil
}
