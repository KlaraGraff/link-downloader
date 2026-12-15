// 在 iOS 模拟器里调用 Pan.xcframework：启动引擎，发 ping 和 listTasks，收到两条回复就算通过。
// xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios16.0-simulator -F <xcframework 的模拟器目录> -framework Pan smoke.swift -o pan_smoke
// xcrun simctl spawn <device> $PWD/pan_smoke
import Foundation
import Pan

setvbuf(stdout, nil, _IONBF, 0)

final class Handler: NSObject, PanmobileLineHandlerProtocol {
    var replies = 0
    func onLine(_ line: String?) {
        let l = line ?? ""
        print("SMOKE line: \(l.prefix(300))")
        if l.contains("\"id\":1,") || l.contains("\"id\":2,") {
            replies += 1
            if replies == 2 {
                print("SMOKE PASS: engine answered ping and listTasks")
                exit(0)
            }
        }
    }
}

let base = NSTemporaryDirectory() + "pan-smoke"
try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
let handler = Handler()
var err: NSError?
let t0 = Date()
guard PanmobileStart(base + "/data", base + "/dl", "ios-spike", "", handler, &err) else {
    print("SMOKE FAIL start: \(String(describing: err))")
    exit(1)
}
_ = PanmobileSend("{\"id\":1,\"method\":\"ping\"}", &err)
_ = PanmobileSend("{\"id\":2,\"method\":\"listTasks\"}", &err)
DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
    print("SMOKE FAIL: no replies within 30 s (\(Date().timeIntervalSince(t0)) s)")
    exit(2)
}
dispatchMain()
