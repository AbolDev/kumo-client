//go:build android

package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"

	"golang.zx2c4.com/wireguard/tun"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// The mode "openvpn" (on the phone): the tunnel of OpenVPN as a SOCKS5 port, so that the core can dial over it like over any helper
// (the servers after OpenVPN in a chain), while the core keeps the phone's own tunnel.
//
// The OpenVPN program is given, in place of the phone's tunnel, one end of a pair of sockets that carries its IP packets (see
// OvpnHelper.kt); the other end comes here over the UNIX socket [fd_socket], with the addresses OpenVPN was given. A network stack of
// its own (gVisor's, as wireguard-go has it) turns the connections of the SOCKS5 port into those packets and back. Each time OpenVPN
// opens its tunnel again (a reconnection), a new pair comes and the stack is made anew.

// What comes with each descriptor.
type ovpnTunInfo struct {
	Addresses []string `json:"addresses"` // "10.8.0.6/24", "fd00::1000/64"
	DNS       []string `json:"dns"`
	MTU       int      `json:"mtu"`
}

type ovpnStack struct {
	mu    sync.Mutex
	tnet  *netstack.Net
	dev   tun.Device
	file  *os.File
	ready chan struct{}
	once  sync.Once
}

func startOpenVPN(c *config) (dialFunc, func(), error) {
	if c.OpenVPN == nil || c.OpenVPN.FDSocket == "" {
		return nil, nil, errors.New("no socket for the tunnel of OpenVPN")
	}
	path := c.OpenVPN.FDSocket
	_ = os.Remove(path)
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, nil, err
	}
	_ = os.Chmod(path, 0o600)
	s := &ovpnStack{ready: make(chan struct{})}
	go func() {
		for {
			conn, err := ln.AcceptUnix()
			if err != nil {
				return
			}
			s.take(conn)
		}
	}()
	current := func(ctx context.Context) (*netstack.Net, error) {
		select {
		case <-s.ready:
		case <-ctx.Done():
			return nil, errors.New("OpenVPN is not connected yet")
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.tnet, nil
	}
	udpDial = func(ctx context.Context, addr string) (net.Conn, error) {
		n, err := current(ctx)
		if err != nil {
			return nil, err
		}
		return n.DialContext(ctx, "udp", addr)
	}
	return func(ctx context.Context, addr string) (net.Conn, error) {
			n, err := current(ctx)
			if err != nil {
				return nil, err
			}
			return n.DialContext(ctx, "tcp", addr)
		}, func() {
			_ = ln.Close()
			_ = os.Remove(path)
			s.close()
		}, nil
}

// take reads one descriptor and what comes with it, and makes the stack on it.
func (s *ovpnStack) take(conn *net.UnixConn) {
	defer conn.Close()
	buf := make([]byte, 16384)
	oob := make([]byte, syscall.CmsgSpace(4*4))
	n, oobn, _, _, err := conn.ReadMsgUnix(buf, oob)
	if err != nil {
		logf("the tunnel of OpenVPN: %v", err)
		return
	}
	var fds []int
	if msgs, err := syscall.ParseSocketControlMessage(oob[:oobn]); err == nil {
		for i := range msgs {
			if f, err := syscall.ParseUnixRights(&msgs[i]); err == nil {
				fds = append(fds, f...)
			}
		}
	}
	if len(fds) == 0 {
		logf("the tunnel of OpenVPN: no descriptor came")
		return
	}
	for _, extra := range fds[1:] {
		_ = syscall.Close(extra)
	}
	rest, _ := io.ReadAll(conn)
	var info ovpnTunInfo
	if err := json.Unmarshal(append(buf[:n], rest...), &info); err != nil {
		logf("the tunnel of OpenVPN: %v", err)
		_ = syscall.Close(fds[0])
		return
	}
	if err := s.open(fds[0], info); err != nil {
		logf("the tunnel of OpenVPN: %v", err)
		_ = syscall.Close(fds[0])
	}
}

func (s *ovpnStack) open(fd int, info ovpnTunInfo) error {
	var addrs []netip.Addr
	for _, a := range info.Addresses {
		if p, err := netip.ParsePrefix(a); err == nil {
			addrs = append(addrs, p.Addr())
		} else if ip, err := netip.ParseAddr(a); err == nil {
			addrs = append(addrs, ip)
		}
	}
	if len(addrs) == 0 {
		return errors.New("OpenVPN gave no address")
	}
	var dns []netip.Addr
	for _, d := range info.DNS {
		if ip, err := netip.ParseAddr(strings.TrimSpace(d)); err == nil {
			dns = append(dns, ip)
		}
	}
	if len(dns) == 0 {
		// A server that pushes no resolver: the names are asked of public ones, through the tunnel.
		dns = []netip.Addr{netip.MustParseAddr("1.1.1.1"), netip.MustParseAddr("8.8.8.8")}
	}
	mtu := info.MTU
	if mtu <= 0 || mtu > 9000 {
		mtu = 1500
	}
	dev, tnet, err := netstack.CreateNetTUN(addrs, dns, mtu)
	if err != nil {
		return err
	}
	_ = syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_SNDBUF, 1<<20)
	_ = syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_RCVBUF, 1<<20)
	// Non-blocking, so that the file is read through Go's poller and its close ends the read.
	if err := syscall.SetNonblock(fd, true); err != nil {
		_ = dev.Close()
		return err
	}
	file := os.NewFile(uintptr(fd), "openvpn-tun")

	s.mu.Lock()
	oldDev, oldFile := s.dev, s.file
	s.dev, s.file, s.tnet = dev, file, tnet
	s.mu.Unlock()
	if oldFile != nil {
		_ = oldFile.Close()
	}
	if oldDev != nil {
		_ = oldDev.Close()
	}
	s.once.Do(func() { close(s.ready) })
	logf("OpenVPN tunnel up: %s, DNS %v, MTU %d", strings.Join(info.Addresses, " "), dns, mtu)

	// The packets of OpenVPN into the stack.
	go func() {
		buf := make([]byte, 65535)
		for {
			n, err := file.Read(buf)
			if err != nil || n == 0 {
				return
			}
			if _, err := dev.Write([][]byte{buf[:n]}, 0); err != nil && errors.Is(err, os.ErrClosed) {
				return
			}
		}
	}()
	// The packets of the stack to OpenVPN.
	go func() {
		bufs := [][]byte{make([]byte, 65535)}
		sizes := []int{0}
		for {
			n, err := dev.Read(bufs, sizes, 0)
			if err != nil {
				return
			}
			if n == 0 {
				continue
			}
			if _, err := file.Write(bufs[0][:sizes[0]]); err != nil {
				if errors.Is(err, os.ErrClosed) {
					return
				}
			}
		}
	}()
	return nil
}

func (s *ovpnStack) close() {
	s.mu.Lock()
	dev, file := s.dev, s.file
	s.dev, s.file = nil, nil
	s.mu.Unlock()
	if file != nil {
		_ = file.Close()
	}
	if dev != nil {
		_ = dev.Close()
	}
}
