import SwiftUI
import WebKit
import UIKit
import Translation

// MARK: - 模型

struct ChatMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    var role: String
    var text: String
}

enum Doc {
    static let brain = "brain"
    static let web = "web"
}

// MARK: - 状态

@MainActor
final class Brain: ObservableObject {

    // 连接
    @Published var base = "http://192.168.1.50:8080/v1"
    @Published var model = "qwen3.5-9b"
    @Published var system = "你是运行在我家 PS4 上的本地助手，回答简洁直接。"
    @Published var temp = 0.7
    @Published var online = false
    @Published var status = "未检测"

    // 聊天
    @Published var messages: [ChatMessage] = []
    @Published var busy = false

    // 浏览器
    @Published var pageText: [String] = []
    @Published var pageOriginal: [String] = []
    @Published var translating = false
    @Published var pageNote = ""

    private let d = UserDefaults.standard

    init() { restore() }

    private func trimmedBase() -> String {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    func persist() {
        d.set(base, forKey: "base")
        d.set(model, forKey: "model")
        d.set(system, forKey: "system")
        d.set(temp, forKey: "temp")
        if let data = try? JSONEncoder().encode(Array(messages.suffix(60))) {
            d.set(data, forKey: "msgs")
        }
    }

    private func restore() {
        if let v = d.string(forKey: "base"), !v.isEmpty { base = v }
        if let v = d.string(forKey: "model"), !v.isEmpty { model = v }
        if let v = d.string(forKey: "system"), !v.isEmpty { system = v }
        let t = d.double(forKey: "temp")
        temp = (t == 0 ? 0.7 : t)
        if let raw = d.data(forKey: "msgs"),
           let arr = try? JSONDecoder().decode([ChatMessage].self, from: raw) {
            messages = arr
        }
    }

    func clearChat() {
        messages.removeAll()
        d.removeObject(forKey: "msgs")
    }

    // MARK: 底层请求

    private func rawSend(history: [[String: String]], stream: Bool, maxTok: Int) async -> String {
        guard let url = URL(string: trimmedBase() + "/chat/completions") else { return "地址无效" }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 180
        let payload: [String: Any] = [
            "model": model,
            "messages": history,
            "temperature": temp,
            "max_tokens": maxTok,
            "stream": stream
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            if stream {
                let (bytes, _) = try await URLSession.shared.bytes(for: req)
                var acc = ""
                for try await line in bytes.lines {
                    guard line.hasPrefix("data:") else { continue }
                    let body = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if body == "[DONE]" { break }
                    guard let j = body.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: j) as? [String: Any],
                          let ch = obj["choices"] as? [[String: Any]],
                          let first = ch.first else { continue }
                    if let delta = first["delta"] as? [String: Any], let c = delta["content"] as? String {
                        acc += c
                        messages[messages.count - 1].text = acc
                    }
                }
                return acc
            } else {
                let (data, _) = try await URLSession.shared.data(for: req)
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let ch = obj["choices"] as? [[String: Any]],
                      let first = ch.first,
                      let msg = first["message"] as? [String: Any],
                      let c = msg["content"] as? String else { return "" }
                return c
            }
        } catch {
            return "__ERR__" + error.localizedDescription
        }
    }

    /// 非流式、不带系统词的一次性任务（翻译/抽取用）
    func once(userText: String, maxTok: Int = 900) async -> String {
        let history = [["role": "user", "content": userText]]
        let r = await rawSend(history: history, stream: false, maxTok: maxTok)
        return r.hasPrefix("__ERR__") ? "" : r
    }

    // MARK: 聊天

    func ping() async {
        guard let url = URL(string: trimmedBase() + "/models") else { return }
        status = "检测中…"
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["data"] as? [[String: Any]],
               let first = list.first, let id = first["id"] as? String {
                online = true
                status = "已连接 · " + id
                model = id
            } else {
                online = true
                status = "已连接"
            }
        } catch {
            online = false
            status = "连不上：" + error.localizedDescription
        }
        persist()
    }

    func send(_ input: String) async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        busy = true
        messages.append(ChatMessage(role: "user", text: text))
        messages.append(ChatMessage(role: "assistant", text: ""))

        var history: [[String: String]] = [["role": "system", "content": system]]
        for m in messages.dropLast() { history.append(["role": m.role, "content": m.text]) }

        let out = await rawSend(history: history, stream: true, maxTok: 1200)
        messages[messages.count - 1].text =
            out.hasPrefix("__ERR__") ? ("请求失败：" + String(out.dropFirst(7))) : (out.isEmpty ? "（空回复）" : out)
        busy = false
        persist()
    }

    // MARK: 网页翻译

    /// 抓取 JS 返回的 JSON 数组字符串，解析成 [String]
    private func parseArray(_ jsonText: String) -> [String] {
        guard let data = jsonText.data(using: .utf8) else { return [] }
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [String] { return arr }
        return []
    }

    private func jsonString(_ arr: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    /// 优先用苹果 Translation 框架，失败或系统不支持则退回 PS4 模型
    func translateToChinese(web: WKWebView) async {
        guard !translating else { return }
        translating = true
        pageNote = "提取正文…"

        // 第一步：给每个文本节点包上 span 并收集原文
        let jsCollect = #"""
        (function(){
          if (!window.__trIds) {
            var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
              acceptNode: function(n){
                var p = n.parentElement;
                if (!p) return NodeFilter.FILTER_REJECT;
                var tag = p.tagName;
                if (tag==='SCRIPT'||tag==='STYLE'||tag==='NOSCRIPT'||tag==='TEXTAREA') return NodeFilter.FILTER_REJECT;
                if (!n.nodeValue || n.nodeValue.trim().length < 2) return NodeFilter.FILTER_REJECT;
                return NodeFilter.FILTER_ACCEPT;
              }
            });
            var nodes = [], list = [];
            while (w.nextNode()) nodes.push(w.currentNode);
            nodes.forEach(function(n, i){
              var s = document.createElement('span');
              s.setAttribute('data-tr', i);
              s.textContent = n.nodeValue;
              n.parentNode.replaceChild(s, n);
              list.push(n.nodeValue.trim());
            });
            window.__trOrig = list;
            window.__trIds = true;
          }
          return JSON.stringify(window.__trOrig || []);
        })()
        """#

        let collected = try? await web.evaluateJavaScript(jsCollect)
        guard let raw = collected as? String else {
            translating = false; pageNote = "页面读取失败"; return
        }
        var texts = parseArray(raw)
        if texts.isEmpty { translating = false; pageNote = "没有可翻译的文本"; return }
        pageOriginal = texts

        // 控制长度：PS4 只有 16K 上下文，逐段累计到上限就截断
        var budget = 6000, keep = [String]()
        for t in texts {
            if t.count > budget { break }
            budget -= t.count
            keep.append(t)
        }
        if keep.isEmpty { keep = [String(texts[0].prefix(2000))] }
        if keep.count < texts.count {
            pageNote = "本页较长，已翻译前 \(keep.count) 段"
        } else {
            pageNote = ""
        }
        texts = keep

        // 第二步：翻译
        var done = [String]()
        if #available(iOS 18.0, *) {
            done = await appleTranslate(texts)
        }
        if done.count != texts.count || done.allSatisfy({ $0.isEmpty }) {
            pageNote = (pageNote.isEmpty ? "" : pageNote + " · ") + "用 PS4 翻译"
            done = await ps4Translate(texts)
        }
        if done.count != texts.count {
            translating = false; pageNote = "翻译失败：模型返回不完整"; return
        }

        // 第三步：回填
        let jsApply = "window.__trNew = \(jsonString(done));" +
        """
        (function(){
          var m = document.querySelectorAll('[data-tr]');
          for (var i=0;i<m.length;i++){
            var k = parseInt(m[i].getAttribute('data-tr'),10);
            if (window.__trNew[k]) m[i].textContent = window.__trNew[k];
          }
          return 'ok';
        })()
        """
        _ = try? await web.evaluateJavaScript(jsApply)
        translating = false
        if pageNote.isEmpty { pageNote = "已翻译" }
    }

    @available(iOS 18.0, *)
    private func appleTranslate(_ texts: [String]) async -> [String] {
        let config = TranslationSession.Configuration(
            source: Locale.Language(identifier: "en"),
            target: Locale.Language(identifier: "zh-Hans"))
        var out = [String]()
        for t in texts {
            do {
                let s = try await TranslationSession(configuration: config)
                out.append(try await s.translate(t).targetText)
            } catch {
                return []
            }
        }
        return out
    }

    /// 分批交给 PS4，每批一次请求，用 <<< 分隔，避免逐段几十次往返
    private func ps4Translate(_ texts: [String]) async -> [String] {
        var out = [String]()
        var i = 0
        while i < texts.count {
            let end = min(i + 12, texts.count)
            let chunk = Array(texts[i..<end])
            let body = chunk.joined(separator: "\n<<<\n")
            let prompt = "把下面每段英文翻成中文，逐段输出，段与段之间单独一行只写三个小于号 <<<，数量必须和输入一致，不要编号、不要解释。\n\n" + body
            let r = await once(userText: prompt, maxTok: 1000)
            let parts = r.components(separatedBy: "<<<").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count == chunk.count {
                out.append(contentsOf: parts)
            } else {
                out.append(contentsOf: chunk)   // 数量对不上就原样填回，保证下标不错位
            }
            i = end
        }
        return out
    }

    func restorePage(web: WKWebView) async {
        let js = "window.__trNew = \(jsonString(pageOriginal));" +
        """
        (function(){
          var m = document.querySelectorAll('[data-tr]');
          for (var i=0;i<m.length;i++){
            var k = parseInt(m[i].getAttribute('data-tr'),10);
            if (window.__trNew[k]) m[i].textContent = window.__trNew[k];
          }
          return 'ok';
        })()
        """
        _ = try? await web.evaluateJavaScript(js)
        pageNote = "已还原"
    }
}

// MARK: - 浏览器

struct WebViewKit: UIViewRepresentable {
    let web: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        web.uiDelegate = nil
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 界面

struct ChatView: View {
    @ObservedObject var b: Brain
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            if b.messages.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "cpu").font(.system(size: 40)).foregroundColor(.secondary)
                    Text("连上你家 PS4 上的模型").foregroundColor(.secondary)
                    Text(b.status).font(.caption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { pro in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(b.messages) { m in
                                HStack {
                                    if m.role == "user" { Spacer(minLength: 44) }
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(m.text.isEmpty ? "…" : m.text)
                                            .textSelection(.enabled)
                                            .padding(.horizontal, 13).padding(.vertical, 9)
                                            .background(m.role == "user" ? Color.accentColor : Color(white: 0.13))
                                            .foregroundColor(.white)
                                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                        if m.role != "user" && !m.text.isEmpty {
                                            Button("复制") { UIPasteboard.general.string = m.text }
                                                .font(.caption).foregroundColor(.secondary)
                                        }
                                    }
                                    if m.role != "user" { Spacer(minLength: 44) }
                                }
                                .id(m.id)
                            }
                        }
                        .padding(.vertical, 12)
                    }
                    .onChange(of: b.messages.count) { _ in
                        if let last = b.messages.last { withAnimation { pro.scrollTo(last.id, anchor: .bottom) } }
                    }
                    .onChange(of: b.messages.last?.text) { _ in
                        if let last = b.messages.last { pro.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextField("说点什么…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(10)
                    .background(Color(white: 0.13))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Button {
                    let t = draft; draft = ""
                    Task { await b.send(t) }
                } label: {
                    Image(systemName: b.busy ? "hourglass" : "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(b.busy ? Color.gray : Color.accentColor)
                        .clipShape(Circle())
                }
                .disabled(b.busy || draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
        }
    }
}

struct BrowserView: View {
    @ObservedObject var b: Brain
    @StateObject private var holder = WebHolder()
    @State private var urlInput = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { holder.web.goBack() } label: { Image(systemName: "chevron.left") }
                Button { holder.web.goForward() } label: { Image(systemName: "chevron.right") }
                Button { holder.reload() } label: { Image(systemName: "arrow.clockwise") }
                TextField("网址或搜索", text: $urlInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .padding(8)
                    .background(Color(white: 0.13))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onSubmit { go() }
                Button("前往") { go() }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)

            if holder.web.isLoading {
                ProgressView().progressViewStyle(.linear).padding(.horizontal, 0)
            }

            WebViewKit(web: holder.web)

            if !b.pageNote.isEmpty {
                Text(b.pageNote).font(.caption).foregroundColor(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack(spacing: 10) {
                Button {
                    Task { await b.translateToChinese(web: holder.web) }
                } label: {
                    Label(b.translating ? "翻译中…" : "翻译本页",
                         systemImage: b.translating ? "hourglass" : "character.bubble")
                }
                .disabled(b.translating)

                Button {
                    Task { await b.restorePage(web: holder.web) }
                } label: { Label("还原", systemImage: "arrow.uturn.backward") }
                    .disabled(b.translating || b.pageOriginal.isEmpty)

                Spacer()
            }
            .padding(12)
        }
    }

    private func go() {
        var s = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !s.contains(".") && !s.hasPrefix("http") {
            s = "https://www.bing.com/search?q=" + s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).orEmpty
        } else if !s.hasPrefix("http") {
            s = "https://" + s
        }
        if let u = URL(string: s) { holder.web.load(URLRequest(url: u)) }
    }
}

extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}

/// WKWebView 必须在视图外创建一次，避免每次刷新重建
@MainActor
final class WebHolder: ObservableObject {
    let web: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.allowsBackForwardNavigationGestures = true
        return w
    }()
    func reload() { web.reload() }
}

struct RootView: View {
    @StateObject private var b = Brain()
    @State private var tab = Doc.brain
    @State private var showCfg = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if tab == Doc.brain { ChatView(b: b) } else { BrowserView(b: b) }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(tab == Doc.brain ? "PS4 大脑" : "浏览器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Text(b.status).font(.caption2)
                        .foregroundColor(b.online ? .green : .secondary).lineLimit(1)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("设置") { showCfg = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 0) {
                    tabBtn(Doc.brain, "大脑", "cpu")
                    tabBtn(Doc.web, "网页", "safari")
                }
                .background(Color(white: 0.08))
            }
            .sheet(isPresented: $showCfg) { SettingsView(b: b) }
            .task { if !b.online { await b.ping() } }
        }
        .tint(.blue)
    }

    private func tabBtn(_ tag: String, _ title: String, _ icon: String) -> some View {
        Button { tab = tag } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .foregroundColor(tab == tag ? .blue : .secondary)
        }
        .padding(.vertical, 6)
    }
}

struct SettingsView: View {
    @ObservedObject var b: Brain
    @Environment(\.dismiss) private var close

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    TextField("接口地址，末尾带 /v1", text: $b.base)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    TextField("模型名", text: $b.model)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("测试连接") { Task { await b.ping() } }
                    Text(b.status).font(.caption).foregroundColor(.secondary)
                }
                Section("生成") {
                    VStack(alignment: .leading) {
                        Text("温度 \(b.temp, specifier: "%.1f")")
                        Slider(value: $b.temp, in: 0...2, step: 0.1)
                    }
                    TextField("系统提示词", text: $b.system, axis: .vertical)
                        .lineLimit(2...5)
                }
                Section {
                    Button("清空对话", role: .destructive) { b.clearChat() }
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { b.persist(); close() }
                }
            }
        }
    }
}

@main
struct PS4BrainApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}
