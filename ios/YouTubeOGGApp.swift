
import SwiftUI
import AVFoundation

let kUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
let kKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

enum ConvError: Error, LocalizedError {
    case msg(String)
    var errorDescription: String? { if case .msg(let s) = self { return s }; return nil }
}

func extractId(_ s: String) -> String? {
    let patterns = ["(?:v=|youtu\\.be/|shorts/|live/|embed/)([A-Za-z0-9_-]{11})"]
    for p in patterns {
        if let r = try? NSRegularExpression(pattern: p),
           let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let range = Range(m.range(at: 1), in: s) {
            return String(s[range])
        }
    }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.count == 11 && t.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) { return t }
    return nil
}

func sanitize(_ s: String) -> String {
    var out = s
    for c in ["\\", "/", ":", "*", "?", "\"", "<", ">", "|"] { out = out.replacingOccurrences(of: c, with: "_") }
    out = out.trimmingCharacters(in: .whitespaces)
    if out.count > 80 { out = String(out.prefix(80)) }
    return out.isEmpty ? "video" : out
}

final class Converter: ObservableObject {
    @Published var status = "準備ができております。"
    @Published var progress = 0.0
    @Published var busy = false
    @Published var lastFile: URL? = nil
    private var cancelled = false

    func cancel() { cancelled = true; status = "キャンセルを受け付けました。少々お待ちください。" }

    func start(url: String, fmt: Int) {
        guard !busy else { return }
        guard extractId(url) != nil else {
            status = "URLを確認できませんでした。YouTubeの動画URLを貼り付けてください。"
            return
        }
        busy = true; cancelled = false; progress = 0; lastFile = nil
        Task {
            let t0 = Date()
            do {
                let out = try await convert(url: url, fmt: fmt)
                await MainActor.run {
                    self.lastFile = out
                    self.status = "完了いたしました。\(out.lastPathComponent)（\(String(format: "%.1f", Date().timeIntervalSince(t0)))秒）\nファイルアプリの「このiPhone内 / YouTubeOGG」をご確認ください。"
                    self.progress = 1
                    self.busy = false
                }
            } catch {
                await MainActor.run {
                    self.status = self.cancelled ? "キャンセルいたしました。" : "変換に失敗いたしました：\(error.localizedDescription)"
                    self.busy = false
                }
            }
        }
    }

    private func setStatus(_ s: String, _ p: Double) async {
        await MainActor.run { self.status = s; self.progress = p }
    }

    private func httpData(_ url: URL, post: Data? = nil, headers: [String: String] = [:]) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(kUA, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let post = post { req.httpMethod = "POST"; req.httpBody = post }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ConvError.msg("通信に失敗いたしました（HTTP \(http.statusCode)）")
        }
        return data
    }

    private func fetchPlayer(id: String) async throws -> [String: Any] {
        var visitor = UserDefaults.standard.string(forKey: "visitor") ?? ""
        for attempt in 0..<2 {
            let client: [String: Any] = [
                "clientName": "VISIONOS", "clientVersion": "1.02",
                "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
                "userAgent": kUA, "osName": "visionOS", "osVersion": "26.5.23O471",
                "hl": "ja", "gl": "JP", "visitorData": visitor,
            ]
            let body: [String: Any] = [
                "context": ["client": client],
                "videoId": id, "racyCheckOk": true, "contentCheckOk": true,
                "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            ]
            let payload = try JSONSerialization.data(withJSONObject: body)
            var headers = ["Content-Type": "application/json",
                           "X-YouTube-Client-Name": "101",
                           "X-YouTube-Client-Version": "1.02",
                           "Origin": "https://www.youtube.com"]
            if !visitor.isEmpty { headers["X-Goog-Visitor-Id"] = visitor }
            let data = try await httpData(
                URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(kKey)&prettyPrint=false")!,
                post: payload, headers: headers)
            guard let pr = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ConvError.msg("動画情報を読み取れませんでした")
            }
            let fresh = (pr["responseContext"] as? [String: Any])?["visitorData"] as? String ?? ""
            if !fresh.isEmpty { UserDefaults.standard.set(fresh, forKey: "visitor") }
            let st = (pr["playabilityStatus"] as? [String: Any])?["status"] as? String ?? ""
            if st == "OK" || attempt == 1 || fresh.isEmpty || fresh == visitor { return pr }
            visitor = fresh
        }
        throw ConvError.msg("動画情報を取得できませんでした")
    }

    private func convert(url: String, fmt: Int) async throws -> URL {
        let id = extractId(url)!
        await setStatus("動画情報を取得しております…", 0.05)
        let pr = try await fetchPlayer(id: id)
        let st = (pr["playabilityStatus"] as? [String: Any])?["status"] as? String ?? ""
        guard st == "OK" else { throw ConvError.msg("再生できない動画です（\(st)）") }
        let title = (pr["videoDetails"] as? [String: Any])?["title"] as? String ?? "video"
        guard let hls = (pr["streamingData"] as? [String: Any])?["hlsManifestUrl"] as? String, !hls.isEmpty else {
            throw ConvError.msg("音声ストリームが見つかりませんでした")
        }
        await setStatus("タイトル：\(title)", 0.1)
        let master = String(data: try await httpData(URL(string: hls)!), encoding: .utf8) ?? ""
        var audioUrl: String? = nil
        var bestScore = -1
        for line in master.split(separator: "\n") {
            let l = String(line)
            if l.contains("TYPE=AUDIO") && l.contains("URI=") {
                if let r = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\""),
                   let m = r.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
                   let range = Range(m.range(at: 1), in: l) {
                    let uri = String(l[range])
                    var score = l.contains("DEFAULT=YES") ? 10 : 0
                    if let ir = try? NSRegularExpression(pattern: "itag/(\\d+)"),
                       let im = ir.firstMatch(in: uri, range: NSRange(uri.startIndex..., in: uri)),
                       let irange = Range(im.range(at: 1), in: uri) {
                        score += (Int(uri[irange]) ?? 0) / 100
                    }
                    if score > bestScore { bestScore = score; audioUrl = uri }
                }
            }
        }
        guard let audio = audioUrl else { throw ConvError.msg("音声プレイリストが見つかりませんでした") }
        let playlist = String(data: try await httpData(URL(string: audio)!), encoding: .utf8) ?? ""
        var segs: [URL] = []
        for line in playlist.split(separator: "\n") {
            let l = String(line).trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("#EXT-X-MAP:") {
                if let r = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\""),
                   let m = r.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
                   let range = Range(m.range(at: 1), in: l),
                   let u = URL(string: String(l[range]), relativeTo: URL(string: audio)) {
                    segs.append(u.absoluteURL)
                }
            } else if !l.isEmpty && !l.hasPrefix("#") {
                if let u = URL(string: l, relativeTo: URL(string: audio)) { segs.append(u.absoluteURL) }
            }
        }
        guard !segs.isEmpty else { throw ConvError.msg("音声セグメントが見つかりませんでした") }
        await setStatus("ダウンロードしております（\(segs.count)分割）…", 0.15)
        var parts = [Data?](repeating: nil, count: segs.count)
        var done = 0
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var next = 0
            func enqueue() {
                guard next < segs.count else { return }
                let idx = next; next += 1
                group.addTask { [self] in
                    var lastError: Error? = nil
                    for attempt in 0..<3 {
                        do { return (idx, try await self.httpData(segs[idx])) }
                        catch {
                            lastError = error
                            if self.cancelled { throw error }
                            try? await Task.sleep(nanoseconds: UInt64(300_000_000 * (attempt + 1)))
                        }
                    }
                    throw lastError ?? ConvError.msg("ダウンロードに失敗いたしました")
                }
            }
            for _ in 0..<min(16, segs.count) { enqueue() }
            for try await (idx, data) in group {
                if cancelled { group.cancelAll(); throw ConvError.msg("cancelled") }
                parts[idx] = data
                done += 1
                await setStatus("ダウンロードしております（\(done)/\(segs.count)）…", 0.15 + 0.45 * Double(done) / Double(segs.count))
                enqueue()
            }
        }
        let tmpDir = FileManager.default.temporaryDirectory
        let src = tmpDir.appendingPathComponent("src.m4a")
        var combined = Data()
        for p in parts { combined.append(p ?? Data()) }
        try combined.write(to: src)

        let ext = fmt == 1 ? "ogg" : fmt == 2 ? "opus" : fmt == 3 ? "m4a" : "mp3"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YouTubeOGG", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        var out = docs.appendingPathComponent(sanitize(title) + "." + ext)
        if FileManager.default.fileExists(atPath: out.path) {
            out = docs.appendingPathComponent(sanitize(title) + " (\(Int(Date().timeIntervalSince1970)))." + ext)
        }
        await setStatus("変換しております…", 0.65)
        if fmt == 3 {
            try await exportM4A(src: src, dst: out)
        } else {
            let pcm = tmpDir.appendingPathComponent("pcm.raw")
            let rate = fmt == 2 ? 48000 : 44100
            try await decodeToPCM(src: src, dst: pcm, sampleRate: rate)
            await setStatus("変換しております…", 0.85)
            let rc = ytogg_encode_pcm(pcm.path, Int32(rate), 2, Int32(fmt), out.path)
            try? FileManager.default.removeItem(at: pcm)
            guard rc == 0 else { throw ConvError.msg("変換に失敗いたしました（コード\(rc)）") }
        }
        try? FileManager.default.removeItem(at: src)
        return out
    }

    private func exportM4A(src: URL, dst: URL) async throws {
        let asset = AVURLAsset(url: src)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ConvError.msg("変換を開始できませんでした")
        }
        session.outputURL = dst
        session.outputFileType = .m4a
        await session.export()
        if session.status != .completed {
            throw ConvError.msg(session.error?.localizedDescription ?? "変換に失敗いたしました")
        }
    }

    private func decodeToPCM(src: URL, dst: URL, sampleRate: Int) async throws {
        let asset = AVURLAsset(url: src)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw ConvError.msg("音声トラックが見つかりませんでした") }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else {
            throw ConvError.msg(reader.error?.localizedDescription ?? "音声を読み取れませんでした")
        }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dst)
        while reader.status == .reading {
            if cancelled { reader.cancelReading(); try? handle.close(); throw ConvError.msg("cancelled") }
            guard let sample = output.copyNextSampleBuffer() else { break }
            if let block = CMSampleBufferGetDataBuffer(sample) {
                var length = 0
                var pointer: UnsafeMutablePointer<Int8>? = nil
                CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
                if let pointer = pointer, length > 0 {
                    handle.write(Data(bytes: pointer, count: length))
                }
            }
        }
        try? handle.close()
        if reader.status == .failed {
            throw ConvError.msg(reader.error?.localizedDescription ?? "音声を読み取れませんでした")
        }
    }
}

struct ContentView: View {
    @StateObject var conv = Converter()
    @State var url = ""
    @State var fmt = 1
    @State var showShare = false
    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("YouTubeのURL")) {
                    TextField("URLを貼り付けてください", text: $url)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                    Button("貼り付け") {
                        if let s = UIPasteboard.general.string { url = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    }
                }
                Section(header: Text("形式")) {
                    Picker("形式", selection: $fmt) {
                        Text("OGG").tag(1)
                        Text("Opus").tag(2)
                        Text("M4A").tag(3)
                        Text("MP3").tag(4)
                    }.pickerStyle(.segmented)
                }
                Section {
                    Button("変換する") { conv.start(url: url, fmt: fmt) }
                        .disabled(conv.busy)
                    if conv.busy {
                        Button("キャンセル", role: .destructive) { conv.cancel() }
                    }
                    ProgressView(value: conv.progress)
                    Text(conv.status).font(.footnote)
                    if let f = conv.lastFile {
                        Button("共有・保存") { showShare = true }
                            .sheet(isPresented: $showShare) { ShareSheet(items: [f]) }
                    }
                }
                Section(header: Text("出力先"), footer: Text("本ツールはMetaのAIアシスタント Muse が制作いたしました。再配布は自由です。")) {
                    Text("ファイルアプリの「このiPhone内 / YouTubeOGG」フォルダに保存されます。変換後は「共有・保存」ボタンからも送れます。")
                        .font(.footnote)
                }
            }
            .navigationTitle("YouTubeOGG 高速変換")
            .onAppear {
                if url.isEmpty, let s = UIPasteboard.general.string, extractId(s) != nil {
                    url = s.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

@main
struct YouTubeOGGApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
