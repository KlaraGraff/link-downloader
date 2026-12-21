//go:build realnet

// 真实网络上的 BT 下载测试（不在平常的 go test 里跑）：
//
//	go test -tags "nowebtorrent realnet" -run TestRealTorrent -v -timeout 30m ./internal/core/
//
// 环境变量 VD_TORRENT = 磁力链接或种子网址（默认 Sintel：Blender 基金会的开放电影，CC-BY，webtorrent.io 的公开测试种子），
// VD_TORRENT_MAX = 只勾选不超过这么多字节的文件（默认 200MB），VD_TORRENT_OUT = 临时目录名前缀（测完删掉）。
package core

import (
	"context"
	"os"
	"strconv"
	"testing"
	"time"

	"pandl/internal/config"
	"pandl/internal/queue"
	"pandl/internal/share"
	"pandl/internal/testiso"
)

const sintel = "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel" +
	"&tr=udp%3A%2F%2Fexplodie.org%3A6969&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337" +
	"&tr=wss%3A%2F%2Ftracker.openwebtorrent.com&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F" +
	"&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fsintel.torrent"

func TestRealTorrent(t *testing.T) {
	defer testiso.DiagnosticLogs()()
	link := os.Getenv("VD_TORRENT")
	if link == "" {
		link = sintel
	}
	limit := int64(200 << 20)
	if v, err := strconv.ParseInt(os.Getenv("VD_TORRENT_MAX"), 10, 64); err == nil {
		limit = v
	}
	out := testiso.OutputDir(t, "VD_TORRENT_OUT")
	c, err := New(Options{DataDir: t.TempDir(), Defaults: config.Defaults(out)})
	if err != nil {
		t.Fatal("torrent operation failed")
	}
	defer c.Close()
	c.Start()

	det := c.Detect(link)
	if len(det.Shares) != 1 || det.Shares[0].Provider != share.Torrent {
		t.Fatal("没识别成种子")
	}
	t0 := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	res, err := c.OpenShare(ctx, det.Shares[0], "")
	if err != nil {
		t.Fatal("打开失败")
	}
	t.Logf("拿到种子信息用了 %.1f 秒，根目录 %d 项", time.Since(t0).Seconds(), len(res.Entries))
	var pick []share.Entry
	var total int64
	var walk func(entries []share.Entry)
	walk = func(entries []share.Entry) {
		for _, e := range entries {
			if e.IsDir {
				sub, err := c.ListShareDir(ctx, res.SessionID, e.ID)
				if err != nil {
					t.Fatal("torrent operation failed")
				}
				walk(sub)
				continue
			}

			if total+e.Size <= limit {
				pick = append(pick, e)
				total += e.Size
			}
		}
	}
	walk(res.Entries)
	if len(pick) == 0 {
		t.Fatal("没有小于上限的文件可下")
	}
	added, err := c.AddShareTasks(ctx, res.SessionID, pick, "")
	if err != nil || len(added.Added) != 1 {
		t.Fatal("添加任务失败")
	}
	id := added.Added[0].ID
	t1 := time.Now()
	for {
		v, err := c.Queue.Get(id)
		if err != nil {
			t.Fatal("torrent operation failed")
		}
		if v.Status == queue.StatusCompleted {
			t.Logf("下载完成：%d 字节，用时 %.1f 秒（平均 %.2f MB/s）", v.Downloaded,
				time.Since(t1).Seconds(), float64(v.Downloaded)/time.Since(t1).Seconds()/(1<<20))
			break
		}
		if v.Status == queue.StatusFailed {
			t.Fatal("下载失败")
		}
		if time.Since(t1) > 20*time.Minute {
			t.Fatalf("20 分钟没下完：%d/%d", v.Downloaded, v.Size)
		}
		time.Sleep(5 * time.Second)
		t.Logf("  %s %d/%d", v.Status, v.Downloaded, v.Size)
	}
}
