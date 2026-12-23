// Package panmobile 把网盘引擎（电脑版、安卓版是单独的 pan-engine 进程）包成 iOS 能直接调用的库。
// iOS 不能启动子进程，所以改成同一进程里的 goroutine，用两条管道代替标准输入 / 输出：
// 协议和 pan-engine 完全一样（cmd/pan-engine/main.go 开头的说明），Swift 端通过 PanKit 通信。
package panmobile

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"
)

// System pause ownership is private to the mobile session.
func init() {
	methods["pauseForSystem"] = method{inline: true, run: func(s *server, _ context.Context, _ params) (any, error) {
		return s.core.Queue.PauseForSystem(), nil
	}}
	methods["resumeSystemPaused"] = method{inline: true, run: func(s *server, _ context.Context, _ params) (any, error) {
		s.core.Queue.ResumeSystemPaused()
		return nil, nil
	}}
}

// LineHandler 收到引擎输出的每一行（回复或事件，JSON）。
// 在 Go 线程上调用，Swift 端必须立即抛给后台串行队列，严禁同步阻塞。
type LineHandler interface {
	OnLine(line string)
}

// ExitHandler 可选退出回调：引擎退出并冲刷完所有输出行后调用。
type ExitHandler interface {
	OnExit(expected bool, reason string)
}

type exitEventPayload struct {
	Expected bool   `json:"expected"`
	Reason   string `json:"reason,omitempty"`
}

type exitEventEnvelope struct {
	Event string           `json:"event"`
	Data  exitEventPayload `json:"data"`
}

type sessionState struct {
	id       uint64
	inW      *io.PipeWriter
	stopping bool
	done     chan struct{}
}

var (
	mu          sync.Mutex
	sendMu      sync.Mutex
	current     *sessionState
	nextSession uint64
	exitHandler ExitHandler
)

// SetExitHandler 注册可选退出回调（传 nil 清除）。
func SetExitHandler(h ExitHandler) {
	mu.Lock()
	exitHandler = h
	mu.Unlock()
}

// IsRunning 返回当前引擎是否处于运行状态。
func IsRunning() bool {
	mu.Lock()
	defer mu.Unlock()
	return current != nil && current.inW != nil && !current.stopping
}

// Start 启动引擎。keyHex：账号加密密钥（64 位十六进制，Swift 端放在钥匙串里），空 = 不加密。
func Start(dataDir, downloadDir, appVersion, keyHex string, h LineHandler) error {
	if h == nil {
		return errors.New("缺少 LineHandler")
	}

	mu.Lock()
	if current != nil && current.inW != nil {
		mu.Unlock()
		return errors.New("引擎已经在运行")
	}
	prevDone := chan struct{}(nil)
	if current != nil {
		prevDone = current.done
	}
	mu.Unlock()

	// 等待上一轮正在收尾的会话完全退出，避免锁目录或状态竞争。
	if prevDone != nil {
		select {
		case <-prevDone:
		case <-time.After(5 * time.Second):
			return errors.New("上一轮网盘引擎尚未退出完成")
		}
	}

	mu.Lock()
	if current != nil && current.inW != nil {
		mu.Unlock()
		return errors.New("引擎已经在运行")
	}
	if keyHex != "" {
		_ = os.Setenv("PAN_ENGINE_KEY", keyHex)
	} else {
		_ = os.Unsetenv("PAN_ENGINE_KEY")
	}

	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	nextSession++
	sess := &sessionState{
		id:   nextSession,
		inW:  inW,
		done: make(chan struct{}),
	}
	current = sess
	mu.Unlock()

	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		defer outR.Close()
		sc := bufio.NewScanner(outR)
		sc.Buffer(make([]byte, 64<<10), 64<<20)
		for sc.Scan() {
			h.OnLine(sc.Text())
		}
	}()

	go func() {
		normalReturn := false
		var panicReason string
		defer func() {
			if r := recover(); r != nil {
				panicReason = fmt.Sprintf("panic: %v", r)
			}
			_ = inR.Close()
			_ = outW.Close()
			<-readDone

			mu.Lock()
			wasStopping := sess.stopping
			if current == sess {
				current = nil
			}
			sess.inW = nil
			eh := exitHandler
			mu.Unlock()

			close(sess.done)

			expected := wasStopping || (normalReturn && panicReason == "")
			reason := panicReason
			if !expected && reason == "" {
				reason = "网盘解析组件意外退出"
			}

			// 通过标准行通道发送合成 exit 事件，确保仅依赖 PanBinaryTransport.onLine 的调用方也能感知退出并自动重启。
			if raw, err := json.Marshal(exitEventEnvelope{
				Event: "exit",
				Data: exitEventPayload{
					Expected: expected,
					Reason:   reason,
				},
			}); err == nil {
				h.OnLine(string(raw))
			}
			if eh != nil {
				eh.OnExit(expected, reason)
			}
		}()

		relocateSavedPaths(dataDir, downloadDir)
		engineMain(dataDir, downloadDir, appVersion, inR, outW)
		normalReturn = true
	}()

	return nil
}

// Send 发一行 JSON 请求，如 {"id":1,"method":"listTasks"}。
func Send(line string) error {
	sendMu.Lock()
	defer sendMu.Unlock()

	mu.Lock()
	var w *io.PipeWriter
	if current != nil && !current.stopping {
		w = current.inW
	}
	mu.Unlock()

	if w == nil {
		return errors.New("引擎没有启动")
	}
	payload := strings.TrimRight(line, "\r\n") + "\n"
	_, err := io.WriteString(w, payload)
	return err
}

// Stop 关掉输入管道并等待引擎保存进度后退出（有 5 秒上限，避免阻塞调用方）。
func Stop() {
	mu.Lock()
	sess := current
	var w *io.PipeWriter
	var done chan struct{}
	if sess != nil {
		sess.stopping = true
		w = sess.inW
		sess.inW = nil
		done = sess.done
	}
	mu.Unlock()

	if w != nil {
		_ = w.Close()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(5 * time.Second):
		}
	}
}
