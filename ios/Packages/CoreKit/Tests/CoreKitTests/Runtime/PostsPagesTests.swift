import XCTest
#if canImport(WebKit)
import WebKit
#endif
@testable import CoreKit

final class PostsPagesTests: XCTestCase {
    private let own = URL(string: "https://www.douyin.com/user/self?showTab=favorite_collection")!

    func testOnlyListPagesOfTheTwoSitesOpen() {
        XCTAssertEqual(PostsPageRules.origin(of: own.absoluteString), PostsPageRules.douyin)
        XCTAssertEqual(PostsPageRules.origin(of: "https://www.kuaishou.com/profile/3x_a-b"), PostsPageRules.kuaishou)
        for bad in ["http://www.douyin.com/user/self", "https://www.douyin.com.evil.com/", "https://www.douyin.com",
                    "https://www.kuaishou.com/", "https://www.kuaishou.com/profile/a/b", "https://live.kuaishou.com/profile/a",
                    "https://www.kuaishou.com/profile/a\nx"] {
            XCTAssertNil(PostsPageRules.origin(of: bad), bad)
        }
    }

    func testThePageCannotMoveToAnotherSite() {
        let allowed = { (url: String, origin: String) in PostsPageRules.allowsMainFrame(URL(string: url), origin: origin) }
        XCTAssertTrue(allowed("https://m.douyin.com/share/user/1", PostsPageRules.douyin))
        XCTAssertFalse(allowed("http://www.douyin.com/", PostsPageRules.douyin))
        XCTAssertFalse(allowed("https://example.com/", PostsPageRules.douyin))
        XCTAssertTrue(allowed("https://www.kuaishou.com/short-video/3x1?a=b", PostsPageRules.kuaishou))
        XCTAssertFalse(allowed("https://www.kuaishou.com/", PostsPageRules.kuaishou))
        XCTAssertFalse(allowed("https://www.douyin.com/", PostsPageRules.kuaishou))
        XCTAssertFalse(PostsPageRules.allowsMainFrame(nil, origin: PostsPageRules.douyin))
    }

    func testOwnFavouritesNeedOneAccount() throws {
        XCTAssertTrue(PostsPageRules.isPrivate(own.absoluteString))
        XCTAssertTrue(PostsPageRules.isPrivate("https://www.douyin.com/user/self/"))
        XCTAssertFalse(PostsPageRules.isPrivate("https://www.douyin.com/user/selfie"))
        let a = try XCTUnwrap(PostsPageRules.cookie(line: "sessionid=a; Path=/; Domain=.douyin.com", for: own))
        let b = try XCTUnwrap(PostsPageRules.cookie(line: "sessionid=b; Path=/", for: own))
        XCTAssertEqual(PostsPageRules.douyinSession([a, a]), "a")
        XCTAssertNil(PostsPageRules.douyinSession([a, b]))
        XCTAssertNil(PostsPageRules.douyinSession([]))
    }

    func testALoginLineOnlyBecomesACookieOfItsOwnSite() throws {
        let host = try XCTUnwrap(PostsPageRules.cookie(line: "a=1=2; Path=/; Secure; HttpOnly", for: own))
        XCTAssertEqual(host.value, "1=2")
        XCTAssertEqual(host.domain, "www.douyin.com")
        XCTAssertTrue(host.isSecure)
        XCTAssertFalse(PostsPageRules.applies(host, to: URL(string: "https://m.douyin.com/")!))
        let wide = try XCTUnwrap(PostsPageRules.cookie(line: "a=1; Path=/; Domain=douyin.com; Max-Age=60", for: own))
        XCTAssertEqual(wide.domain, ".douyin.com")
        XCTAssertNotNil(wide.expiresDate)
        XCTAssertTrue(PostsPageRules.applies(wide, to: own))
        XCTAssertFalse(PostsPageRules.applies(wide, to: URL(string: "https://notdouyin.com/")!))
        for bad in ["a=1; Domain=.kuaishou.com", "a=1; Domain=com", "a=1; Domain=", "=1", "a"] {
            XCTAssertNil(PostsPageRules.cookie(line: bad, for: own), bad)
        }
    }

    func testALoginThatThePageAlreadyHasIsLeftAlone() throws {
        let login = "sessionid=new; Path=/; Domain=.douyin.com\nttwid=1; Path=/"
        XCTAssertEqual(PostsPageRules.cookiesToLend(login, for: own, stored: []).map(\.name), ["sessionid", "ttwid"])
        let same = try XCTUnwrap(PostsPageRules.cookie(line: "sessionid=new; Path=/", for: own))
        XCTAssertTrue(PostsPageRules.cookiesToLend(login, for: own, stored: [same]).isEmpty)
        let old = try XCTUnwrap(PostsPageRules.cookie(line: "sessionid=old; Path=/", for: own))
        XCTAssertEqual(PostsPageRules.cookiesToLend(login, for: own, stored: [old]).count, 2)
        XCTAssertTrue(PostsPageRules.cookiesToLend("", for: own, stored: []).isEmpty)
    }

    #if canImport(WebKit)
    @MainActor
    func testWebKitAcceptsTheRulesThatBlockVideos() async throws {
        let rules = try await PostsPages.mediaRules()
        XCTAssertNotNil(rules)
    }

    /// The page is a made-up one: nothing is asked of the real site.
    @MainActor
    private func openOwn(_ store: WKWebsiteDataStore) async -> PostsPages? {
        let pages = PostsPages(makeDataStore: { store }, load: { view, url in
            view.loadHTMLString("<title>list</title>", baseURL: url)
        })
        let login = "sessionid=one; Path=/; Domain=.douyin.com; Max-Age=600; Secure; HttpOnly"
        let opened = await pages.open(key: "k", url: own.absoluteString, observer: "window.__seen = 'yes';", login: login)
        return opened ? pages : nil
    }

    @MainActor
    private func answer(_ pages: PostsPages, _ script: String) async -> String {
        for _ in 0..<50 {
            let text = await pages.read(key: "k", script: script)
            if !text.isEmpty { return text }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return ""
    }

    @MainActor
    func testTheObserverRunsAndAClosedPageAnswersNothing() async throws {
        let opened = await openOwn(.nonPersistent())
        let pages = try XCTUnwrap(opened)
        let seen = await answer(pages, "window.__seen || ''")
        XCTAssertEqual(seen, "yes")
        let same = await pages.verifyLogin(key: "k")
        XCTAssertTrue(same)
        pages.close(key: "k")
        let closed = await pages.read(key: "k", script: "'x'")
        let after = await pages.verifyLogin(key: "k")
        XCTAssertEqual(closed, "")
        XCTAssertFalse(after)
    }

    @MainActor
    func testAnotherAccountCannotReadOn() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let opened = await openOwn(store)
        let pages = try XCTUnwrap(opened)
        let other = try XCTUnwrap(PostsPageRules.cookie(line: "sessionid=two; Path=/; Domain=.douyin.com; Secure", for: own))
        await store.httpCookieStore.setCookie(other)
        let text = await pages.read(key: "k", script: "'private'")
        XCTAssertEqual(text, #"{"block":"login"}"#)
        let same = await pages.verifyLogin(key: "k")
        XCTAssertFalse(same)
    }
    #endif
}
