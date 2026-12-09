package main

import (
	"context"
	"errors"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"kumodns/mozilla"
)

// The mode "mozilla": the proxy of Mozilla's Firefox VPN. TCP goes through it as CONNECT streams shared by a few HTTP/2 connections,
// and UDP (QUIC, calls) as CONNECT-UDP flows (see mozilla/). The pass is read again from [pass_file] whenever it changes.

type mozillaSpec struct {
	Host     string `json:"host"`
	Port     int    `json:"port"`
	Pass     string `json:"pass"`
	PassFile string `json:"pass_file"` // the app writes a renewed pass here
	UA       string `json:"ua"`
	Frag     bool   `json:"frag"` // the hello of TLS in two records, sent apart
	H2       bool   `json:"h2"`   // HTTP/2 to the proxy (off: TCP as HTTP/1.1 CONNECT, no UDP)
}

// mozClient is the client of the mode "mozilla" (nil in the other modes), which also carries the UDP of SOCKS5 associations.
var mozClient *mozilla.Client

func startMozilla(c *config) (dialFunc, func(), error) {
	m := c.Mozilla
	if m == nil || m.Host == "" {
		return nil, nil, errors.New("no proxy of Mozilla in the configuration")
	}
	mozilla.Logf = logf
	cfg := mozilla.Config{Host: m.Host, Port: m.Port, Pass: m.Pass, PassFile: m.PassFile, UserAgent: m.UA, Frag: m.Frag, HTTP1Only: !m.H2}
	if upstream != nil {
		cfg.Dial = dialNet // through the servers before this one in a chain
	}
	cl, err := mozilla.New(cfg)
	if err != nil {
		return nil, nil, err
	}
	mozClient = cl
	return func(ctx context.Context, addr string) (net.Conn, error) { return cl.DialTCP(ctx, addr) }, cl.Close, nil
}

// parseSocksDatagram splits a SOCKS5 UDP datagram: the address it is meant for, the header to send back with an answer, the payload.
func parseSocksDatagram(pkt []byte) (host string, port int, head, payload []byte, ok bool) {
	if len(pkt) < 10 || pkt[0] != 0 || pkt[1] != 0 || pkt[2] != 0 {
		return
	}
	var hl int
	switch pkt[3] {
	case 1:
		host, hl = net.IP(pkt[4:8]).String(), 8
	case 4:
		if len(pkt) < 22 {
			return
		}
		host, hl = net.IP(pkt[4:20]).String(), 20
	case 3:
		l := int(pkt[4])
		if len(pkt) < 5+l+2 {
			return
		}
		host, hl = string(pkt[5:5+l]), 5+l
	default:
		return
	}
	if len(pkt) < hl+2 {
		return
	}
	port = int(pkt[hl])<<8 | int(pkt[hl+1])
	return host, port, pkt[:hl+2], pkt[hl+2:], true
}

// mozAssoc is the UDP flows of one SOCKS5 association: one CONNECT-UDP stream for each destination, opened by its first packet and
// closed when it has been idle for a while.
type mozAssoc struct {
	pc    net.PacketConn
	mu    sync.Mutex
	flows map[string]*mozFlow
	done  chan struct{}
}

type mozFlow struct {
	queue chan []byte
	last  atomic.Int64
}

func newMozAssoc(pc net.PacketConn) *mozAssoc {
	return &mozAssoc{pc: pc, flows: map[string]*mozFlow{}, done: make(chan struct{})}
}

// handle takes a datagram of the client; false when it is not for the flows (a DNS query, which the caller answers).
func (a *mozAssoc) handle(pkt []byte, from net.Addr) bool {
	host, port, head, payload, ok := parseSocksDatagram(pkt)
	if !ok {
		return true
	}
	if port == 53 {
		return false
	}
	if !mozilla.UDPPortAllowed(port) || mozClient.HTTP1Only() {
		return true
	}
	key := net.JoinHostPort(host, strconv.Itoa(port))
	a.mu.Lock()
	fl := a.flows[key]
	if fl == nil {
		fl = &mozFlow{queue: make(chan []byte, 64)}
		fl.last.Store(time.Now().UnixNano())
		a.flows[key] = fl
		go a.run(key, host, port, append([]byte(nil), head...), from, fl)
	}
	a.mu.Unlock()
	select {
	case fl.queue <- append([]byte(nil), payload...):
	default: // UDP may lose packets: a full queue drops
	}
	return true
}

func (a *mozAssoc) run(key, host string, port int, head []byte, from net.Addr, fl *mozFlow) {
	defer func() {
		a.mu.Lock()
		delete(a.flows, key)
		a.mu.Unlock()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	u, err := mozClient.DialUDP(ctx, host, port)
	cancel()
	if err != nil {
		logf("UDP %s: %v", key, err)
		return
	}
	defer u.Close()
	dead := make(chan struct{})
	go func() {
		defer close(dead)
		for {
			p, err := u.ReadPacket()
			if err != nil {
				return
			}
			fl.last.Store(time.Now().UnixNano())
			_, _ = a.pc.WriteTo(append(append([]byte(nil), head...), p...), from)
		}
	}()
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case p := <-fl.queue:
			fl.last.Store(time.Now().UnixNano())
			if err := u.WritePacket(p); err != nil {
				return
			}
		case <-tick.C:
			if time.Since(time.Unix(0, fl.last.Load())) > 90*time.Second {
				return
			}
		case <-dead:
			return
		case <-a.done:
			return
		}
	}
}
