import Foundation
import WebKit
import Capacitor

// 当前文件：iOS 前台版的 FoliaNative 桥，只提供内置在线接口需要的 HTTP 与 Cookie 能力。
// 与 android/.../FoliaNativePlugin.kt 的 httpRequest、cookiesGetAll、cookiesGet、cookiesSet、
// cookiesRemove、cookiesRemoveBatch 对齐；原生播放、壁纸、模组等仍走各自的 Android 实现。

@objc(FoliaNativePlugin)
public class FoliaNativePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "FoliaNativePlugin"
    public let jsName = "FoliaNative"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "httpRequest", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cookiesGetAll", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cookiesGet", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cookiesSet", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cookiesRemove", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cookiesRemoveBatch", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "takeExternalSourceScript", returnType: CAPPluginReturnPromise)
    ]

    private static var pendingSourceScript: [String: String]?

    /// AppDelegate 打开文件时调用：暂存 .js 的文本，等网页起来后由 takeExternalSourceScript 取走。
    public static func noteExternalSourceUrl(_ url: URL) {
        guard url.pathExtension.lowercased() == "js",
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        pendingSourceScript = ["name": url.lastPathComponent, "text": text]
    }

    @objc public func takeExternalSourceScript(_ call: CAPPluginCall) {
        let pending = Self.pendingSourceScript
        Self.pendingSourceScript = nil
        guard let pending = pending else { call.resolve(); return }
        call.resolve(pending)
    }

    private static let defaultMaxResponseBytes = 4 * 1024 * 1024
    // Font archives and background-market images can exceed the 8 MiB default; the
    // explicit maxBytes on those calls still bounds what crosses the bridge.
    private static let hardMaxResponseBytes = 48 * 1024 * 1024
    private static let responseTooLargeMessage = "Native HTTP response exceeds the bridge size limit"
    private static let requiredBodyMethods: Set<String> = ["POST", "PUT", "PATCH"]

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpShouldSetCookies = true
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        configuration.httpCookieAcceptPolicy = .always
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    // MARK: - HTTP

    @objc public func httpRequest(_ call: CAPPluginCall) {
        guard let rawUrl = call.getString("url"), !rawUrl.isEmpty, let url = URL(string: rawUrl) else {
            call.reject("Missing request url")
            return
        }

        let method = call.getString("method", "GET").uppercased()
        let bodyText = call.getString("bodyText", "")
        let bodyBase64 = call.getString("bodyBase64", "")
        let redirect = call.getString("redirect", "follow")
        let responseMode = call.getString("responseMode", "auto")
        let requestedMaxBytes = call.getInt("maxBytes") ?? Self.defaultMaxResponseBytes
        let maxResponseBytes = max(64 * 1024, min(requestedMaxBytes, Self.hardMaxResponseBytes))
        let timeoutMs = call.getInt("timeoutMs") ?? 0

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutMs > 0 ? Double(timeoutMs) / 1000.0 : 45.0

        if let rawHeaders = call.getObject("headers") {
            let headers = rawHeaders as [String: Any]
            for (rawName, rawValue) in headers {
                let name = String(describing: rawName)
                if name.isEmpty { continue }
                // URLSession 会自己算这两个头；调用方传进来的值可能是过期的。
                let lower = name.lowercased()
                if lower == "content-length" || lower == "host" { continue }
                if let value = Self.headerValue(Self.jsString(rawValue)) {
                    request.setValue(value, forHTTPHeaderField: name)
                }
            }
        }

        // 与安卓桥一致：二进位 body 优先，其次文本 body；POST/PUT/PATCH 没有 body 时补一个空 body。
        if !bodyBase64.isEmpty, let data = Data(base64Encoded: bodyBase64) {
            request.httpBody = data
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }
        } else if !bodyText.isEmpty {
            request.httpBody = bodyText.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            }
        } else if Self.requiredBodyMethods.contains(method) {
            request.httpBody = Data()
        }

        let webView = self.webView
        let completion: (URL?, URLResponse?, Error?) -> Void = { location, response, error in
            Self.finishHttpRequest(
                call,
                fileURL: location,
                response: response,
                error: error,
                maxBytes: maxResponseBytes,
                responseMode: responseMode,
                requestURL: url,
                webView: webView
            )
        }

        if redirect == "manual" {
            let configuration = URLSessionConfiguration.default
            configuration.httpShouldSetCookies = true
            configuration.httpCookieStorage = HTTPCookieStorage.shared
            configuration.httpCookieAcceptPolicy = .always
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let manualSession = URLSession(
                configuration: configuration,
                delegate: NoRedirectDelegate(),
                delegateQueue: nil
            )
            manualSession.downloadTask(with: request) { location, response, error in
                Self.finishHttpRequest(
                    call,
                    fileURL: location,
                    response: response,
                    error: error,
                    maxBytes: maxResponseBytes,
                    responseMode: responseMode,
                    requestURL: url,
                    webView: webView
                )
                manualSession.finishTasksAndInvalidate()
            }.resume()
            return
        }

        session.downloadTask(with: request, completionHandler: completion).resume()
    }

    private static func finishHttpRequest(
        _ call: CAPPluginCall,
        fileURL: URL?,
        response: URLResponse?,
        error: Error?,
        maxBytes: Int,
        responseMode: String,
        requestURL: URL,
        webView: WKWebView?
    ) {
        if let error = error {
            call.reject(error.localizedDescription, "HTTP_ERROR", error)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            call.reject("No HTTP response")
            return
        }
        guard let fileURL = fileURL else {
            call.reject("No HTTP response")
            return
        }
        // URLSession 把响应写进临时文件，不在内存里堆整份响应；先看文件大小再决定要不要读进来。
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        if fileSize > Int64(maxBytes) {
            call.reject(responseTooLargeMessage)
            return
        }
        let body: Data
        do {
            body = try Data(contentsOf: fileURL)
        } catch {
            call.reject(error.localizedDescription, "HTTP_BODY_ERROR", error)
            return
        }
        if body.count > maxBytes {
            call.reject(responseTooLargeMessage)
            return
        }

        var result: [String: Any] = [
            "status": http.statusCode,
            "headers": headerEntries(http),
            "byteLength": body.count
        ]
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        if wantsTextPayload(mode: responseMode, contentType: contentType),
           let text = String(data: body, encoding: .utf8) {
            result["bodyText"] = text
        } else {
            result["bodyBase64"] = body.base64EncodedString()
        }
        syncCookiesAfterResponse(requestURL: requestURL, responseURL: http.url, webView: webView)
        call.resolve(result)
    }

    /// URLSession 把响应里的 Set-Cookie 留在 HTTPCookieStorage.shared；WKWebView 用的是另一个罐，
    /// 这里把本次请求相关域的 cookie 补写过去，图片、音频这些 WebView 直连的资源才带得上登录态。
    private static func syncCookiesAfterResponse(requestURL: URL, responseURL: URL?, webView: WKWebView?) {
        guard webView != nil else { return }
        var cookies: [HTTPCookie] = []
        for url in [requestURL, responseURL].compactMap({ $0 }) {
            cookies.append(contentsOf: HTTPCookieStorage.shared.cookies(for: url) ?? [])
        }
        guard !cookies.isEmpty else { return }
        setWebViewCookies(cookies, in: webView) {}
    }

    private static func headerEntries(_ response: HTTPURLResponse) -> [[String: Any]] {
        var entries: [[String: Any]] = []
        for (rawName, rawValue) in response.allHeaderFields {
            let name = String(describing: rawName)
            if let values = rawValue as? [String] {
                for value in values {
                    entries.append(["name": name, "value": value])
                }
            } else {
                entries.append(["name": name, "value": String(describing: rawValue)])
            }
        }
        return entries
    }

    private static func wantsTextPayload(mode: String, contentType: String?) -> Bool {
        let normalizedMode = mode.lowercased()
        if normalizedMode == "base64" { return false }
        if normalizedMode == "text" { return true }
        guard let contentType = contentType?.lowercased(), !contentType.isEmpty else { return false }
        return contentType.hasPrefix("text/")
            || contentType.hasPrefix("application/json")
            || contentType.hasPrefix("application/xml")
            || contentType.hasPrefix("application/javascript")
            || contentType.hasPrefix("application/x-www-form-urlencoded")
            || contentType.contains("+json")
            || contentType.contains("+xml")
    }

    /// URLSession 对头值的字符要求比 JS 严：可见 ASCII 之外的字符按 UTF-8 百分号编码。
    private static func headerValue(_ raw: String) -> String? {
        if raw.isEmpty { return raw }
        var needsEncoding = false
        for scalar in raw.unicodeScalars where scalar.value < 0x20 || scalar.value > 0x7E {
            needsEncoding = true
            break
        }
        if !needsEncoding { return raw }
        var encoded = ""
        for scalar in raw.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                encoded.unicodeScalars.append(scalar)
            } else {
                for byte in String(scalar).utf8 {
                    encoded += String(format: "%%%02X", Int(byte))
                }
            }
        }
        return encoded
    }

    private static func jsString(_ value: Any) -> String {
        if let string = value as? String { return string }
        return String(describing: value)
    }

    // MARK: - Cookies

    @objc public func cookiesGetAll(_ call: CAPPluginCall) {
        let rawUrl = call.getString("url", "")
        let rawDomain = call.getString("domain", "")
        var cookies: [HTTPCookie] = []
        if !rawUrl.isEmpty, let url = URL(string: rawUrl) {
            cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        } else if !rawDomain.isEmpty, let url = Self.urlForDomain(rawDomain) {
            cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        }
        call.resolve(["cookies": cookies.map { Self.describeCookie($0) }])
    }

    @objc public func cookiesGet(_ call: CAPPluginCall) {
        guard let name = call.getString("name"), !name.isEmpty else {
            call.reject("Missing cookie name")
            return
        }
        let rawUrl = call.getString("url", "https://localhost/")
        let cookies = URL(string: rawUrl).flatMap { HTTPCookieStorage.shared.cookies(for: $0) } ?? []
        if let cookie = cookies.first(where: { $0.name == name }) {
            call.resolve(["cookie": Self.describeCookie(cookie)])
        } else {
            call.resolve(["cookie": NSNull()])
        }
    }

    @objc public func cookiesSet(_ call: CAPPluginCall) {
        guard let rawUrl = call.getString("url"), !rawUrl.isEmpty,
              let url = URL(string: rawUrl),
              let name = call.getString("name"), !name.isEmpty else {
            call.reject("Cookie url and name are required")
            return
        }
        let value = call.getString("value", "")
        let domain = call.getString("domain", "")
        let path = call.getString("path", "/")
        var field = "\(name)=\(value)"
        if !domain.isEmpty { field += "; Domain=\(domain)" }
        if !path.isEmpty { field += "; Path=\(path)" }
        if call.getBool("secure", false) { field += "; Secure" }
        if call.getBool("httpOnly", false) { field += "; HttpOnly" }
        if let expiration = call.getDouble("expirationDate") {
            let maxAge = max(0, Int(expiration - Date().timeIntervalSince1970))
            field += "; Max-Age=\(maxAge)"
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: url)
        guard !cookies.isEmpty else {
            call.resolve(["ok": false])
            return
        }
        HTTPCookieStorage.shared.setCookies(cookies, for: url, mainDocumentURL: nil)
        Self.setWebViewCookies(cookies, in: webView) {
            call.resolve(["ok": true])
        }
    }

    @objc public func cookiesRemove(_ call: CAPPluginCall) {
        guard let rawUrl = call.getString("url"), !rawUrl.isEmpty,
              let name = call.getString("name"), !name.isEmpty else {
            call.reject("Cookie url and name are required")
            return
        }
        guard let url = Self.urlForDomain(rawUrl) else {
            call.resolve(["ok": true])
            return
        }
        Self.removeSharedCookies(name: name, host: Self.hostOf(url))
        let host = Self.hostOf(url)
        Self.removeWebViewCookies(in: webView, matching: { cookie in
            cookie.name == name && Self.host(host, matchesCookieDomain: cookie.domain)
        }) {
            call.resolve(["ok": true])
        }
    }

    @objc public func cookiesRemoveBatch(_ call: CAPPluginCall) {
        let entries = call.getArray("entries", [String: Any].self) ?? []
        var removed = 0
        var targets: [(name: String, host: String)] = []
        for entry in entries {
            let rawUrl = Self.jsString(entry["url"] ?? "")
            let name = Self.jsString(entry["name"] ?? "")
            if rawUrl.isEmpty || name.isEmpty { continue }
            guard let url = Self.urlForDomain(rawUrl) else { continue }
            let host = Self.hostOf(url)
            if host.isEmpty { continue }
            Self.removeSharedCookies(name: name, host: host)
            targets.append((name, host))
            removed += 1
        }
        guard !targets.isEmpty else {
            call.resolve(["ok": true, "removed": removed])
            return
        }
        Self.removeWebViewCookies(in: webView, matching: { cookie in
                targets.contains { target in
                    cookie.name == target.name && Self.host(target.host, matchesCookieDomain: cookie.domain)
                }
        }) {
            call.resolve(["ok": true, "removed": removed])
            }
    }

    private static func describeCookie(_ cookie: HTTPCookie) -> [String: Any] {
        var payload: [String: Any] = [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "secure": cookie.isSecure,
            "httpOnly": cookie.isHTTPOnly,
            "session": cookie.expiresDate == nil
        ]
        if let expires = cookie.expiresDate {
            payload["expirationDate"] = expires.timeIntervalSince1970
        }
        return payload
    }

    /// 接受完整 URL、裸域名，或带前导点的域名（内置接口的 host 清单两种都传）。
    private static func urlForDomain(_ raw: String) -> URL? {
        if let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while host.hasPrefix(".") { host.removeFirst() }
        if host.isEmpty { return nil }
        return URL(string: "https://\(host)/")
    }

    private static func hostOf(_ url: URL) -> String {
        (url.host ?? "").lowercased()
    }

    private static func host(_ host: String, matchesCookieDomain domain: String) -> Bool {
        var cookieDomain = domain.lowercased()
        while cookieDomain.hasPrefix(".") { cookieDomain.removeFirst() }
        if cookieDomain.isEmpty { return false }
        return host == cookieDomain || host.hasSuffix("." + cookieDomain)
    }

    private static func removeSharedCookies(name: String, host: String) {
        let storage = HTTPCookieStorage.shared
        for cookie in storage.cookies ?? [] where cookie.name == name && Self.host(host, matchesCookieDomain: cookie.domain) {
            storage.deleteCookie(cookie)
        }
    }

    private static func setWebViewCookies(
        _ cookies: [HTTPCookie],
        in webView: WKWebView?,
        completion: @escaping () -> Void
    ) {
        guard let webView = webView, !cookies.isEmpty else {
            completion()
            return
        }
        DispatchQueue.main.async {
            let store = webView.configuration.websiteDataStore.httpCookieStore
            let group = DispatchGroup()
            for cookie in cookies {
                group.enter()
                store.setCookie(cookie) { group.leave() }
            }
            group.notify(queue: .main) { completion() }
        }
    }

    private static func removeWebViewCookies(
        in webView: WKWebView?,
        matching predicate: @escaping (HTTPCookie) -> Bool,
        completion: @escaping () -> Void
    ) {
        guard let webView = webView else {
            completion()
            return
        }
        DispatchQueue.main.async {
            let store = webView.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { cookies in
                let group = DispatchGroup()
                for cookie in cookies where predicate(cookie) {
                    group.enter()
                    store.delete(cookie) { group.leave() }
                }
                group.notify(queue: .main) { completion() }
            }
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
