// Package panmobile 把网盘引擎（电脑版、安卓版是单独的 pan-engine 进程）包成 iOS 能直接调用的库。
// iOS 不能启动子进程，所以改成同一进程里的 goroutine，用两条管道代替标准输入 / 输出：
// 协议和 pan-engine 完全一样（cmd/pan-engine/main.go 开头的说明），Swift 端可以照搬安卓的 PanEngine.kt。
//
// 可行性验证用：prepare.py 把 cmd/pan-engine 的源码复制成这个包，再 gomobile bind 成 Pan.xcframework。
package panmobile

import (
	"bufio"
	"errors"
	"io"
	"os"
	"strings"
	"sync"
)

// LineHandler 收到引擎输出的每一行（回复或事件，JSON）。在 Go 的线程上调用，Swift 端自己切到别的队列。
type LineHandler interface {
	OnLine(line string)
}

var (
	mu  sync.Mutex
	inW *io.PipeWriter
)

// Start 启动引擎。keyHex：账号加密密钥（64 位十六进制，Swift 端放在钥匙串里），空 = 不加密。
func Start(dataDir, downloadDir, appVersion, keyHex string, h LineHandler) error {
	mu.Lock()
	defer mu.Unlock()
	if inW != nil {
		return errors.New("引擎已经在运行")
	}
	if h == nil {
		return errors.New("缺少 LineHandler")
	}
	if keyHex != "" {
		os.Setenv("PAN_ENGINE_KEY", keyHex)
	}
	inR, w := io.Pipe()
	outR, outW := io.Pipe()
	inW = w
	go func() {
		sc := bufio.NewScanner(outR)
		sc.Buffer(make([]byte, 64<<10), 64<<20)
		for sc.Scan() {
			h.OnLine(sc.Text())
		}
	}()
	go func() {
		defer outW.Close()
		engineMain(dataDir, downloadDir, appVersion, inR, outW)
	}()
	return nil
}

// Send 发一行请求，如 {"id":1,"method":"listTasks"}。
func Send(line string) error {
	mu.Lock()
	w := inW
	mu.Unlock()
	if w == nil {
		return errors.New("引擎没有启动")
	}
	_, err := io.WriteString(w, strings.TrimRight(line, "\n")+"\n")
	return err
}

// Stop 关掉输入：引擎保存进度后退出（和界面退出时一样）。
func Stop() {
	mu.Lock()
	w := inW
	inW = nil
	mu.Unlock()
	if w != nil {
		w.Close()
	}
}
