package torrent

import (
	"errors"
	"net"
	"testing"

	"github.com/anacrolix/torrent"
)

// 上次的端口 UDP 用不了时换一个，不能启动失败。
func TestNewClientSkipsUnusableUDPPort(t *testing.T) {
	busy, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	port := busy.LocalAddr().(*net.UDPAddr).Port

	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = t.TempDir()
	cfg.NoDHT, cfg.DisableTrackers, cfg.DisableIPv6, cfg.NoDefaultPortForwarding = true, true, true, true
	cfg.ListenHost = func(string) string { return "127.0.0.1" }
	cfg.ListenPort = port
	cl, err := newClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	if cl.LocalPort() == port {
		t.Fatalf("还在用占着的端口 %d", port)
	}
}

// 库自己选端口（ListenPort 是 0）和我们先挑端口，哪一种一直失败都要能靠另一种启动。
func TestNewClientFallsBackBothWays(t *testing.T) {
	for name, blocked := range map[string]func(port int) bool{
		"库选的端口 UDP 都不能用": func(port int) bool { return port == 0 },
		"先挑的端口都不能用":      func(port int) bool { return port != 0 },
	} {
		t.Run(name, func(t *testing.T) {
			cfg := torrent.NewDefaultClientConfig()
			cfg.DataDir = t.TempDir()
			cfg.NoDHT, cfg.DisableTrackers, cfg.DisableIPv6, cfg.NoDefaultPortForwarding = true, true, true, true
			cfg.ListenHost = func(string) string { return "127.0.0.1" }
			cfg.ListenPort = 0
			tried := 0
			cfg.ListenPacket = func(network, addr string) (net.PacketConn, error) {
				tried++
				if blocked(cfg.ListenPort) {
					return nil, errors.New("端口被系统保留")
				}
				return net.ListenPacket(network, addr)
			}
			cl, err := newClient(cfg)
			if err != nil {
				t.Fatal(err)
			}
			defer cl.Close()
			if tried == 0 || cl.LocalPort() == 0 {
				t.Fatalf("没有真的监听 UDP：试了 %d 次，端口 %d", tried, cl.LocalPort())
			}
		})
	}
}
