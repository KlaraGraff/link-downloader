package engine

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// 文件应有 1000 字节，服务器却用 200 给了更长的网页。
func TestWrongPageIsNotTheFile(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Header().Set("Content-Length", "5011")
		fmt.Fprint(w, "<html>error"+strings.Repeat("x", 5000))
	}))
	defer srv.Close()
	p := filepath.Join(t.TempDir(), "sub.srt")
	c, _ := NewHTTPClient("")
	d := New(Options{Path: p, Conns: 8, Client: c, MaxRetries: 1}, func(context.Context, bool) (*Source, error) {
		return &Source{URL: srv.URL, Size: 1000}, nil
	}, State{})
	err := d.Run(context.Background())
	b, _ := os.ReadFile(p)
	if err == nil {
		t.Fatalf("success with %d bytes of the wrong content: %.20q", len(b), b)
	}
}

// 分段下载途中，服务器上的文件换成了另一个大小的。
func TestFileReplacedDuringDownload(t *testing.T) {
	a, b := bytes.Repeat([]byte("A"), 8<<20), bytes.Repeat([]byte("B"), 9<<20)
	var n atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		cur := a
		if n.Add(1) > 3 {
			cur = b
		}
		w.Header().Set("ETag", fmt.Sprintf(`"%d"`, len(cur)))
		http.ServeContent(w, r, "x.bin", time.Unix(int64(len(cur)), 0), bytes.NewReader(cur))
	}))
	defer srv.Close()
	p := filepath.Join(t.TempDir(), "x.bin")
	c, _ := NewHTTPClient("")
	d := New(Options{Path: p, Conns: 2, Client: c}, func(context.Context, bool) (*Source, error) {
		return &Source{URL: srv.URL, Size: int64(len(a)), MaxChunk: 1 << 20}, nil
	}, State{})
	err := d.Run(context.Background())
	got, _ := os.ReadFile(p)
	if err == nil {
		t.Fatalf("success with mixed content: A=%d B=%d", bytes.Count(got, []byte("A")), bytes.Count(got, []byte("B")))
	}
}

// 正常的 206 之间夹了一次 200 网页（登录页、错误页）。
func TestStrayPageKeepsProgress(t *testing.T) {
	data := bytes.Repeat([]byte("D"), 16<<20)
	var n, sent, noRange atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) == 13 {
			fmt.Fprint(w, "<html>busy</html>")
			return
		}
		if r.Header.Get("Range") == "" {
			noRange.Add(1)
		}
		cw := &countW{ResponseWriter: w, n: &sent}
		http.ServeContent(cw, r, "x.bin", time.Unix(1, 0), bytes.NewReader(data))
	}))
	defer srv.Close()
	p := filepath.Join(t.TempDir(), "x.bin")
	c, _ := NewHTTPClient("")
	d := New(Options{Path: p, Conns: 1, Client: c}, func(context.Context, bool) (*Source, error) {
		return &Source{URL: srv.URL, Size: int64(len(data)), MaxChunk: 1 << 20}, nil
	}, State{})
	err := d.Run(context.Background())
	if err != nil || sent.Load() > int64(len(data)) || noRange.Load() > 0 {
		t.Fatalf("err=%v, file 16 MiB, transferred %.1f MiB, requests without Range=%d", err, float64(sent.Load())/(1<<20), noRange.Load())
	}
}

type countW struct {
	http.ResponseWriter
	n *atomic.Int64
}

func (c *countW) Write(b []byte) (int, error) {
	c.n.Add(int64(len(b)))
	return c.ResponseWriter.Write(b)
}

// 地址失效后一直返回 200 网页：要报错结束，并保留进度。
func TestExpiredLinkPageEnds(t *testing.T) {
	data := bytes.Repeat([]byte("D"), 16<<20)
	var n atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) > 12 {
			fmt.Fprint(w, "<html>expired</html>")
			w.(http.Flusher).Flush() // 不带 Content-Length
			return
		}
		http.ServeContent(w, r, "x.bin", time.Unix(1, 0), bytes.NewReader(data))
	}))
	defer srv.Close()
	p := filepath.Join(t.TempDir(), "x.bin")
	c, _ := NewHTTPClient("")
	d := New(Options{Path: p, Conns: 1, Client: c, MaxRetries: 2}, func(context.Context, bool) (*Source, error) {
		return &Source{URL: srv.URL, Size: int64(len(data)), MaxChunk: 1 << 20}, nil
	}, State{})
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	err := d.Run(ctx)
	st := d.State()
	head := make([]byte, 21)
	f, _ := os.Open(p)
	f.Read(head)
	f.Close() // 不关的话 Windows 删不掉临时目录
	if ctx.Err() != nil || d.Downloaded() < 11<<20 {
		t.Fatalf("err=%v requests=%d downloaded=%d segs=%v head=%q", err, n.Load(), d.Downloaded(), st.Segments, head)
	}
}

// 这些回答都正常：没有 ETag，总大小写成 *，中途换地址，或者后来不再支持分段但给出整个文件。
func TestUsualAnswersStillWork(t *testing.T) {
	data := make([]byte, 8<<20)
	for i := range data {
		data[i] = byte(i * 7 >> 3)
	}
	for _, kind := range []string{"no etag", "unknown total", "new address", "whole file later", "never ranges", "never ranges, no length"} {
		t.Run(kind, func(t *testing.T) {
			var n atomic.Int64
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				i := n.Add(1)
				switch {
				case kind == "new address" && i > 3 && r.URL.Path == "/":
					w.WriteHeader(http.StatusForbidden)
				case strings.HasPrefix(kind, "never") || kind == "whole file later" && i > 3:
					if !strings.Contains(kind, "no length") {
						w.Header().Set("Content-Length", fmt.Sprint(len(data)))
					}
					w.Write(data)
				case kind == "unknown total":
					var a, b int
					fmt.Sscanf(r.Header.Get("Range"), "bytes=%d-%d", &a, &b)
					w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/*", a, b))
					w.WriteHeader(http.StatusPartialContent)
					w.Write(data[a : b+1])
				default:
					http.ServeContent(w, r, "x.bin", time.Time{}, bytes.NewReader(data))
				}
			}))
			defer srv.Close()
			p := filepath.Join(t.TempDir(), "x.bin")
			c, _ := NewHTTPClient("")
			d := New(Options{Path: p, Conns: 2, Client: c, MaxRetries: 2}, func(_ context.Context, refresh bool) (*Source, error) {
				url := srv.URL + "/"
				if refresh {
					url += "new"
				}
				return &Source{URL: url, Size: int64(len(data)), MaxChunk: 1 << 20}, nil
			}, State{})
			if err := d.Run(context.Background()); err != nil {
				t.Fatal(err)
			}
			if got, _ := os.ReadFile(p); !bytes.Equal(got, data) {
				t.Fatal("wrong content")
			}
		})
	}
}

// 一共三次运行：先下一部分，再换成网页，最后恢复正常。网页那次要报错，文件和进度都留着。
func TestPageOnResumeKeepsPartial(t *testing.T) {
	data := bytes.Repeat([]byte("D"), 8<<20)
	page := "<html>expired</html>"
	for _, kind := range []string{"probe", "probe, no length", "known size, no length"} {
		t.Run(kind, func(t *testing.T) {
			var n, mode atomic.Int64 // mode：0 下到一半断开，1 网页，2 正常
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch i := n.Add(1); {
				case mode.Load() == 1:
					if strings.Contains(kind, "no length") {
						w.(http.Flusher).Flush()
					}
					fmt.Fprint(w, page)
				case mode.Load() == 0 && i > 4:
					w.WriteHeader(http.StatusBadRequest)
				default:
					http.ServeContent(w, r, "x.bin", time.Time{}, bytes.NewReader(data))
				}
			}))
			defer srv.Close()
			p := filepath.Join(t.TempDir(), "x.bin")
			c, _ := NewHTTPClient("")
			var st State
			run := func(m int64) (*Download, error) {
				mode.Store(m)
				d := New(Options{Path: p, Conns: 1, Client: c, MaxRetries: 1}, func(ctx context.Context, _ bool) (*Source, error) {
					src := &Source{URL: srv.URL, Size: int64(len(data)), MaxChunk: 1 << 20}
					if strings.HasPrefix(kind, "probe") {
						info, err := Probe(ctx, c, srv.URL, nil)
						if err != nil {
							return nil, err
						}
						src.Size, src.NoRange = info.Size, !info.Ranges
					}
					return src, nil
				}, st)
				err := d.Run(context.Background())
				st = d.State()
				return d, err
			}
			d, err := run(0)
			had := d.Downloaded()
			if err == nil || had == 0 {
				t.Fatalf("err=%v had=%d", err, had)
			}
			if d, err = run(1); err == nil || d.Downloaded() != had {
				t.Fatalf("err=%v downloaded=%d, had %d", err, d.Downloaded(), had)
			}
			if _, err = run(2); err != nil {
				t.Fatal(err)
			}
			if got, _ := os.ReadFile(p); !bytes.Equal(got, data) {
				t.Fatal("wrong content")
			}
		})
	}
}

// 第一个回答是没写长度的网页，后面都正常：网页不能留在文件开头。
func TestFirstPageIsNotKept(t *testing.T) {
	data := bytes.Repeat([]byte("D"), 1<<20)
	var n atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) == 1 {
			w.(http.Flusher).Flush()
			fmt.Fprint(w, "<html>busy</html>")
			return
		}
		http.ServeContent(w, r, "x.bin", time.Time{}, bytes.NewReader(data))
	}))
	defer srv.Close()
	p := filepath.Join(t.TempDir(), "x.bin")
	c, _ := NewHTTPClient("")
	d := New(Options{Path: p, Conns: 1, Client: c}, func(context.Context, bool) (*Source, error) {
		return &Source{URL: srv.URL, Size: int64(len(data))}, nil
	}, State{})
	if err := d.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(p); !bytes.Equal(got, data) || d.Downloaded() != int64(len(data)) {
		t.Fatalf("head=%.20q downloaded=%d", got, d.Downloaded())
	}
}

// 服务器从不说总大小：下完后改名失败（如磁盘满），再试一次要能重新下完，不能当成文件变了。
func TestUnknownSizeRunsAgain(t *testing.T) {
	data := bytes.Repeat([]byte("D"), 300<<10)
	for _, partial := range []bool{false, true} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if partial {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes 0-%d/*", len(data)-1))
				w.WriteHeader(http.StatusPartialContent)
			}
			w.(http.Flusher).Flush()
			w.Write(data)
		}))
		defer srv.Close()
		p := filepath.Join(t.TempDir(), "x.bin")
		c, _ := NewHTTPClient("")
		var st State
		for range 2 {
			d := New(Options{Path: p, Conns: 1, Client: c}, func(context.Context, bool) (*Source, error) {
				return &Source{URL: srv.URL, Size: -1}, nil
			}, st)
			if err := d.Run(context.Background()); err != nil {
				t.Fatal(err)
			}
			st = d.State()
			if got, _ := os.ReadFile(p); !bytes.Equal(got, data) {
				t.Fatal("wrong content")
			}
		}
	}
}
