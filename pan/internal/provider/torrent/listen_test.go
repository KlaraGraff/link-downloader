package torrent

import (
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
