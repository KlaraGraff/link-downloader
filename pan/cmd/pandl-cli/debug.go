package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// debugBaiduVIP 用测试用的百度账号调用几个账号接口，只打印和会员相关的字段（不打印 cookie）。
// 用来排查“会员识别不对”这类问题。
func debugBaiduVIP() {
	acc, ok := store.Get("baidu")
	if !ok {
		exitIf(fmt.Errorf("测试账号缺少百度网盘"))
	}
	var parts []string
	for k, v := range acc.Cookies {
		parts = append(parts, k+"="+v)
	}
	cookie := strings.Join(parts, "; ")
	urls := []string{
		"https://pan.baidu.com/api/loginStatus?clienttype=0&app_id=250528&web=1&channel=chunlei",
		"https://pan.baidu.com/rest/2.0/membership/user?clienttype=0&app_id=250528&web=1&channel=chunlei&method=query",
		"https://pan.baidu.com/rest/2.0/membership/user/info?clienttype=0&app_id=250528&web=1&channel=chunlei&method=query",
		`https://pan.baidu.com/api/gettemplatevariable?clienttype=0&app_id=250528&web=1&fields=["is_svip","is_vip","vip_level","is_evip","loginstate"]`,
	}
	for _, u := range urls {
		req, _ := http.NewRequest("GET", u, nil)
		req.Header.Set("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36")
		req.Header.Set("Referer", "https://pan.baidu.com/disk/home")
		req.Header.Set("Cookie", cookie)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			fmt.Println("接口请求失败")
			continue
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		var v any
		json.Unmarshal(b, &v)
		printVIP(v)
	}
}

// Only known names with scalar numeric or boolean values are safe. Even
// parent keys and server error messages may contain credentials.
func printVIP(v any) {
	switch x := v.(type) {
	case map[string]any:
		for k, value := range x {
			switch k {
			case "is_svip", "is_vip", "vip_level", "is_evip", "loginstate", "errno", "error_code", "vip_type", "level":
				switch value.(type) {
				case bool, float64:
					fmt.Printf("  %s = %v\n", k, value)
				}
			}
			printVIP(value)
		}
	case []any:
		for _, value := range x {
			printVIP(value)
		}
	}
}
