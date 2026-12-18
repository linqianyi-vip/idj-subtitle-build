import UIKit
import AVFoundation
import Compression

// INSAV-style online subtitles injected into the i短剧 player:
// glass "字幕" capsule aligned with the player's bottom dock, cue label
// over the video, panel matching the player's dark glass style.

struct Cue { var start: Double; var end: Double; var text: String }
struct Cand { var name: String; var url: String; var source: String; var language: String; var ext: String; var score: Double; var exact: Bool }

enum CodeFinder {
    static let regexes: [NSRegularExpression] = [
        #"(?i)FC2[\s_\-]?PPV[\s_\-]?\d{4,}"#,
        #"(?i)\b[A-Z]{2,6}[\-_]\d{2,6}\b"#,
        #"\b\d{6}[\-_]\d{2,4}\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    // Weighted candidates: title-like strings (code at start, CJK text, large font)
    // outrank stray codes in recommendation rows.
    static func extract(from weighted: [(String, Double)]) -> String? {
        var scores: [String: Double] = [:]
        var order: [String] = []
        for (str, weight) in weighted where !str.isEmpty && str.count < 600 {
            let ns = str as NSString
            let hasCJK = str.unicodeScalars.contains { (0x4E00...0x9FFF).contains(Int($0.value)) }
            for re in regexes {
                for m in re.matches(in: str, range: NSRange(location: 0, length: ns.length)) {
                    let c = ns.substring(with: m.range).uppercased()
                        .replacingOccurrences(of: "_", with: "-")
                        .replacingOccurrences(of: " ", with: "-")
                    var sc = weight
                    if m.range.location <= 2 { sc += 5 }
                    if hasCJK { sc += 3 }
                    if scores[c] == nil { order.append(c) }
                    scores[c, default: 0] += sc
                }
            }
        }
        return order.max { (scores[$0] ?? 0) < (scores[$1] ?? 0) }
    }
    static func extract(from strings: [String]) -> String? {
        extract(from: strings.map { ($0, 1.0) })
    }
}

enum Parser {
    static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8), !s.isEmpty { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        return String(decoding: data, as: UTF8.self)
    }
    private static func clean(_ s: String) -> String {
        var t = s
        t = t.replacingOccurrences(of: #"\\[Nn]"#, with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&amp;", with: "&")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func parse(_ raw: String) -> [Cue] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.contains("[Events]") || text.contains("Dialogue:") { return parseASS(text) }
        return parseSRT(text)
    }
    private static func parseSRT(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let re = try! NSRegularExpression(pattern: #"(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})\s*-->\s*(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})"#)
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let line = lines[ti]
            guard let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { continue }
            func g(_ i: Int) -> Double {
                guard let r = Range(m.range(at: i), in: line) else { return 0 }
                return Double(line[r]) ?? 0
            }
            func frac(_ i: Int) -> Double {
                guard let r = Range(m.range(at: i), in: line) else { return 0 }
                return Double("0." + line[r]) ?? 0
            }
            let start = g(1) * 3600 + g(2) * 60 + g(3) + frac(4)
            let end = g(5) * 3600 + g(6) * 60 + g(7) + frac(8)
            let body = clean(lines[(ti + 1)...].joined(separator: "\n"))
            if !body.isEmpty && end > start { cues.append(Cue(start: start, end: end, text: body)) }
        }
        return cues.sorted { $0.start < $1.start }
    }
    private static func parseASS(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        var format = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        func t(_ s: String) -> Double {
            let p = s.trimmingCharacters(in: .whitespaces).split(separator: ":")
            guard p.count == 3 else { return 0 }
            let h: Double = Double(p[0]) ?? 0
            let m: Double = Double(p[1]) ?? 0
            let sec: Double = Double(p[2]) ?? 0
            return h * 3600 + m * 60 + sec
        }
        var inEvents = false
        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("[") { inEvents = line.lowercased().hasPrefix("[events]"); continue }
            if line.hasPrefix("Format:"), inEvents {
                let parsed = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if !parsed.isEmpty { format = parsed }
            } else if line.hasPrefix("Dialogue:") {
                let rest = String(line.dropFirst(9))
                var fields: [String] = []
                var cur = rest
                for _ in 0..<max(0, format.count - 1) {
                    if let idx = cur.firstIndex(of: ",") {
                        fields.append(String(cur[..<idx])); cur = String(cur[cur.index(after: idx)...])
                    } else { break }
                }
                fields.append(cur)
                func field(_ n: String) -> String {
                    guard let i = format.firstIndex(of: n), i < fields.count else { return "" }
                    return fields[i]
                }
                let start = t(field("start")), end = t(field("end"))
                let body = clean(field("text"))
                if !body.isEmpty && end > start { cues.append(Cue(start: start, end: end, text: body)) }
            }
        }
        return cues.sorted { $0.start < $1.start }
    }
}

enum Service {
    static func get(_ urlString: String, timeout: TimeInterval = 12, completion: @escaping (Data?) -> Void) {
        guard let url = URL(string: urlString) else { completion(nil); return }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { completion(nil); return }
            completion(data)
        }.resume()
    }
    static func search(code: String, completion: @escaping ([Cand]) -> Void) {
        let group = DispatchGroup()
        var all: [Cand] = []
        let lock = NSLock()
        func add(_ r: [Cand]) { lock.lock(); all += r; lock.unlock() }
        group.enter(); xunlei(code: code) { add($0); group.leave() }
        group.enter(); subtitleCat(code: code) { add($0); group.leave() }
        group.enter(); assrt(code: code) { add($0); group.leave() }
        group.enter(); subhd(code: code) { add($0); group.leave() }
        group.enter(); zimuku(code: code) { add($0); group.leave() }
        DispatchQueue.global().async {
            _ = group.wait(timeout: .now() + 16)
            lock.lock(); let snapshot = all; lock.unlock()
            var seenURL = Set<String>()
            var seenName = Set<String>()
            let out = snapshot.filter {
                let nameKey = $0.name.lowercased().replacingOccurrences(of: " ", with: "") + "|" + $0.ext.lowercased()
                return seenURL.insert($0.url).inserted && seenName.insert(nameKey).inserted
            }.sorted {
                if $0.exact != $1.exact { return $0.exact }
                let la = $0.language.contains("简") ? 0 : ($0.language.contains("繁") ? 1 : 2)
                let lb = $1.language.contains("简") ? 0 : ($1.language.contains("繁") ? 1 : 2)
                if la != lb { return la < lb }
                return $0.score > $1.score
            }
            DispatchQueue.main.async { completion(out) }
        }
    }
    private static func assrt(code: String, completion: @escaping ([Cand]) -> Void) {
        let token = (UserDefaults.standard.string(forKey: "idjsub.assrtToken") ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { completion([]); return }
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        let t = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        get("https://api.assrt.net/v1/sub/search?token=\(t)&q=\(q)", timeout: 10) { data in
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sub = obj["sub"] as? [String: Any] else { completion([]); return }
            var subs: [[String: Any]] = []
            if let arr = sub["subs"] as? [[String: Any]] { subs = arr }
            else if let dict = sub["subs"] as? [String: Any] { subs = dict.values.compactMap { $0 as? [String: Any] } }
            let ids = subs.prefix(5).compactMap { ($0["id"] as? Int).map(String.init) ?? ($0["id"] as? String) }
            if ids.isEmpty { completion([]); return }
            let group = DispatchGroup()
            var out: [Cand] = []
            let lock = NSLock()
            for id in ids {
                group.enter()
                get("https://api.assrt.net/v1/sub/detail?token=\(t)&id=\(id)", timeout: 10) { d in
                    defer { group.leave() }
                    guard let d,
                          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let s2 = o["sub"] as? [String: Any] else { return }
                    var details: [[String: Any]] = []
                    if let arr = s2["subs"] as? [[String: Any]] { details = arr }
                    else if let dict = s2["subs"] as? [String: Any] { details = dict.values.compactMap { $0 as? [String: Any] } }
                    for det in details {
                        let lang = (det["lang"] as? [String: Any])?["desc"] as? String ?? "中文"
                        for f in (det["filelist"] as? [[String: Any]]) ?? [] {
                            guard let name = f["f"] as? String, let url = f["url"] as? String else { continue }
                            let ext = (name as NSString).pathExtension.lowercased()
                            guard ["srt", "ass", "vtt"].contains(ext) else { continue }
                            let exact = name.uppercased().contains(code.uppercased())
                            lock.lock()
                            out.append(Cand(name: name, url: url, source: "射手", language: lang,
                                            ext: ext, score: 8, exact: exact))
                            lock.unlock()
                        }
                    }
                }
            }
            group.notify(queue: .main) { completion(out) }
        }
    }
    private static func subhd(code: String, completion: @escaping ([Cand]) -> Void) {
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? code
        get("https://subhd.tv/search/\(q)", timeout: 12) { data in
            guard let data else { completion([]); return }
            let html = String(decoding: data, as: UTF8.self)
            let re = try! NSRegularExpression(pattern: #"href='/a/([A-Za-z0-9]+)'[^>]*>\s*([^<]{2,120})"#)
            var out: [Cand] = []
            var seen = Set<String>()
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let r1 = Range(m.range(at: 1), in: html), let r2 = Range(m.range(at: 2), in: html) else { continue }
                let sid = String(html[r1])
                let name = String(html[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard seen.insert(sid).inserted, name.count > 2 else { continue }
                let exact = name.uppercased().contains(code.uppercased())
                let lang = name.contains("简体") || name.contains("简") ? "简体" : (name.contains("繁") ? "繁体" : "中文")
                out.append(Cand(name: name, url: "subhd://\(sid)", source: "SubHD", language: lang,
                                ext: "ass", score: 3, exact: exact))
                if out.count >= 8 { break }
            }
            completion(out)
        }
    }
    private static func zimuku(code: String, completion: @escaping ([Cand]) -> Void) {
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        get("https://zimuku.org/search?q=\(q)", timeout: 12) { data in
            guard let data else { completion([]); return }
            let html = String(decoding: data, as: UTF8.self)
            if html.contains("网站防火墙") || html.contains("captcha") { completion([]); return }
            let re = try! NSRegularExpression(pattern: #"href="(/detail/\d+\.html)"[^>]*>([^<]{2,120})"#)
            var pages: [(String, String)] = []
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let r1 = Range(m.range(at: 1), in: html), let r2 = Range(m.range(at: 2), in: html) else { continue }
                let p = "https://zimuku.org" + String(html[r1])
                if !pages.contains(where: { $0.0 == p }) { pages.append((p, String(html[r2]).trimmingCharacters(in: .whitespaces))) }
                if pages.count >= 4 { break }
            }
            if pages.isEmpty { completion([]); return }
            let group = DispatchGroup()
            var out: [Cand] = []
            let lock = NSLock()
            let dlRe = try! NSRegularExpression(pattern: #"href="([^"]*(?:download|dld)[^"]*)""#)
            for (page, title) in pages {
                group.enter()
                get(page, timeout: 10) { d in
                    defer { group.leave() }
                    guard let d else { return }
                    let h = String(decoding: d, as: UTF8.self)
                    guard let m = dlRe.firstMatch(in: h, range: NSRange(h.startIndex..., in: h)),
                          let r = Range(m.range(at: 1), in: h) else { return }
                    var link = String(h[r])
                    if link.hasPrefix("/") { link = "https://zimuku.org" + link }
                    let exact = title.uppercased().contains(code.uppercased())
                    lock.lock()
                    out.append(Cand(name: title, url: link, source: "字幕库", language: "中文",
                                    ext: "zip", score: 4, exact: exact))
                    lock.unlock()
                }
            }
            group.notify(queue: .main) { completion(out) }
        }
    }
    private static func xunlei(code: String, completion: @escaping ([Cand]) -> Void) {
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        get("https://api-shoulei-ssl.xunlei.com/oracle/subtitle?name=\(q)") { data in
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = obj["data"] as? [[String: Any]] else { completion([]); return }
            completion(list.compactMap { item in
                guard let url = item["url"] as? String, !url.isEmpty else { return nil }
                let langs = (item["languages"] as? [String]) ?? []
                let name = (item["name"] as? String) ?? code
                var score = (item["score"] as? Double) ?? Double(item["score"] as? Int ?? 0)
                let exact = name.uppercased().contains(code.uppercased())
                if exact { score += 10 }
                return Cand(name: name, url: url, source: "迅雷", language: langs.first ?? "未知",
                            ext: (item["ext"] as? String) ?? "srt", score: score, exact: exact)
            })
        }
    }
    private static func subtitleCat(code: String, completion: @escaping ([Cand]) -> Void) {
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        get("https://www.subtitlecat.com/index.php?search=\(q)") { data in
            guard let data else { completion([]); return }
            let html = String(decoding: data, as: UTF8.self)
            let linkRe = try! NSRegularExpression(pattern: #"href="(subs/\d+/[^"]+\.html)""#)
            var pages: [String] = []
            for m in linkRe.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                if let r = Range(m.range(at: 1), in: html) {
                    let p = "https://www.subtitlecat.com/" + String(html[r])
                    if !pages.contains(p) { pages.append(p) }
                }
                if pages.count >= 4 { break }
            }
            if pages.isEmpty { completion([]); return }
            let group = DispatchGroup()
            var out: [Cand] = []
            let lock = NSLock()
            let dlRe = try! NSRegularExpression(pattern: #"href="(/subs/\d+/[^"]+?-(zh-CN|zh-TW|en|ja)\.srt)""#)
            for page in pages {
                group.enter()
                get(page) { d in
                    defer { group.leave() }
                    guard let d else { return }
                    let h = String(decoding: d, as: UTF8.self)
                    for m in dlRe.matches(in: h, range: NSRange(h.startIndex..., in: h)) {
                        guard let r = Range(m.range(at: 1), in: h), let lr = Range(m.range(at: 2), in: h) else { continue }
                        let path = String(h[r]); let lc = String(h[lr])
                        let lang = ["zh-CN": "简体", "zh-TW": "繁体", "en": "English", "ja": "日本語"][lc] ?? lc
                        let file = (path as NSString).lastPathComponent.removingPercentEncoding ?? path
                        let exact = file.uppercased().contains(code.uppercased())
                        lock.lock()
                        out.append(Cand(name: file, url: "https://www.subtitlecat.com" + path,
                                        source: "SubtitleCat", language: lang, ext: "srt", score: 5, exact: exact))
                        lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) { completion(out) }
        }
    }
}


enum ZipExtract {
    static func subtitleData(from data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 30, bytes[0] == 0x50, bytes[1] == 0x4B else { return nil }
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i+1]) << 8 }
        func u32(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i+1]) << 8 | Int(bytes[i+2]) << 16 | Int(bytes[i+3]) << 24 }
        var pos = 0
        var fallback: Data?
        while pos + 30 <= bytes.count, bytes[pos] == 0x50, bytes[pos+1] == 0x4B, bytes[pos+2] == 0x03, bytes[pos+3] == 0x04 {
            let method = u16(pos + 8)
            let compSize = u32(pos + 18)
            let nameLen = u16(pos + 26)
            let extraLen = u16(pos + 28)
            let nameStart = pos + 30
            guard nameStart + nameLen + extraLen <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            let dataStart = nameStart + nameLen + extraLen
            guard compSize > 0, dataStart + compSize <= bytes.count else { break }
            let comp = Data(bytes[dataStart..<(dataStart + compSize)])
            let ext = (name as NSString).pathExtension.lowercased()
            if ["srt", "ass", "vtt"].contains(ext) {
                var out: Data?
                if method == 0 { out = comp }
                else if method == 8 { out = inflate(comp) }
                if let out {
                    if name.lowercased().contains("chs") || name.contains("简") { return out }
                    if fallback == nil { fallback = out }
                }
            }
            pos = dataStart + compSize
        }
        return fallback
    }
    private static func inflate(_ data: Data) -> Data? {
        let cap = max(data.count * 20, 1 << 20)
        var dst = Data(count: cap)
        let n = dst.withUnsafeMutableBytes { dstPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, cap,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        return dst.prefix(n)
    }
}

// MARK: - Overlay UI

final class OverlayView: UIView {
    let button = UIButton(type: .custom)
    let backButton = UIButton(type: .custom)
    let playButton = UIButton(type: .custom)
    let fwdButton = UIButton(type: .custom)
    // Opaque backing merged with the CC capsule (fix4, yi: 选集和 CC 都靠
    // 左边). CC now sits on the dock's own pause slot at the far left, next
    // to 选集; this black capsule sits exactly behind CC so the translucent
    // glass does not let the original pause glyph show through, and CC
    // itself intercepts the touches. No separate black circle any more.
    let dockCover = UIView()
    let cueLabel = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        backgroundColor = .clear
        cueLabel.numberOfLines = 0
        cueLabel.textAlignment = .center
        cueLabel.textColor = .white
        cueLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        cueLabel.shadowColor = .black
        cueLabel.shadowOffset = CGSize(width: 0, height: 1)
        cueLabel.layer.shadowColor = UIColor.black.cgColor
        cueLabel.layer.shadowOpacity = 0.9
        cueLabel.layer.shadowRadius = 3
        cueLabel.layer.shadowOffset = .zero
        cueLabel.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        cueLabel.layer.cornerRadius = 6
        cueLabel.layer.masksToBounds = true
        cueLabel.isHidden = true
        // Landscape-only drag to fine-tune cue height (portrait untouched).
        cueLabel.isUserInteractionEnabled = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(cuePan(_:)))
        cueLabel.addGestureRecognizer(pan)
        addSubview(cueLabel)
        // Same look as the player dock capsules: white 10% fill, white 12% stroke, 36pt tall.
        button.setTitle("CC", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        button.layer.cornerRadius = 18
        button.layer.borderWidth = 0.5
        button.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        button.accessibilityLabel = "字幕"
        button.accessibilityIdentifier = "player.idjsubtitle"
        addSubview(button)
        // ±10s seek circles at the video's left/right middle (yi), same glass
        // style as the dock buttons, shown/hidden with the chrome.
        for (b, symbol, label) in [(backButton, "gobackward.10", "后退10秒"),
                                   (fwdButton, "goforward.10", "前进10秒")] {
            b.setImage(UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)),
                       for: .normal)
            b.tintColor = .white
            b.backgroundColor = UIColor.white.withAlphaComponent(0.10)
            b.layer.cornerRadius = 24
            b.layer.borderWidth = 0.5
            b.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
            b.accessibilityLabel = label
            addSubview(b)
        }
        // Centre play/pause, slightly larger (56pt), same glass style. The
        // dock's own pause slot is taken over by CC at the far left.
        playButton.tintColor = .white
        playButton.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        playButton.layer.cornerRadius = 28
        playButton.layer.borderWidth = 0.5
        playButton.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        playButton.accessibilityLabel = "暂停"
        addSubview(playButton)
        setPlaying(true)
        dockCover.backgroundColor = .black
        dockCover.layer.cornerRadius = 18
        dockCover.isUserInteractionEnabled = true
        insertSubview(dockCover, belowSubview: button)
    }
    private var lastPlaying: Bool?
    func setPlaying(_ playing: Bool) {
        guard playing != lastPlaying else { return }
        lastPlaying = playing
        playButton.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold)),
                            for: .normal)
        playButton.accessibilityLabel = playing ? "暂停" : "播放"
    }
    required init?(coder: NSCoder) { fatalError() }
    // Drag state, read by Manager so its per-tick layout does not fight the finger.
    var cueDragging = false
    var onCueDragEnd: ((CGFloat) -> Void)?
    private var dragStartBottom: CGFloat = 0
    @objc private func cuePan(_ g: UIPanGestureRecognizer) {
        guard bounds.width > bounds.height else { return }  // landscape only
        switch g.state {
        case .began:
            cueDragging = true
            dragStartBottom = cueBottomY ?? cueLabel.frame.maxY
        case .changed:
            let y = dragStartBottom + g.translation(in: self).y
            cueBottomY = min(max(y, 80), bounds.height - 16)
            setNeedsLayout()
        case .ended, .cancelled, .failed:
            cueDragging = false
            if let b = cueBottomY { onCueDragEnd?(b) }
        default: break
        }
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let p = convert(point, to: button)
        if !button.isHidden && button.alpha > 0.05 && button.bounds.contains(p) { return button }
        for b in [backButton, playButton, fwdButton]
        where !b.isHidden && b.alpha > 0.05 && b.frame.contains(point) { return b }
        if !dockCover.isHidden && dockCover.alpha > 0.05 && dockCover.frame.contains(point) { return dockCover }
        // Only the cue strip itself (slightly expanded) captures touches, and
        // only in landscape; everywhere else touches pass to the player.
        if bounds.width > bounds.height, !cueLabel.isHidden,
           cueLabel.frame.insetBy(dx: -12, dy: -10).contains(point) { return cueLabel }
        return nil
    }
    func setActive(_ active: Bool) {
        let signal = UIColor(red: 0.784, green: 0.961, blue: 0.259, alpha: 1)
        button.backgroundColor = active ? signal.withAlphaComponent(0.20) : UIColor.white.withAlphaComponent(0.10)
        button.setTitleColor(active ? signal : .white, for: .normal)
        button.layer.borderColor = active ? signal.withAlphaComponent(0.5).cgColor
                                           : UIColor.white.withAlphaComponent(0.12).cgColor
    }
    // Set by Manager each tick from the real player dock frames (window coords,
    // overlay itself is full-window). nil = dock not found yet.
    var anchoredButtonFrame: CGRect?
    var cueBottomY: CGFloat?
    var seekVideoRect: CGRect?
    override func layoutSubviews() {
        super.layoutSubviews()
        let landscape = bounds.width > bounds.height
        if let bf = anchoredButtonFrame {
            button.frame = bf
            button.layer.cornerRadius = bf.height / 2
        } else {
            // First-frame fallback (before the first scan lands): far-left
            // dock slot, same estimate as route D below.
            let bw: CGFloat = 48, bh: CGFloat = 36
            let centerY = landscape ? bounds.height - 34 : bounds.height - 46
            button.frame = CGRect(x: landscape ? 60 : 14, y: centerY - bh / 2, width: bw, height: bh)
            button.layer.cornerRadius = bh / 2
        }
        // Opaque backing exactly behind CC, covering the dock pause glyph.
        dockCover.frame = button.frame
        dockCover.layer.cornerRadius = button.frame.height / 2
        // Centre trio: back-10 / play-pause / forward-10, centred on the
        // actual video rect (portrait centres on the picture, not the
        // letterbox), evenly spaced (centres 96pt apart, 44pt gaps).
        let vr = seekVideoRect ?? bounds
        let d: CGFloat = 48, pd: CGFloat = 56
        let cy = min(max(vr.midY, pd / 2 + 8), bounds.height - pd / 2 - 8)
        let cx = min(max(vr.midX, 96 + d / 2 + 8), bounds.width - 96 - d / 2 - 8)
        backButton.frame = CGRect(x: cx - 96 - d / 2, y: cy - d / 2, width: d, height: d)
        playButton.frame = CGRect(x: cx - pd / 2, y: cy - pd / 2, width: pd, height: pd)
        fwdButton.frame = CGRect(x: cx + 96 - d / 2, y: cy - d / 2, width: d, height: d)
        let maxW = bounds.width - 48
        let size = cueLabel.sizeThatFits(CGSize(width: maxW, height: 120))
        let w = min(maxW, size.width + 16), h = size.height + 8
        let bottom = cueBottomY ?? (bounds.height - (landscape ? 32 : 120))
        cueLabel.frame = CGRect(x: (bounds.width - w) / 2, y: bottom - h, width: w, height: h)
    }
}

final class PanelView: UIView, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    var onPick: ((Cand) -> Void)?
    var onOff: (() -> Void)?
    var onOffset: ((Double) -> Void)?
    var onFont: ((CGFloat) -> Void)?
    var onResetPos: (() -> Void)?
    var onClose: (() -> Void)?
    private let codeField = UITextField()
    private let status = UILabel()
    private let table = UITableView()
    private let offsetLabel = UILabel()
    private let tokenField = UITextField()
    private let fontLabel = UILabel()
    var candidates: [Cand] = []
    var offset: Double = 0 { didSet { offsetLabel.text = String(format: "偏移 %+.1fs", offset) } }
    var fontSize: CGFloat = 17 { didSet { fontLabel.text = "字号 \(Int(fontSize))" } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
        layer.cornerRadius = 20
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        let title = UILabel()
        title.text = "字幕"
        title.font = .systemFont(ofSize: 17, weight: .bold)
        title.textColor = .white
        title.frame = CGRect(x: 16, y: 12, width: 80, height: 24)
        addSubview(title)
        let close = UIButton(type: .custom)
        close.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        close.tintColor = UIColor.white.withAlphaComponent(0.6)
        close.frame = CGRect(x: bounds.width - 44, y: 8, width: 36, height: 36)
        close.autoresizingMask = [.flexibleLeftMargin]
        close.addTarget(self, action: #selector(closeTap), for: .touchUpInside)
        addSubview(close)
        codeField.placeholder = "番号，如 SSIS-912"
        codeField.textColor = .white
        codeField.font = .systemFont(ofSize: 15)
        codeField.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        codeField.layer.cornerRadius = 10
        codeField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        codeField.leftViewMode = .always
        codeField.autocapitalizationType = .allCharacters
        codeField.returnKeyType = .search
        codeField.delegate = self
        codeField.frame = CGRect(x: 16, y: 44, width: bounds.width - 116, height: 38)
        codeField.autoresizingMask = [.flexibleWidth]
        addSubview(codeField)
        let search = UIButton(type: .custom)
        search.setTitle("搜索", for: .normal)
        search.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        search.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.85)
        search.layer.cornerRadius = 19
        search.frame = CGRect(x: bounds.width - 92, y: 44, width: 76, height: 38)
        search.autoresizingMask = [.flexibleLeftMargin]
        search.addTarget(self, action: #selector(searchTap), for: .touchUpInside)
        addSubview(search)
        status.font = .systemFont(ofSize: 12)
        status.textColor = UIColor.white.withAlphaComponent(0.6)
        status.frame = CGRect(x: 16, y: 86, width: bounds.width - 32, height: 18)
        status.autoresizingMask = [.flexibleWidth]
        addSubview(status)
        tokenField.placeholder = "射手 assrt token（填一次存本地）"
        tokenField.text = UserDefaults.standard.string(forKey: "idjsub.assrtToken")
        tokenField.textColor = .white
        tokenField.font = .systemFont(ofSize: 12)
        tokenField.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        tokenField.layer.cornerRadius = 9
        tokenField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        tokenField.leftViewMode = .always
        tokenField.autocapitalizationType = .none
        tokenField.autocorrectionType = .no
        tokenField.frame = CGRect(x: 16, y: 108, width: bounds.width - 116, height: 34)
        tokenField.autoresizingMask = [.flexibleWidth]
        addSubview(tokenField)
        let saveToken = UIButton(type: .custom)
        saveToken.setTitle("保存", for: .normal)
        saveToken.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        saveToken.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        saveToken.layer.cornerRadius = 17
        saveToken.frame = CGRect(x: bounds.width - 92, y: 108, width: 76, height: 34)
        saveToken.autoresizingMask = [.flexibleLeftMargin]
        saveToken.addTarget(self, action: #selector(saveTokenTap), for: .touchUpInside)
        addSubview(saveToken)
        table.backgroundColor = .clear
        table.separatorColor = UIColor.white.withAlphaComponent(0.10)
        table.dataSource = self
        table.delegate = self
        table.frame = CGRect(x: 8, y: 148, width: bounds.width - 16, height: bounds.height - 148 - 96)
        table.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        table.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        addSubview(table)
        // Bottom controls row
        let y = bounds.height - 88
        let off = pill("关闭字幕", x: 16, y: y, w: 84)
        off.addTarget(self, action: #selector(offTap), for: .touchUpInside)
        offsetLabel.font = .systemFont(ofSize: 13, weight: .medium)
        offsetLabel.textColor = .white
        offsetLabel.frame = CGRect(x: 112, y: y, width: 92, height: 36)
        addSubview(offsetLabel)
        let om = pill("−0.5", x: 206, y: y, w: 52); om.tag = -1
        om.addTarget(self, action: #selector(offsetTap(_:)), for: .touchUpInside)
        let op = pill("+0.5", x: 264, y: y, w: 52); op.tag = 1
        op.addTarget(self, action: #selector(offsetTap(_:)), for: .touchUpInside)
        let y2 = bounds.height - 44
        fontLabel.font = .systemFont(ofSize: 13, weight: .medium)
        fontLabel.textColor = .white
        fontLabel.frame = CGRect(x: 16, y: y2, width: 72, height: 36)
        addSubview(fontLabel)
        let fm = pill("A−", x: 92, y: y2, w: 52); fm.tag = -1
        fm.addTarget(self, action: #selector(fontTap(_:)), for: .touchUpInside)
        let fp = pill("A+", x: 150, y: y2, w: 52); fp.tag = 1
        fp.addTarget(self, action: #selector(fontTap(_:)), for: .touchUpInside)
        let rp = pill("位置重置", x: 214, y: y2, w: 84)
        rp.addTarget(self, action: #selector(resetPosTap), for: .touchUpInside)
        offset = 0; fontSize = 17
    }
    required init?(coder: NSCoder) { fatalError() }
    private func pill(_ t: String, x: CGFloat, y: CGFloat, w: CGFloat) -> UIButton {
        let b = UIButton(type: .custom)
        b.setTitle(t, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        b.setTitleColor(.white, for: .normal)
        b.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        b.layer.cornerRadius = 18
        b.layer.borderWidth = 0.5
        b.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        b.frame = CGRect(x: x, y: y, width: w, height: 36)
        addSubview(b)
        return b
    }
    func setCode(_ code: String?) { if let code, !code.isEmpty { codeField.text = code } }
    var code: String { (codeField.text ?? "").trimmingCharacters(in: .whitespaces).uppercased() }
    func setStatus(_ s: String) { status.text = s }
    func reload() { table.reloadData() }
    @objc private func closeTap() { onClose?() }
    @objc private func offTap() { onOff?() }
    @objc private func offsetTap(_ b: UIButton) { onOffset?(Double(b.tag) * 0.5) }
    @objc private func fontTap(_ b: UIButton) { onFont?(CGFloat(b.tag)) }
    @objc private func resetPosTap() { onResetPos?(); setStatus("横屏字幕位置已重置为默认贴底") }
    @objc private func saveTokenTap() {
        let v = (tokenField.text ?? "").trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(v, forKey: "idjsub.assrtToken")
        tokenField.resignFirstResponder()
        setStatus(v.isEmpty ? "射手 token 已清空，该源跳过" : "射手 token 已保存，搜索时带上射手源")
    }
    @objc private func searchTap() { codeField.resignFirstResponder(); Manager.shared.search(code: code) }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { searchTap(); return true }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { candidates.count }
    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat { 52 }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
        let c = candidates[indexPath.row]
        var cfg = cell.defaultContentConfiguration()
        cfg.text = c.name
        cfg.textProperties.color = .white
        cfg.textProperties.font = .systemFont(ofSize: 14)
        cfg.textProperties.numberOfLines = 1
        cfg.secondaryText = "\(c.source) · \(c.language) · \(c.ext.uppercased())" + (c.exact ? " · 番号匹配" : " · 可能不匹配")
        cfg.secondaryTextProperties.color = c.exact ? UIColor.systemBlue : UIColor.systemOrange
        cfg.secondaryTextProperties.font = .systemFont(ofSize: 12)
        cell.contentConfiguration = cfg
        cell.backgroundColor = .clear
        cell.selectionStyle = .default
        return cell
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        onPick?(candidates[indexPath.row])
    }
}

// MARK: - Manager

final class Manager: NSObject, UIGestureRecognizerDelegate {
    static let shared = Manager()
    private var timer: Timer?
    private var overlay: OverlayView?
    private var panel: PanelView?
    private weak var player: AVPlayer?
    private var itemID: ObjectIdentifier?
    private var cues: [Cue] = []
    private var currentCode: String?
    private var offset: Double = UserDefaults.standard.double(forKey: "idjsub.offset")
    private var fontSize: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "idjsub.font")
        return v > 0 ? CGFloat(v) : 17
    }()
    private var lastTouch = Date()
    private var autoTriedItem: ObjectIdentifier?

    func start() {
        URLSession.idjInstallURLCapture()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first
    }

    // fix5 (yi screenshot: CC + centre trio floating over the home card
    // grid): a bare size test (>240x120) matches home previews and a
    // residual player layer left behind the list after leaving the player
    // page. Only a real player page qualifies now:
    //  - geometry: near-full window width, anchored left, upper area
    //    (portrait video sits at the top; landscape fills the window);
    //  - videoRect valid and large (not a card thumbnail);
    //  - not occluded: no later-painted large opaque layer (the list/grid
    //    that replaced the player page) covering its centre.
    // When nothing qualifies, tick() removes the overlay immediately.
    static func isRealPlayer(frame f: CGRect, videoRect v: CGRect, windowSize ws: CGSize) -> Bool {
        let landscape = ws.width > ws.height
        guard f.width >= ws.width * 0.85,
              f.minX <= ws.width * 0.08,
              f.minY <= ws.height * 0.30,
              f.height >= (landscape ? ws.height * 0.55 : 140) else { return false }
        guard v.width >= ws.width * 0.55, v.height >= 90,
              v.minY >= -20, v.maxY <= ws.height + 20,
              v.midX >= 0, v.midX <= ws.width, v.midY >= 0, v.midY <= ws.height
        else { return false }
        return true
    }

    private func findPlayerLayer(in layer: CALayer, window: UIWindow) -> (AVPlayerLayer, CGRect)? {
        // Flatten in paint order with window frames for the occlusion test.
        var flat: [(layer: CALayer, frame: CGRect)] = []
        func walk(_ l: CALayer) {
            if l.isHidden || l.opacity < 0.05 { return }
            flat.append((l, l.convert(l.bounds, to: window.layer)))
            l.sublayers?.forEach(walk)
        }
        walk(layer)
        var best: (AVPlayerLayer, CGRect)?
        for (i, entry) in flat.enumerated() {
            guard let pl = entry.layer as? AVPlayerLayer,
                  let player = pl.player, player.currentItem != nil else { continue }
            let f = entry.frame
            let v = pl.convert(pl.videoRect, to: window.layer)
            guard Manager.isRealPlayer(frame: f, videoRect: v, windowSize: window.bounds.size)
            else { continue }
            // Occluded by a later large opaque layer over the centre
            // (home grid / another page painted over a residual player)?
            let centre = CGPoint(x: v.midX, y: v.midY)
            let winArea = window.bounds.width * window.bounds.height
            let occluded = flat[(i + 1)...].contains { later in
                let lf = later.frame
                guard lf.contains(centre), lf.width * lf.height > winArea * 0.35 else { return false }
                if let bg = later.layer.backgroundColor, bg.alpha > 0.9 { return true }
                return later.layer.contents != nil && later.layer.opacity > 0.9
            }
            if occluded { continue }
            if best == nil || f.width * f.height > best!.1.width * best!.1.height { best = (pl, f) }
        }
        return best
    }

    // SwiftUI text/buttons live in the accessibility tree, not as UILabel
    // subviews, so scan both: view hierarchy + accessibility elements.
    struct Scan {
        var texts: [(String, Double)] = []
        var frames: [String: CGRect] = [:]   // accessibilityIdentifier -> frame (window coords)
        var alphas: [String: CGFloat] = [:]
        var labelFrames: [String: CGRect] = [:]  // dock role -> frame, from accessibility labels
        var bottomControls: [CGRect] = []        // interactive elements in bottom 25%
    }
    // Dock roles recognised by accessibility label (route B). The modded build
    // may not carry the player.* identifiers, but labels are user-facing text.
    private static func dockRole(forLabel label: String) -> String? {
        let t = label.trimmingCharacters(in: .whitespaces)
        if t == "选集" || t == "频道" { return "episodes" }
        if t.hasPrefix("播放倍速") || t.range(of: #"^\d+(\.\d+)?x$"#, options: .regularExpression) != nil { return "rate" }
        if t == "开启弹幕" || t == "关闭弹幕" || t == "弹幕" || t == "线路" { return "danmaku" }
        if t.contains("全屏") { return "fullscreen" }
        if t == "暂停" || t == "播放" { return "playPause" }
        if t == "节目单" { return "guide" }
        return nil
    }
    private func scan(window: UIWindow) -> Scan {
        var result = Scan()
        var seenElements = Set<ObjectIdentifier>()
        func addText(_ t: String?, _ w: Double) {
            guard let t, !t.isEmpty, result.texts.count < 800 else { return }
            result.texts.append((t, w))
        }
        let winH = window.bounds.height
        func noteControl(_ f: CGRect) {
            guard f.width >= 24, f.width <= 180, f.height >= 24, f.height <= 64,
                  f.midY > winH * 0.80, f.midY < winH - 4,
                  result.bottomControls.count < 60 else { return }
            if !result.bottomControls.contains(where: { abs($0.midX - f.midX) < 6 && abs($0.midY - f.midY) < 6 }) {
                result.bottomControls.append(f)
            }
        }
        func walkElement(_ obj: NSObject, depth: Int) {
            guard depth < 24, seenElements.insert(ObjectIdentifier(obj)).inserted else { return }
            let rawFrame = obj.accessibilityFrame
            let frame = (rawFrame.width > 0 && rawFrame.height > 0) ? window.convert(rawFrame, from: nil) : nil
            if let id = (obj as? UIAccessibilityIdentification)?.accessibilityIdentifier, !id.isEmpty,
               let frame, result.frames[id] == nil {
                result.frames[id] = frame
            }
            let id = (obj as? UIAccessibilityIdentification)?.accessibilityIdentifier
            if let label = obj.accessibilityLabel, let frame {
                if let role = Manager.dockRole(forLabel: label), result.labelFrames[role] == nil {
                    result.labelFrames[role] = frame
                }
                if obj.accessibilityTraits.contains(.button) { noteControl(frame) }
            }
            addText(obj.accessibilityLabel, id == "player.title" ? 100 : 2)
            addText(obj.accessibilityValue, 1)
            addText(obj.accessibilityHint, 0.5)
            if let elements = obj.accessibilityElements as? [NSObject] {
                elements.forEach { walkElement($0, depth: depth + 1) }
            }
        }
        func effectiveAlpha(_ v: UIView) -> CGFloat {
            var a: CGFloat = 1
            var cur: UIView? = v
            while let c = cur {
                if c.isHidden { return 0 }
                a *= c.alpha
                cur = c.superview
            }
            return a
        }
        func walkView(_ v: UIView, depth: Int) {
            guard depth < 32 else { return }
            if v === overlay || v === panel { return }  // never detect our own UI
            let vFrame = v.convert(v.bounds, to: window)
            let vAlpha = effectiveAlpha(v)
            if let l = v as? UILabel, let t = l.text, !t.isEmpty {
                addText(t, Double(max(1, l.font.pointSize / 10)))
                if vAlpha > 0.05, let role = Manager.dockRole(forLabel: t),
                   result.labelFrames[role] == nil, vFrame.width > 4 {
                    // Label sits inside its button; expand to dock height.
                    result.labelFrames[role] = CGRect(x: vFrame.minX - 8, y: vFrame.midY - 18,
                                                      width: vFrame.width + 16, height: 36)
                }
            }
            if let tv = v as? UITextView { addText(tv.text, 1) }
            if let b = v as? UIButton { addText(b.title(for: .normal), 1) }
            if vAlpha > 0.05, v.isUserInteractionEnabled,
               (v is UIControl || !(v.gestureRecognizers ?? []).isEmpty
                || v.accessibilityTraits.contains(.button)) {
                noteControl(vFrame)
            }
            if let id = v.accessibilityIdentifier, !id.isEmpty {
                if result.frames[id] == nil { result.frames[id] = vFrame }
                if result.alphas[id] == nil { result.alphas[id] = vAlpha }
            }
            if vAlpha > 0.05, let label = v.accessibilityLabel,
               let role = Manager.dockRole(forLabel: label), result.labelFrames[role] == nil,
               vFrame.width > 10, vFrame.height > 10 {
                result.labelFrames[role] = vFrame
            }
            addText(v.accessibilityLabel, 2)
            addText(v.accessibilityValue, 1)
            if let elements = v.accessibilityElements as? [NSObject] {
                elements.forEach { walkElement($0, depth: 0) }
            }
            v.subviews.forEach { walkView($0, depth: depth + 1) }
        }
        // All windows (player may be in its own scene window), key first.
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
        for w in windows where !w.isHidden { walkView(w, depth: 0) }
        return result
    }

    // Anchor the CC capsule into the dock row. Multi-route, because the modded
    // build on yi's phone exposed none of the player.* identifiers (fix build:
    // CC never appeared). A: identifiers. B: accessibility labels. C: cluster
    // of interactive elements in the bottom area. D: fixed-slot fallback so
    // CC always appears while a player is up.
    // fix4 (yi: 把选集和 CC 都靠左边): every route now lands CC on the dock's
    // own pause slot at the far left, grouped with 选集; the middle Spacer
    // stays empty and 倍速/弹幕/全屏 are untouched. Portrait pause ~x18-54,
    // 选集 from ~64, so CC x14-62 covers pause and hugs 选集. Landscape pause
    // x~66 (leadSide), so CC x60-108 covers it on the same row.
    // `detected` = a real dock was seen (A/B/C); only then does absence on a
    // later scan mean the chrome hid.
    struct Anchor { var button: CGRect; var rowTop: CGFloat; var detected: Bool; var route: String }
    private func dockAnchor(scan: Scan, window: UIWindow) -> Anchor {
        let w: CGFloat = 48, h: CGFloat = 36
        let landscape = window.bounds.width > window.bounds.height
        let defaultX: CGFloat = landscape ? 60 : 14
        func fromRoles(_ roles: [String: CGRect], route: String) -> Anchor? {
            let rate = roles["rate"] ?? roles["guide"]
            let episodes = roles["episodes"]
            let fullscreen = roles["fullscreen"]
            let danmaku = roles["danmaku"]
            let playPause = roles["playPause"]
            guard let ref = playPause ?? episodes ?? rate ?? fullscreen ?? danmaku,
                  ref.width > 10, ref.height > 10,
                  ref.midY > window.bounds.height * 0.80 else { return nil }
            var x: CGFloat
            if let playPause {
                // Cover the pause circle: start 4pt left of it, 48 wide
                // fully spans the 36pt circle.
                x = playPause.minX - 4
            } else if let episodes {
                // Hug 选集 from the left (2pt gap), but never drift right of
                // the known pause slot or the pause glyph would peek out.
                x = min(episodes.minX - 2 - w, defaultX)
            } else {
                x = defaultX
            }
            x = max(8, x)
            // Never overlap 选集: shift left if the slot estimate was off.
            if let episodes, x + w > episodes.minX - 2 {
                x = max(8, episodes.minX - 2 - w)
            }
            let rect = CGRect(x: x, y: ref.midY - h / 2, width: w, height: h)
            return Anchor(button: rect, rowTop: ref.minY, detected: true, route: route)
        }
        // Route A: accessibility identifiers (player.rate etc.)
        var idRoles: [String: CGRect] = [:]
        for (id, frame) in scan.frames {
            switch id {
            case "player.rate": idRoles["rate"] = frame
            case "player.guide": idRoles["guide"] = frame
            case "player.episodes": idRoles["episodes"] = frame
            case "player.danmaku", "player.quality": idRoles["danmaku"] = frame
            case "player.fullscreen": idRoles["fullscreen"] = frame
            case "player.playPause": idRoles["playPause"] = frame
            default: break
            }
        }
        if let a = fromRoles(idRoles, route: "A") { return a }
        // Route B: accessibility labels （选集/播放倍速/开启弹幕/横屏全屏…）
        if let a = fromRoles(scan.labelFrames, route: "B") { return a }
        // Route C: bottom interactive cluster. The leftmost control on the
        // dock row is the pause circle; CC takes its slot. If the leftmost
        // control is too far right to be pause (cluster missed it), fall
        // back to the known slot x on the detected row instead of covering
        // 选集.
        let controls = scan.bottomControls.filter { $0.midY > window.bounds.height * 0.80 }
        if controls.count >= 3 {
            // Lowest row with at least 3 controls (skip 跳过片头 row above).
            let rows = Dictionary(grouping: controls) { Int($0.midY / 12) }
            if let row = rows.values.filter({ $0.count >= 3 }).max(by: { ($0.first?.midY ?? 0) < ($1.first?.midY ?? 0) }) {
                let sorted = row.sorted { $0.minX < $1.minX }
                let rowCenterY = sorted.map(\.midY).reduce(0, +) / CGFloat(sorted.count)
                if let first = sorted.first {
                    let pauseLike = first.width <= 44 && first.minX <= defaultX + 24
                    var x = pauseLike ? first.minX - 4 : defaultX
                    x = max(8, x)
                    // Keep clear of the second control （选集） when known.
                    if sorted.count > 1, x + w > sorted[1].minX - 2 {
                        x = max(8, sorted[1].minX - 2 - w)
                    }
                    let rect = CGRect(x: x, y: rowCenterY - h / 2, width: w, height: h)
                    return Anchor(button: rect, rowTop: rowCenterY - h / 2, detected: true, route: "C")
                }
            }
        }
        // Route D: fixed-slot fallback (expected path on the modded build).
        // Portrait: dock row centre ~46pt above the bottom, CC x14-62 over
        // the pause circle, hugging 选集 (~64). Landscape: row centre 34pt
        // above the bottom, CC x60-108 over pause (~66-102).
        let bh = window.bounds.height
        let centerY = landscape ? bh - 34 : bh - max(window.safeAreaInsets.bottom, 20) - 12
        let rect = CGRect(x: defaultX, y: centerY - h / 2, width: w, height: h)
        return Anchor(button: rect, rowTop: rect.minY, detected: false, route: "D")
    }

    // Recent request URLs (captured by the URLSession swizzle below). The
    // modded build's SwiftUI accessibility tree does not materialise without
    // VoiceOver, so title text is usually unscannable; detail/stream URLs
    // from MissAV/123AV-style sources carry the code in the path instead.
    private var recentURLs: [String] = []
    private let urlLock = NSLock()
    func recordURL(_ url: URL?) {
        guard let s = url?.absoluteString, s.count < 600 else { return }
        urlLock.lock()
        recentURLs.append(s)
        if recentURLs.count > 60 { recentURLs.removeFirst(recentURLs.count - 60) }
        urlLock.unlock()
    }
    private func detectCode(scan: Scan) -> String? {
        var texts = scan.texts
        urlLock.lock(); let urls = recentURLs; urlLock.unlock()
        for (i, u) in urls.suffix(30).enumerated() {
            texts.append((u, 2.0 + Double(i) * 0.2))  // most recent weighs most
        }
        if let item = player?.currentItem {
            if let asset = item.asset as? AVURLAsset {
                texts.append((asset.url.absoluteString, 3))
            }
            for meta in item.asset.commonMetadata {
                if let v = meta.value as? String { texts.append((v, 3)) }
            }
            for meta in item.asset.metadata {
                if let v = meta.value as? String { texts.append((v, 2)) }
            }
        }
        return CodeFinder.extract(from: texts)
    }

    private var lastScanAt = Date.distantPast
    private var lastAnchor: Anchor?
    private var detectDeadline = Date.distantPast
    // Chrome visibility state machine. If a real dock was ever detected
    // (routes A/B/C), later absence means chrome hid -> CC hides with it.
    // If never detected (modded build exposes nothing scannable), CC uses the
    // proportional fallback and follows taps on the video area instead of
    // vanishing: visible in the dock row beats invisible.
    private var everDetectedDock = false
    private var fallbackChromeVisible = true
    private var lastVideoRect: CGRect = .zero
    private var pendingSeekTarget: Double?
    private var pendingSeekAt = Date.distantPast
    private weak var tapGesture: UITapGestureRecognizer?

    private func tick() {
        guard let window = keyWindow() else { return }
        guard let (pl, frame) = findPlayerLayer(in: window.layer, window: window),
              let player = pl.player else {
            overlay?.removeFromSuperview(); overlay = nil
            panel?.removeFromSuperview(); panel = nil
            cues = []; itemID = nil; autoTriedItem = nil; lastAnchor = nil
            everDetectedDock = false; fallbackChromeVisible = true
            return
        }
        self.player = player
        if overlay == nil {
            let ov = OverlayView(frame: window.bounds)
            ov.button.addTarget(self, action: #selector(buttonTap), for: .touchUpInside)
            ov.backButton.addTarget(self, action: #selector(seekBack), for: .touchUpInside)
            ov.playButton.addTarget(self, action: #selector(playPauseTap), for: .touchUpInside)
            ov.fwdButton.addTarget(self, action: #selector(seekFwd), for: .touchUpInside)
            ov.onCueDragEnd = { [weak self] bottom in
                // Landscape only: remember cue bottom as a fraction of the
                // video rect height so it survives size changes.
                guard let self, self.lastVideoRect.height > 0 else { return }
                let ratio = (bottom - self.lastVideoRect.minY) / self.lastVideoRect.height
                UserDefaults.standard.set(Double(min(max(ratio, 0.30), 0.98)),
                                          forKey: "idjsub.cueRatioLandscape")
            }
            ov.cueLabel.font = .systemFont(ofSize: fontSize, weight: .semibold)
            window.addSubview(ov)
            overlay = ov
            lastTouch = Date()
        }
        if tapGesture == nil || tapGesture?.view !== window {
            if let old = tapGesture { old.view?.removeGestureRecognizer(old) }
            let tap = UITapGestureRecognizer(target: self, action: #selector(windowTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            tapGesture = tap
        }
        guard let ov = overlay else { return }
        if ov.superview !== window { window.addSubview(ov) }
        ov.frame = window.bounds
        if panel == nil { window.bringSubviewToFront(ov) }
        // New video item: reset + pre-detect code (title may load late, retry).
        let iid = player.currentItem.map { ObjectIdentifier($0) }
        if iid != itemID {
            itemID = iid
            cues = []
            currentCode = nil
            ov.cueLabel.isHidden = true
            ov.setActive(false)
            autoTriedItem = nil
            detectDeadline = Date().addingTimeInterval(20)
            fallbackChromeVisible = true  // new video: chrome starts shown
        }
        // Scan at most ~2x/sec: dock anchor + code pre-detection.
        if Date().timeIntervalSince(lastScanAt) > 0.25 {
            lastScanAt = Date()
            let sc = scan(window: window)
            let anchor = dockAnchor(scan: sc, window: window)
            if anchor.detected { everDetectedDock = true }
            lastAnchor = anchor
            if currentCode == nil, Date() < detectDeadline, let code = detectCode(scan: sc) {
                currentCode = code
                if autoTriedItem != iid, let iid {
                    autoTriedItem = iid
                    if let saved = loadSaved(code: code) {
                        download(saved, code: code, silent: true)
                    }
                }
            }
        }
        if lastAnchor == nil { lastAnchor = dockAnchor(scan: Scan(), window: window) }
        ov.anchoredButtonFrame = lastAnchor?.button
        // fix4: CC itself occupies the dock pause slot; its opaque backing
        // (OverlayView.layoutSubviews) covers the pause glyph. No separate
        // cover frame to place.
        let videoRect = pl.convert(pl.videoRect, to: window.layer)
        lastVideoRect = videoRect
        ov.seekVideoRect = videoRect
        if window.bounds.width > window.bounds.height {
            // Landscape (yi): cue hugs the video bottom, 32pt margin, clear
            // of the Home bar; the dock/timeline may briefly overlay it when
            // chrome is shown, which is normal player behaviour. A dragged
            // position (stored ratio) wins over the default.
            var cueBottom = min(videoRect.maxY - 32,
                                window.bounds.height - max(window.safeAreaInsets.bottom, 20) - 12)
            let ratio = UserDefaults.standard.double(forKey: "idjsub.cueRatioLandscape")
            if ratio > 0, videoRect.height > 0 {
                cueBottom = videoRect.minY + CGFloat(ratio) * videoRect.height
            }
            cueBottom = min(max(cueBottom, videoRect.minY + 60),
                            min(videoRect.maxY - 8, window.bounds.height - 12))
            if !ov.cueDragging { ov.cueBottomY = cueBottom }
        } else {
            // Portrait: unchanged from fix2 (yi is happy with it) — inside the
            // video rect bottom, capped above the dock row + timeline.
            var cueBottom = videoRect.maxY - 10
            if let rowTop = lastAnchor?.rowTop, cueBottom > rowTop - 34 {
                cueBottom = rowTop - 34
            }
            if cueBottom < frame.minY + 60 { cueBottom = frame.maxY - 96 }
            ov.cueBottomY = cueBottom
        }
        ov.setNeedsLayout()
        // Follow the chrome when we can see it; never vanish when we cannot.
        let chromeVisible: Bool
        if panel != nil {
            chromeVisible = true
        } else if let anchor = lastAnchor, anchor.detected {
            chromeVisible = true
        } else if everDetectedDock {
            chromeVisible = false  // dock was scannable before, now gone = hidden
        } else {
            chromeVisible = fallbackChromeVisible || player.rate == 0
        }
        ov.button.alpha = chromeVisible ? 1 : 0
        ov.button.isHidden = !chromeVisible
        for b in [ov.backButton, ov.playButton, ov.fwdButton] {
            b.alpha = chromeVisible ? 1 : 0
            b.isHidden = !chromeVisible
        }
        ov.setPlaying(player.rate != 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        ov.dockCover.alpha = chromeVisible ? 1 : 0
        ov.dockCover.isHidden = !chromeVisible
        updateCue()
    }

    private func updateCue() {
        guard let ov = overlay, let player, !cues.isEmpty else { return }
        let t = player.currentTime().seconds + offset
        guard t.isFinite else { return }
        var lo = 0, hi = cues.count - 1, hit: Cue?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if t < cues[mid].start { hi = mid - 1 }
            else if t > cues[mid].end { lo = mid + 1 }
            else { hit = cues[mid]; break }
        }
        if let hit {
            if ov.cueLabel.text != hit.text {
                ov.cueLabel.text = hit.text
                ov.setNeedsLayout()
            }
            ov.cueLabel.isHidden = false
        } else {
            ov.cueLabel.isHidden = true
        }
    }

    @objc private func seekBack() { seek(by: -10) }
    @objc private func seekFwd() { seek(by: 10) }
    private func seek(by delta: Double) {
        guard let player else { return }
        lastTouch = Date()
        // Rapid taps accumulate from the pending target, not the stale clock.
        let base = (pendingSeekTarget != nil && Date().timeIntervalSince(pendingSeekAt) < 1.0)
            ? pendingSeekTarget! : player.currentTime().seconds
        guard base.isFinite else { return }
        var target = max(0, base + delta)
        let dur = player.currentItem?.duration.seconds ?? .nan
        if dur.isFinite && dur > 0 { target = min(target, max(0, dur - 0.5)) }
        pendingSeekTarget = target
        pendingSeekAt = Date()
        let tol = CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tol, toleranceAfter: tol)
    }
    @objc private func playPauseTap() {
        guard let player else { return }
        lastTouch = Date()
        if player.rate != 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            player.pause()
            overlay?.setPlaying(false)
            fallbackChromeVisible = true  // paused: chrome + trio stay shown
        } else {
            player.play()
            overlay?.setPlaying(true)
        }
    }

    @objc private func windowTap(_ g: UITapGestureRecognizer) {
        lastTouch = Date()
        // Fallback mode only: a tap on the video area toggles the player's
        // chrome, so mirror it. Double-tap seek fires this twice = no net
        // change. Taps on the dock row / panel / CC itself don't count.
        guard overlay != nil, panel == nil, !everDetectedDock,
              let view = g.view else { return }
        let p = g.location(in: view)
        let h = view.bounds.height
        guard p.y > h * 0.15, p.y < h * 0.80 else { return }
        if let bf = overlay?.anchoredButtonFrame, bf.insetBy(dx: -12, dy: -12).contains(p) { return }
        // Taps on the centre trio / dock cover must not toggle the chrome.
        if let ov = overlay {
            for b in [ov.backButton, ov.playButton, ov.fwdButton] as [UIView] + [ov.dockCover]
            where !b.isHidden && b.frame.insetBy(dx: -8, dy: -8).contains(p) { return }
        }
        fallbackChromeVisible.toggle()
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func buttonTap() {
        lastTouch = Date()
        if panel != nil { closePanel(); return }
        guard let window = keyWindow() else { return }
        let detected = detectCode(scan: scan(window: window)) ?? currentCode
        currentCode = detected
        let w = min(window.bounds.width - 24, 430)
        let h = min(window.bounds.height * 0.62, 520)
        let p = PanelView(frame: CGRect(x: (window.bounds.width - w) / 2,
                                        y: window.bounds.height - h - 24, width: w, height: h))
        p.offset = offset
        p.fontSize = fontSize
        p.setCode(detected)
        p.setStatus(detected != nil ? "已识别番号 \(detected!)，正在查五源…" : "没识别到番号，手动输入后搜索")
        p.onClose = { [weak self] in self?.closePanel() }
        p.onOff = { [weak self] in
            guard let self else { return }
            self.cues = []
            self.overlay?.cueLabel.isHidden = true
            self.overlay?.setActive(false)
            if let code = self.currentCode { self.clearSaved(code: code) }
            self.panel?.setStatus("字幕已关闭")
        }
        p.onOffset = { [weak self] d in
            guard let self else { return }
            self.offset += d
            UserDefaults.standard.set(self.offset, forKey: "idjsub.offset")
            self.panel?.offset = self.offset
            self.updateCue()
        }
        p.onFont = { [weak self] d in
            guard let self else { return }
            self.fontSize = min(28, max(12, self.fontSize + d))
            UserDefaults.standard.set(Double(self.fontSize), forKey: "idjsub.font")
            self.panel?.fontSize = self.fontSize
            self.overlay?.cueLabel.font = .systemFont(ofSize: self.fontSize, weight: .semibold)
            self.overlay?.setNeedsLayout()
        }
        p.onResetPos = {
            UserDefaults.standard.removeObject(forKey: "idjsub.cueRatioLandscape")
        }
        p.onPick = { [weak self] cand in
            guard let self else { return }
            self.download(cand, code: self.panel?.code ?? self.currentCode ?? "", silent: false)
        }
        window.addSubview(p)
        panel = p
        if let detected, !detected.isEmpty { search(code: detected) }
    }

    private func closePanel() {
        panel?.removeFromSuperview()
        panel = nil
        lastTouch = Date()
    }

    func search(code: String) {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard !code.isEmpty else { panel?.setStatus("先输入番号"); return }
        currentCode = code
        panel?.setStatus("正在查五源：迅雷/SubtitleCat/射手/SubHD/字幕库…")
        Service.search(code: code) { [weak self] results in
            guard let self else { return }
            self.panel?.candidates = results
            self.panel?.reload()
            self.panel?.setStatus(results.isEmpty ? "已识别 \(code)，五源暂无字幕" : "找到 \(results.count) 个字幕，点选加载")
        }
    }

    private func download(_ cand: Cand, code: String, silent: Bool) {
        if !silent { panel?.setStatus("正在下载字幕…") }
        if cand.url.hasPrefix("subhd://") {
            let sid = String(cand.url.dropFirst("subhd://".count))
            var req = URLRequest(url: URL(string: "https://subhd.tv/api/sub/prepare-download")!, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("https://subhd.tv/a/\(sid)", forHTTPHeaderField: "Referer")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["sid": sid])
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                var link: String?
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["success"] as? Bool == true, let u = obj["url"] as? String {
                    link = u.hasPrefix("/") ? "https://subhd.tv" + u : u
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let link else {
                        self.panel?.setStatus("SubHD 下载被验证拦截，换其它源")
                        return
                    }
                    self.download(Cand(name: cand.name, url: link, source: cand.source,
                                       language: cand.language, ext: cand.ext, score: cand.score, exact: cand.exact),
                                  code: code, silent: silent)
                }
            }.resume()
            return
        }
        Service.get(cand.url) { [weak self] data in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let data, data.count <= 8 * 1024 * 1024 else {
                    if !silent { self.panel?.setStatus("字幕下载失败") }
                    return
                }
                var payload = data
                if data.count > 4, data[0] == 0x52, data[1] == 0x61, data[2] == 0x72 {
                    if !silent { self.panel?.setStatus("这是 RAR 压缩包，暂时解不了，换其它源") }
                    return
                }
                if data.count > 2, data[0] == 0x50, data[1] == 0x4B {
                    guard let inner = ZipExtract.subtitleData(from: data) else {
                        if !silent { self.panel?.setStatus("压缩包里没找到字幕文件") }
                        return
                    }
                    payload = inner
                }
                let parsed = Parser.parse(Parser.decode(payload))
                guard !parsed.isEmpty else {
                    if !silent { self.panel?.setStatus("字幕解析不出内容，换一个") }
                    return
                }
                self.cues = parsed
                self.overlay?.setActive(true)
                self.updateCue()
                if !code.isEmpty { self.save(code: code, cand: cand) }
                if !silent {
                    self.panel?.setStatus("已加载 \(parsed.count) 条字幕")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.closePanel() }
                }
            }
        }
    }

    private func save(code: String, cand: Cand) {
        var dict = UserDefaults.standard.dictionary(forKey: "idjsub.selections") as? [String: [String: String]] ?? [:]
        dict[code] = ["name": cand.name, "url": cand.url, "source": cand.source, "language": cand.language, "ext": cand.ext]
        UserDefaults.standard.set(dict, forKey: "idjsub.selections")
    }
    private func loadSaved(code: String) -> Cand? {
        guard let dict = UserDefaults.standard.dictionary(forKey: "idjsub.selections") as? [String: [String: String]],
              let v = dict[code], let url = v["url"] else { return nil }
        return Cand(name: v["name"] ?? code, url: url, source: v["source"] ?? "",
                    language: v["language"] ?? "", ext: v["ext"] ?? "srt", score: 0, exact: true)
    }
    private func clearSaved(code: String) {
        var dict = UserDefaults.standard.dictionary(forKey: "idjsub.selections") as? [String: [String: String]] ?? [:]
        dict.removeValue(forKey: code)
        UserDefaults.standard.set(dict, forKey: "idjsub.selections")
    }
}

extension URLSession {
    private static var idjCaptureInstalled = false
    static func idjInstallURLCapture() {
        guard !idjCaptureInstalled else { return }
        idjCaptureInstalled = true
        let pairs: [(String, String)] = [
            ("dataTaskWithRequest:completionHandler:", "idj_dataTaskWithRequest:completionHandler:"),
            ("dataTaskWithURL:completionHandler:", "idj_dataTaskWithURL:completionHandler:"),
        ]
        for (orig, swizzled) in pairs {
            guard let o = class_getInstanceMethod(URLSession.self, NSSelectorFromString(orig)),
                  let s = class_getInstanceMethod(URLSession.self, NSSelectorFromString(swizzled)) else { continue }
            method_exchangeImplementations(o, s)
        }
    }
    @objc func idj_dataTaskWithRequest(_ request: URLRequest,
                                       completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        Manager.shared.recordURL(request.url)
        return idj_dataTaskWithRequest(request, completionHandler: completionHandler)
    }
    @objc func idj_dataTaskWithURL(_ url: URL,
                                   completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        Manager.shared.recordURL(url)
        return idj_dataTaskWithURL(url, completionHandler: completionHandler)
    }
}

@_cdecl("idjsub_start")
public func idjsubStart() {
    Manager.shared.start()
}
