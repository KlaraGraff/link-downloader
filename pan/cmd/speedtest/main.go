// speedtest 是开发用的测速工具：用下载引擎下载一个链接若干秒，打印速度。
//
//	go run ./cmd/speedtest -conns 8 -seconds 15 < url.txt
package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"time"

	"pandl/internal/engine"
	"pandl/internal/provider/direct"
	"pandl/internal/testiso"
)

func main() {
	testiso.DiagnosticLogs()
	fs := flag.NewFlagSet("speedtest", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	conns := fs.Int("conns", 8, "连接数")
	seconds := fs.Int("seconds", 15, "最多下载多少秒")
	scanner := bufio.NewScanner(os.Stdin)
	if fs.Parse(os.Args[1:]) != nil || fs.NArg() != 0 || !scanner.Scan() || scanner.Text() == "" {
		fmt.Fprintln(os.Stderr, "用法：speedtest [-conns 8] [-seconds 15] < url.txt")
		os.Exit(2)
	}
	url := scanner.Text()
	dir, err := testiso.PrivateDir("speedtest")
	if err != nil {
		fmt.Fprintln(os.Stderr, "无法创建临时目录")
		os.Exit(1)
	}
	defer os.RemoveAll(dir)
	out := filepath.Join(dir, "sample.pandl")
	client, _ := engine.NewHTTPClient("")
	var counter atomic.Int64
	h := http.Header{}
	h.Set("User-Agent", direct.AppUA)
	src := func(ctx context.Context, refresh bool) (*engine.Source, error) {
		return &engine.Source{URL: url, Header: h, Size: -1}, nil
	}
	dl := engine.New(engine.Options{Path: out, Conns: *conns, Client: client, Counter: &counter}, src, engine.State{})

	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*seconds)*time.Second)
	defer cancel()
	start := time.Now()
	done := make(chan error, 1)
	go func() { done <- dl.Run(ctx) }()

	tk := time.NewTicker(time.Second)
	defer tk.Stop()
	var last int64
	for {
		select {
		case err := <-done:
			el := time.Since(start).Seconds()
			total := counter.Load()
			fmt.Printf("失败：%v\n共收到 %.1f MB，用时 %.1f 秒，平均 %.2f MB/s（%d 连接）\n",
				err != nil, float64(total)/1e6, el, float64(total)/1e6/el, *conns)
			return
		case <-tk.C:
			cur := counter.Load()
			fmt.Printf("%5.1fs  %7.2f MB/s  已下载 %7.1f MB / %.1f MB  活动连接 %d\n",
				time.Since(start).Seconds(), float64(cur-last)/1e6, float64(dl.Downloaded())/1e6, float64(dl.Size())/1e6, dl.ActiveConns())
			last = cur
		}
	}
}
