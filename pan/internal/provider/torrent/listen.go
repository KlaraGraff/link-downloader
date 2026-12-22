package torrent

import (
	"net"

	"github.com/anacrolix/torrent"
)

// newClient 启动 BT 客户端。cfg.ListenPort 不是 0 时先用它（上次的端口），不行再换。
//
// 换端口时先挑一个 UDP 能用的号。库里的做法是先随机占一个 TCP 端口，再用同一个号占 UDP；
// Windows 会成段保留一些 UDP 端口，随机给出的 TCP 端口号是挨着的，连续落在保留段里时，
// 库里重试多少次都过不去（bind: ... forbidden by its access permissions）。
func newClient(cfg *torrent.ClientConfig) (cl *torrent.Client, err error) {
	if cfg.ListenPort != 0 {
		if cl, err = torrent.NewClient(cfg); err == nil {
			return cl, nil
		}
	}
	for range 10 { // 挑到的号 TCP 或 IPv6 上可能正被占着，多试几个
		cfg.ListenPort = freeUDPPort(cfg.ListenHost("udp4"))
		if cl, err = torrent.NewClient(cfg); err == nil {
			return cl, nil
		}
	}
	// Windows 也会成段保留 TCP 端口：挑到的号都落在里面时，还是按原来的办法让库自己选
	cfg.ListenPort = 0
	return torrent.NewClient(cfg)
}

// freeUDPPort 让系统给一个现在空着的 UDP 端口；拿不到时返回 0，交给库自己选。
func freeUDPPort(host string) int {
	c, err := net.ListenPacket("udp4", net.JoinHostPort(host, "0"))
	if err != nil {
		return 0
	}
	defer c.Close()
	return c.LocalAddr().(*net.UDPAddr).Port
}
