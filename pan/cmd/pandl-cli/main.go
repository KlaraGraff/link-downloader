// pandl-cli reads a JSON object from stdin. Use disposable account fixtures only.
// Example: pandl-cli detect < fixture.json
// {"text":"...","password":"...","accounts":[{"provider":"baidu","cookies":{}}]}
package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"pandl/internal/account"
	"pandl/internal/config"
	"pandl/internal/core"
	"pandl/internal/queue"
	"pandl/internal/share"
	"pandl/internal/testiso"
)

var (
	dataDir   string
	protector account.Protector
	store     *account.Store
)

type commandExit int

func main() {
	testiso.DiagnosticLogs()
	defer func() {
		if r := recover(); r != nil {
			if code, ok := r.(commandExit); ok {
				os.Exit(int(code))
			}
			panic(r)
		}
	}()
	run()
}

func run() {
	if len(os.Args) < 2 {
		usage()
	}
	cmd, args := os.Args[1], os.Args[2:]
	fs := flag.NewFlagSet("pandl-cli", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	depth := fs.Int("depth", 3, "open：展开的目录层数")
	prefix := fs.String("out", "", "临时下载目录名前缀")
	conns := fs.Int("conns", 8, "get：每个任务的连接数")
	maxSeconds := fs.Int("seconds", 0, "get：最多下载多少秒就停（用于测速），0 表示下完为止")
	match := fs.String("match", "", "get：只下载文件名包含这段文字的文件（会进入子文件夹查找）")
	if fs.Parse(args) != nil || fs.NArg() != 0 {
		usage()
	}
	var input struct {
		Text, Password string
		Accounts       []account.Account
	}
	if err := json.NewDecoder(os.Stdin).Decode(&input); err != nil {
		usage()
	}
	text, pwd := input.Text, input.Password
	if text == "" && cmd != "accounts" && cmd != "debug-baidu-vip" && cmd != "debug-quark-temp" {
		usage()
	}
	var err error
	dataDir, err = testiso.PrivateDir("cli")
	exitIf(err)
	defer os.RemoveAll(dataDir)
	key := make([]byte, 32)
	_, err = rand.Read(key)
	exitIf(err)
	protector, err = account.NewKeyProtector(key)
	exitIf(err)
	store, err = account.Open(filepath.Join(dataDir, "accounts.dat"), protector)
	exitIf(err)
	for _, a := range input.Accounts {
		exitIf(store.Put(a))
	}
	out := filepath.Join(dataDir, "download")
	if cmd == "get" {
		out, err = testiso.PrivateDir(*prefix)
		exitIf(err)
		fmt.Println("临时下载目录：", filepath.Base(out))
	}
	switch cmd {
	case "debug-baidu-vip":
		debugBaiduVIP()
	case "debug-quark-temp":
		debugQuarkTemp()
	case "debug-hash":
		debugHash(text, pwd, *match)
	case "debug-quark-resolve":
		debugQuarkResolve(text, pwd)
	case "debug-baidu-resolve":
		debugBaiduResolve(text, pwd)
	case "debug-baidu-dl":
		debugBaiduDownload(text, pwd)
	case "accounts":
		c, cleanup := newCore(out, *conns, nil)
		defer cleanup()
		for _, a := range c.Accounts() {
			fmt.Printf("%s：已登录=%v\n", a.ProviderName, a.LoggedIn)
		}
		for _, a := range c.Accounts() {
			if a.LoggedIn && a.CanLogin {
				v, err := c.RefreshAccount(context.Background(), a.Provider, true)
				fmt.Printf("刷新 %s：失效=%v 会员=%v 失败=%v\n", a.ProviderName, v.Expired, v.IsVIP, err != nil)
			}
		}
	case "detect":
		fmt.Println("分享数：", len(share.Detect(text).Shares))
	case "open":
		c, cleanup := newCore(out, *conns, nil)
		defer cleanup()
		r, err := open(c, text, pwd)
		exitIf(err)
		fmt.Println("平台：", r.ProviderName)
		if r.DownloadNote != "" {
			fmt.Println("平台有下载提示")
		}
		printTree(c, r.SessionID, r.Entries, 0, *depth)
	case "get":
		var mu sync.Mutex
		var last queue.Progress
		c, cleanup := newCore(out, *conns, func(p queue.Progress) { mu.Lock(); last = p; mu.Unlock() })
		defer cleanup()
		r, err := open(c, text, pwd)
		exitIf(err)
		fmt.Println("平台：", r.ProviderName)
		entries := r.Entries
		if *match != "" {
			entries = findFiles(c, r.SessionID, r.Entries, *match)
			if len(entries) == 0 {
				exitIf(fmt.Errorf("没有找到名字包含「%s」的文件", *match))
			}
			for _, e := range entries {
				fmt.Printf("选中：（%.1f MB）\n", float64(e.Size)/1e6)
			}
		}
		res, err := c.AddShareTasks(context.Background(), r.SessionID, entries, out)
		exitIf(err)
		for range res.Errors {
			fmt.Println("添加失败")
		}
		start := time.Now()
		for {
			time.Sleep(time.Second)
			mu.Lock()
			p := last
			mu.Unlock()
			done, failed := 0, 0
			for _, t := range c.Queue.List() {
				switch t.Status {
				case queue.StatusCompleted:
					done++
				case queue.StatusFailed:
					failed++
					if t.RetryAt == 0 {
						fmt.Println("下载失败")
					}
				}
			}
			var dl, size int64
			for _, it := range p.Items {
				dl += it.Downloaded
				size += it.Size
			}
			conns := 0
			for _, it := range p.Items {
				conns += it.Conns
			}
			fmt.Printf("%5.0fs  %6.2f MB/s  进行中 %d（%.1f/%.1f MB，%d 连接）  完成 %d/%d  失败 %d\n",
				time.Since(start).Seconds(), float64(p.TotalSpeed)/1e6, p.Running, float64(dl)/1e6, float64(size)/1e6, conns, done, len(res.Added), failed)
			if done+failed >= len(res.Added) {
				break
			}
			if *maxSeconds > 0 && time.Since(start) > time.Duration(*maxSeconds)*time.Second {
				fmt.Printf("已到 %d 秒，停止（共下载 %.1f MB，平均 %.2f MB/s）\n", *maxSeconds, float64(dl)/1e6, float64(dl)/1e6/time.Since(start).Seconds())
				// 删除未完成的任务：会触发善后（例如删掉网盘里的临时转存文件）
				for _, t := range c.Queue.List() {
					if t.Status != queue.StatusCompleted {
						c.Queue.Remove(t.ID, false)
					}
				}
				time.Sleep(3 * time.Second)
				break
			}
		}
		for _, t := range c.Queue.List() {
			fmt.Println(t.Status)
		}
		fmt.Printf("待清理的临时文件：%d 个\n", c.Queue.PendingCleanups())
	default:
		usage()
	}
}

func open(c *core.Core, text, pwd string) (core.OpenResult, error) {
	d := share.Detect(text)
	if len(d.Shares) == 0 {
		return core.OpenResult{}, fmt.Errorf("没有识别到分享链接")
	}
	l := d.Shares[0]
	r, err := c.OpenShare(context.Background(), l, pwd)
	if err != nil {
		return r, err
	}
	if r.NeedPassword {
		if r.WrongPassword {
			return r, fmt.Errorf("%s错误", r.PasswordLabel)
		}
		return r, fmt.Errorf("需要%s，请用 password 提供", r.PasswordLabel)
	}
	return r, nil
}

// findFiles 在分享里（包括子文件夹）找名字包含 sub 的文件。
func findFiles(c *core.Core, sid string, entries []share.Entry, sub string) []share.Entry {
	var out []share.Entry
	for _, e := range entries {
		if e.IsDir {
			children, err := c.ListShareDir(context.Background(), sid, e.ID)
			if err == nil {
				out = append(out, findFiles(c, sid, children, sub)...)
			}
		} else if strings.Contains(e.Name, sub) {
			out = append(out, e)
		}
	}
	return out
}

func printTree(c *core.Core, sid string, entries []share.Entry, level, maxDepth int) {
	for _, e := range entries {
		size := fmt.Sprintf("%.2f MB", float64(e.Size)/1e6)
		if e.IsDir {
			size = "文件夹"
		}
		fmt.Printf("%s- [%s]\n", strings.Repeat("  ", level), size)
		if e.IsDir && level+1 < maxDepth {
			children, err := c.ListShareDir(context.Background(), sid, e.ID)
			if err != nil {
				fmt.Printf("%s  （读取失败）\n", strings.Repeat("  ", level))
				continue
			}
			printTree(c, sid, children, level+1, maxDepth)
		}
	}
}

type sink struct{ onProgress func(queue.Progress) }

func (s sink) TaskUpdated(queue.TaskView) {}
func (s sink) TaskRemoved(string)         {}
func (s sink) Progress(p queue.Progress) {
	if s.onProgress != nil {
		s.onProgress(p)
	}
}

func newCore(out string, conns int, onProgress func(queue.Progress)) (*core.Core, func()) {
	def := config.Defaults(out)
	def.ConnsPerTask = conns
	def.MaxAutoRetries = 0
	c, err := core.New(core.Options{DataDir: dataDir, Protector: protector, Defaults: def, Events: sink{onProgress}})
	exitIf(err)
	c.Start()
	return c, func() { c.Close() }
}

func exitIf(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "操作失败，详情已隐藏")
		panic(commandExit(1))
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `pandl-cli accounts|detect|open|get|debug-... [-out 临时目录名前缀] [-depth 3] [-conns 8] [-seconds 0] [-match 文字]
 从标准输入读取 JSON {"text":"分享文案","password":"提取码","accounts":[]}`)
	panic(commandExit(2))
}
