//go:build realnet

// 真实网络上量一下「多快能下」（不在平常的 go test 里跑）：
//
//	VD_HASHES="<40 位特征码> …" go test -tags "nowebtorrent purego_utp realnet" -run TestRealSpeed -v -timeout 60m ./internal/provider/torrent/
//
// 每个种子：只给特征码，量多久拿到种子信息、多久收到第一份数据、前 30 秒收了多少。VD_BTDIR = 临时目录名前缀。
package torrent

import (
	"context"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anacrolix/torrent"

	"pandl/internal/engine"
	"pandl/internal/share"
	"pandl/internal/testiso"
)

func TestRealSpeed(t *testing.T) {
	defer testiso.DiagnosticLogs()()
	dir := testiso.OutputDir(t, "VD_BTDIR")
	hashes := strings.Fields(os.Getenv("VD_HASHES"))
	for _, h := range hashes {
		if _, err := hex.DecodeString(h); len(h) != 40 || err != nil {
			t.Fatal("VD_HASHES requires 40 hex digits per hash")
		}
	}
	m := New(dir, nil)
	defer m.Close()
	stop := make(chan struct{})
	defer close(stop)
	go func() { // 每 15 秒看一眼 DHT 连得怎么样
		for {
			select {
			case <-stop:
				return
			case <-time.After(15 * time.Second):
			}
			m.mu.Lock()
			cl := m.client
			m.mu.Unlock()
			if cl == nil {
				continue
			}
			for _, d := range cl.DhtServers() {
				if w, ok := d.(torrent.AnacrolixDhtServerWrapper); ok {
					st := w.Server.Stats()
					t.Logf("    DHT：能回应的 %d，认识的 %d，问过 %d 次", st.GoodNodes, st.Nodes, st.OutboundQueriesAttempted)
				}
			}
		}
	}()
	for _, h := range hashes {
		_ = os.Remove(filepath.Join(dir, "torrent", strings.ToLower(h)+".torrent")) // 每次都重新找
		t0 := time.Now()
		s, err := NewProvider(m).Open(context.Background(), share.Link{Provider: ProviderID, URL: "magnet:?xt=urn:btih:" + h,
			Extra: map[string]string{"kind": "magnet"}}, "")
		if err != nil {
			t.Logf("%.1f 秒后失败", time.Since(t0).Seconds())
			continue
		}
		info := time.Since(t0)
		ss := s.(*session)
		var all []share.Entry
		for i, f := range ss.files {
			all = append(all, share.Entry{ID: fileID(i), Name: f.DisplayPath(ss.info)})
		}
		_, size, raw, err := ss.Bundle(all)
		if err != nil {
			t.Fatal("torrent operation failed")
		}
		src, err := NewResolver(m).Resolve(context.Background(), raw, false)
		if err != nil {
			t.Fatal("torrent operation failed")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
		ctx = engine.WithPhaseReporter(ctx, func(p string) {
			if p != "" {
				t.Logf("  %5.1f 秒", time.Since(t0).Seconds())
			}
		})
		t1 := time.Now()
		var first time.Duration
		var got int64
		peers := 0
		err = src.Fetch(ctx, filepath.Join(t.TempDir(), "x.pandl"), func(p engine.FetchProgress) {
			if p.Received > 0 && first == 0 {
				first = time.Since(t1)
			}
			got, peers = p.Received, max(peers, p.Peers)
			if first > 0 && time.Since(t1) > first+30*time.Second {
				cancel()
			}
		})
		cancel()
		t.Logf("（%d MB）种子信息 %.1f 秒，再过 %.1f 秒收到数据，之后 30 秒收了 %.1f MB，最多 %d 个用户，出错=%v",
			size>>20, info.Seconds(), first.Seconds(), float64(got)/(1<<20), peers, err != nil)
	}
}
