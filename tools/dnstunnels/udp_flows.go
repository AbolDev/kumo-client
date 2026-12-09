package main

import (
	"context"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

// udpDial opens a UDP flow to "host:port" through a tunnel that carries any datagram (the mode "openvpn"); nil in the other modes,
// whose tunnels carry streams (see serveUDP).
var udpDial func(ctx context.Context, addr string) (net.Conn, error)

// udpAssoc is the UDP flows of one SOCKS5 association over [udpDial]: one for each destination, opened by its first packet and
// closed when it has been idle for a while.
type udpAssoc struct {
	pc    net.PacketConn
	mu    sync.Mutex
	flows map[string]*udpFlow
	done  chan struct{}
}

type udpFlow struct {
	queue chan []byte
	last  atomic.Int64
}

func newUDPAssoc(pc net.PacketConn) *udpAssoc {
	return &udpAssoc{pc: pc, flows: map[string]*udpFlow{}, done: make(chan struct{})}
}

// handle takes a datagram of the client.
func (a *udpAssoc) handle(pkt []byte, from net.Addr) {
	host, port, head, payload, ok := parseSocksDatagram(pkt)
	if !ok {
		return
	}
	key := net.JoinHostPort(host, strconv.Itoa(port))
	a.mu.Lock()
	fl := a.flows[key]
	if fl == nil {
		fl = &udpFlow{queue: make(chan []byte, 128)}
		fl.last.Store(time.Now().UnixNano())
		a.flows[key] = fl
		go a.run(key, append([]byte(nil), head...), from, fl)
	}
	a.mu.Unlock()
	select {
	case fl.queue <- append([]byte(nil), payload...):
	default: // UDP may lose packets: a full queue drops
	}
}

func (a *udpAssoc) run(key string, head []byte, from net.Addr, fl *udpFlow) {
	defer func() {
		a.mu.Lock()
		delete(a.flows, key)
		a.mu.Unlock()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	u, err := udpDial(ctx, key)
	cancel()
	if err != nil {
		logf("UDP %s: %v", key, err)
		return
	}
	defer u.Close()
	dead := make(chan struct{})
	go func() {
		defer close(dead)
		buf := make([]byte, 65535)
		for {
			n, err := u.Read(buf)
			if err != nil {
				return
			}
			fl.last.Store(time.Now().UnixNano())
			_, _ = a.pc.WriteTo(append(append([]byte(nil), head...), buf[:n]...), from)
		}
	}()
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case p := <-fl.queue:
			fl.last.Store(time.Now().UnixNano())
			if _, err := u.Write(p); err != nil {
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
