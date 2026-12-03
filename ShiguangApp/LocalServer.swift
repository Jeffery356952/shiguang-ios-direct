import Foundation
import Darwin

struct LocalRequest {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
}

enum LocalServerError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let m): return m }
    }
}

/// Serves the bundled H5 client from 127.0.0.1 and proxies the few REST
/// endpoints to the real game server, so the WebView stays same-origin and
/// cookies keep working while every static asset comes from the app bundle.
final class LocalServer {
    static let shared = LocalServer()

    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "shiguang.local.accept", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "shiguang.local.work", qos: .userInitiated, attributes: .concurrent)
    private let docRoot: String
    private let upstream = "http://43.143.67.119"
    private let session: URLSession

    private init() {
        docRoot = (Bundle.main.resourcePath ?? "") + "/client"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalServerError.message("socket failed") }
        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw LocalServerError.message("bind failed")
        }
        guard Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            throw LocalServerError.message("listen failed")
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        port = UInt16(bigEndian: actual.sin_port)
        listenFD = fd
        acceptQueue.async { [weak self] in self?.acceptLoop() }
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            workQueue.async { [weak self] in self?.handle(client) }
        }
    }

    private func handle(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 20, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let req = readRequest(fd) else { return }
        let pathOnly = req.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? req.target

        if pathOnly == "/health" || pathOnly.hasPrefix("/player/") || pathOnly.hasPrefix("/server/") {
            proxy(fd, request: req)
        } else {
            serveStatic(fd, request: req)
        }
    }

    private func readRequest(_ fd: Int32) -> LocalRequest? {
        var raw = Data()
        let marker = Data("\r\n\r\n".utf8)
        var headerEnd: Int?
        var buf = [UInt8](repeating: 0, count: 16384)

        while raw.count < 65536 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { return nil }
            raw.append(buf, count: n)
            if let r = raw.range(of: marker) {
                headerEnd = r.upperBound
                break
            }
        }
        guard let end = headerEnd else { return nil }

        let headData = Data(raw[..<(end - 4)])
        let headStr = String(data: headData, encoding: .utf8) ?? ""
        var lines = headStr.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }

        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count >= 3 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<idx]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        var body = Data(raw[end...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let want = min(buf.count, length - body.count)
            let n = Darwin.recv(fd, &buf, want, 0)
            if n <= 0 { break }
            body.append(buf, count: n)
        }

        return LocalRequest(method: method, target: target, headers: headers, body: body)
    }

    private func serveStatic(_ fd: Int32, request: LocalRequest) {
        var path = request.target
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        path = path.removingPercentEncoding ?? path
        if path.isEmpty || path == "/" { path = "/index.html" }
        if path.hasPrefix("/new_cn_31/") { path = "/cdn" + path }

        let comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if comps.contains("..") {
            sendSimple(fd, status: 403, text: "forbidden")
            return
        }

        var filePath = docRoot + "/" + comps.joined(separator: "/")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir) else {
            sendSimple(fd, status: 404, text: "not found")
            return
        }
        if isDir.boolValue { filePath += "/index.html" }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let sizeNum = attrs[.size] as? NSNumber else {
            sendSimple(fd, status: 404, text: "not found")
            return
        }
        let size = sizeNum.int64Value
        guard size > 0 else {
            sendSimple(fd, status: 200, text: "")
            return
        }

        var start: Int64 = 0
        var end = size - 1
        var partial = false
        if let range = request.headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if spec.count == 2 {
                if let s = Int64(spec[0]) { start = s }
                if let e = Int64(spec[1]), e >= start { end = min(e, size - 1) }
                if start <= end { partial = true }
            }
        }
        if start >= size {
            sendSimple(fd, status: 416, text: "range not satisfiable")
            return
        }

        let length = end - start + 1
        let ext = (filePath as NSString).pathExtension.lowercased()
        var head = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
        head += "Content-Type: \(mime(ext))\r\n"
        head += "Content-Length: \(length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if partial { head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        head += "Cache-Control: \(ext == "html" || ext == "js" ? "no-cache" : "public, max-age=3600")\r\n"
        head += "Connection: close\r\n\r\n"
        guard sendAll(fd, Data(head.utf8)) else { return }
        if request.method == "HEAD" { return }

        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: filePath)) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(start))

        var remaining = length
        let chunk = 256 * 1024
        while remaining > 0 {
            let want = Int(min(Int64(chunk), remaining))
            let data = fh.readData(ofLength: want)
            if data.isEmpty { break }
            if !sendAll(fd, data) { break }
            remaining -= Int64(data.count)
        }
    }

    private func proxy(_ fd: Int32, request: LocalRequest) {
        guard let url = URL(string: upstream + request.target) else {
            sendSimple(fd, status: 502, text: "bad upstream url")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = request.method
        req.timeoutInterval = 30
        for (key, value) in request.headers {
            switch key {
            case "host", "connection", "content-length", "accept-encoding", "origin", "referer":
                continue
            default:
                req.setValue(value, forHTTPHeaderField: key)
            }
        }
        // Keep the upstream response uncompressed so Content-Length stays exact.
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !request.body.isEmpty && request.method != "GET" && request.method != "HEAD" {
            req.httpBody = request.body
        }

        let sem = DispatchSemaphore(value: 0)
        var respData: Data?
        var resp: HTTPURLResponse?
        var respError: Error?
        session.dataTask(with: req) { data, response, error in
            respData = data
            resp = response as? HTTPURLResponse
            respError = error
            sem.signal()
        }.resume()

        if sem.wait(timeout: .now() + 35) == .timedOut {
            sendSimple(fd, status: 504, text: "upstream timeout")
            return
        }
        guard respError == nil, let response = resp else {
            sendSimple(fd, status: 502, text: "upstream error")
            return
        }

        let body = respData ?? Data()
        var head = "HTTP/1.1 \(response.statusCode) \(statusText(response.statusCode))\r\n"
        var hasType = false
        for (rawKey, rawValue) in response.allHeaderFields {
            let key = String(describing: rawKey).lowercased()
            let value = String(describing: rawValue)
            switch key {
            case "content-type":
                hasType = true
                head += "Content-Type: \(value)\r\n"
            case "set-cookie":
                head += "Set-Cookie: \(value)\r\n"
            case "cache-control":
                head += "Cache-Control: \(value)\r\n"
            case "location":
                head += "Location: \(value)\r\n"
            default:
                break
            }
        }
        if !hasType { head += "Content-Type: application/json; charset=utf-8\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"

        guard sendAll(fd, Data(head.utf8)) else { return }
        if request.method != "HEAD" { _ = sendAll(fd, body) }
    }

    private func sendSimple(_ fd: Int32, status: Int, text: String) {
        let body = Data(text.utf8)
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        head += "Content-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        _ = sendAll(fd, Data(head.utf8))
        _ = sendAll(fd, body)
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        if data.isEmpty { return true }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 504: return "Gateway Timeout"
        default: return "OK"
        }
    }

    private func mime(_ ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "mp4": return "video/mp4"
        case "wasm": return "application/wasm"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "atlas", "skel", "fnt", "plist", "txt": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }
}
