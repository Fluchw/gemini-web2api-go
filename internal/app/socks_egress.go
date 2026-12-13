package app

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"time"
)

// SOCKS5 出口 IP 捕获。
//
// 背景：Resin（我们用的代理网关）在 SOCKS5 应答的 BND.ADDR 里回填本次实际选中的
// 节点出口 IP（resin 侧改动见 internal/proxy/socks5.go 的 writeSocks5ReplyWithBND）。
// 标准库 golang.org/x/net/proxy 会把这个字段丢掉，于是面板只知道「走了 resin-g2a
// 这个槽位」，不知道最终从哪个 IP 出去 —— 排查「某个节点坏了」时完全瞎。
//
// 这里自己实现最小 SOCKS5 CONNECT 握手，只为把 BND.ADDR 捞出来。按「连接」
// 记录而不是按请求：一个 http.Transport 连接可能复用给多个请求，但同一条连接
// 的出口 IP 是稳定的。
//
// 取用方式：请求发出后调 lastEgressForProxy(proxyURL)，拿到最近一次该代理拨号
// 记录的出口 IP。并发下可能有偏差（多个请求共用连接池），但作为诊断信息足够。

type socksEgressEntry struct {
	ip   netip.Addr
	at   time.Time
}

var (
	socksEgressMu sync.Mutex
	// key 是代理 URL（含账号），只保留每个代理最近一次成功拨号的出口 IP。
	socksEgressLast = map[string]socksEgressEntry{}
)

// recordSocksEgress 记下某个代理最近一次拨号看到的出口 IP。
func recordSocksEgress(proxyURL string, ip netip.Addr) {
	if !ip.IsValid() {
		return
	}
	socksEgressMu.Lock()
	socksEgressLast[proxyURL] = socksEgressEntry{ip: ip, at: time.Now()}
	socksEgressMu.Unlock()
}

// lastEgressForProxy 返回某个代理最近一次拨号记录到的出口 IP。
// 超过 maxAge 视为过期（连接池里的旧连接可能早就不用了），返回零值。
func lastEgressForProxy(proxyURL string, maxAge time.Duration) netip.Addr {
	socksEgressMu.Lock()
	defer socksEgressMu.Unlock()
	e, ok := socksEgressLast[proxyURL]
	if !ok {
		return netip.Addr{}
	}
	if maxAge > 0 && time.Since(e.at) > maxAge {
		return netip.Addr{}
	}
	return e.ip
}

// socks5EgressDialer 是实现了 DialContext 的最小 SOCKS5 客户端，
// 与 golang.org/x/net/proxy 的 SOCKS5 行为兼容，额外把 BND.ADDR 记下来。
type socks5EgressDialer struct {
	proxyURL string // 用于记录出口 IP 的 key
	host     string // SOCKS5 服务器
	port     int
	user     string
	pass     string
	// forward 用于底层 TCP 拨号（一般就是 net.Dialer.DialContext）。
	forward func(ctx context.Context, network, addr string) (net.Conn, error)
	addr    string // 原始 "host:port"，DialContext 收到的是目标地址
}

func (d *socks5EgressDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if network != "tcp" && network != "tcp4" && network != "tcp6" {
		return nil, fmt.Errorf("socks5: unsupported network %q", network)
	}

	// 1. 连到 SOCKS5 服务器
	fwd := d.forward
	if fwd == nil {
		fwd = (&net.Dialer{Timeout: 30 * time.Second}).DialContext
	}
	conn, err := fwd(ctx, "tcp", net.JoinHostPort(d.host, strconv.Itoa(d.port)))
	if err != nil {
		return nil, err
	}

	// 整个握手受 ctx 约束
	if dl, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(dl)
	} else {
		_ = conn.SetDeadline(time.Now().Add(30 * time.Second))
	}
	// 握手完清掉 deadline，让后续读写各自带超时
	defer func() { _ = conn.SetDeadline(time.Time{}) }()

	ok, egress, err := socks5Handshake(conn, d.user, d.pass, addr)
	if err != nil {
		conn.Close()
		return nil, err
	}
	if !ok {
		conn.Close()
		return nil, fmt.Errorf("socks5: connect to %s refused", addr)
	}
	recordSocksEgress(d.proxyURL, egress)
	return conn, nil
}

// socks5Handshake 完成 SOCKS5 用户密码认证 + CONNECT，返回 (是否成功, 出口IP, 错误)。
func socks5Handshake(conn net.Conn, user, pass, target string) (bool, netip.Addr, error) {
	// --- 方法协商 ---
	// 行为与 x/net/proxy 一致：凭据非空时提供 noauth 和 userpass 两种。
	methods := []byte{0x00}
	if user != "" || pass != "" {
		methods = append(methods, 0x02)
	}
	greet := []byte{0x05, byte(len(methods))}
	greet = append(greet, methods...)
	if _, err := conn.Write(greet); err != nil {
		return false, netip.Addr{}, err
	}
	// 服务端固定回 2 字节：ver + method
	hdr := make([]byte, 2)
	if _, err := io.ReadFull(conn, hdr); err != nil {
		return false, netip.Addr{}, err
	}
	if hdr[0] != 0x05 {
		return false, netip.Addr{}, fmt.Errorf("socks5: bad version %d", hdr[0])
	}
	if hdr[1] == 0xFF {
		return false, netip.Addr{}, fmt.Errorf("socks5: no acceptable auth method")
	}
	if hdr[1] == 0x02 {
		// --- 用户密码认证（RFC 1929）---
		if len(user) > 255 || len(pass) > 255 {
			return false, netip.Addr{}, fmt.Errorf("socks5: credentials too long")
		}
		req := []byte{0x01, byte(len(user))}
		req = append(req, user...)
		req = append(req, byte(len(pass)))
		req = append(req, pass...)
		if _, err := conn.Write(req); err != nil {
			return false, netip.Addr{}, err
		}
		ar := make([]byte, 2)
		if _, err := io.ReadFull(conn, ar); err != nil {
			return false, netip.Addr{}, err
		}
		if ar[1] != 0x00 {
			return false, netip.Addr{}, fmt.Errorf("socks5: auth failed (status %d)", ar[1])
		}
	}

	// --- CONNECT ---
	host, portStr, err := net.SplitHostPort(target)
	if err != nil {
		return false, netip.Addr{}, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return false, netip.Addr{}, fmt.Errorf("socks5: bad port %q", portStr)
	}

	req := []byte{0x05, 0x01, 0x00}
	if ip, err := netip.ParseAddr(host); err == nil {
		// 目标是字面 IP 时直接给地址，省一次服务端解析
		if ip.Is4() {
			b := ip.As4()
			req = append(req, 0x01)
			req = append(req, b[:]...)
		} else {
			b := ip.As16()
			req = append(req, 0x04)
			req = append(req, b[:]...)
		}
	} else {
		if len(host) > 255 {
			return false, netip.Addr{}, fmt.Errorf("socks5: hostname too long")
		}
		req = append(req, 0x03, byte(len(host)))
		req = append(req, host...)
	}
	req = binary.BigEndian.AppendUint16(req, uint16(port))
	if _, err := conn.Write(req); err != nil {
		return false, netip.Addr{}, err
	}

	// --- 应答 ---
	rh := make([]byte, 4)
	if _, err := io.ReadFull(conn, rh); err != nil {
		return false, netip.Addr{}, err
	}
	if rh[0] != 0x05 {
		return false, netip.Addr{}, fmt.Errorf("socks5: bad reply version %d", rh[0])
	}
	if rh[1] != 0x00 {
		// 非 0 都是失败；地址字段还是要读掉，但这里直接返回更干净
		return false, netip.Addr{}, nil
	}

	var egress netip.Addr
	switch rh[3] {
	case 0x01: // IPv4
		b := make([]byte, 4)
		if _, err := io.ReadFull(conn, b); err != nil {
			return false, netip.Addr{}, err
		}
		egress = netip.AddrFrom4([4]byte{b[0], b[1], b[2], b[3]})
	case 0x04: // IPv6
		b := make([]byte, 16)
		if _, err := io.ReadFull(conn, b); err != nil {
			return false, netip.Addr{}, err
		}
		var a [16]byte
		copy(a[:], b)
		egress = netip.AddrFrom16(a)
	case 0x03: // 域名
		lb := make([]byte, 1)
		if _, err := io.ReadFull(conn, lb); err != nil {
			return false, netip.Addr{}, err
		}
		b := make([]byte, int(lb[0]))
		if _, err := io.ReadFull(conn, b); err != nil {
			return false, netip.Addr{}, err
		}
		// 域名形式没法直接当 IP 用，忽略
	default:
		return false, netip.Addr{}, fmt.Errorf("socks5: bad address type %d", rh[3])
	}
	// BND.PORT（2 字节），读了丢弃
	pb := make([]byte, 2)
	if _, err := io.ReadFull(conn, pb); err != nil {
		return false, netip.Addr{}, err
	}

	// 未指定地址（0.0.0.0）说明服务端没填，视作没有信息
	if egress.IsValid() && egress.IsUnspecified() {
		egress = netip.Addr{}
	}
	return true, egress, nil
}

// egressIPForRequest 返回本次请求用的出口 IP，供请求记录展示。
//
// 只在走代理时有意义：直连时出口就是本机地址，没必要记（面板显示「直连」已经够）。
// picked 是限流 slot 选出来的代理（ID=0 表示直连，URL 为空）。
func egressIPForRequest(picked Proxy) string {
	if picked.ID == 0 || picked.URL == "" {
		return ""
	}
	// 连接池里的连接可能已经建立很久，5 分钟内的记录才算这次请求的。
	ip := lastEgressForProxy(picked.URL, 5*time.Minute)
	if !ip.IsValid() {
		return ""
	}
	return ip.String()
}
