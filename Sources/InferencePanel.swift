import SwiftUI
import AppKit

private struct InferenceReply: Decodable {
    var phase: String?
    var models: [String]?
    var model: String?
    var port: Int?
    var key: String?
    var message: String?
    var error: String?
}

private func inferenceRequest(_ server: Server, _ action: String, _ path: String = "") async throws -> InferenceReply {
    guard let resource = Bundle.main.url(forResource: "inference", withExtension: "py") else {
        throw GPUCheckError("找不到推理组件")
    }
    let code = try Data(contentsOf: resource).base64EncodedString()
    let args = try JSONEncoder().encode(["action": action, "path": path]).base64EncodedString()
    let script = """
    import base64,json
    scope={'__name__':'gpucheck_inference'}
    exec(base64.b64decode('\(code)'),scope)
    scope['main'](json.loads(base64.b64decode('\(args)')))
    """
    let data = try await SSHClient().run(server, script: script, timeout: 25)
    let reply = try JSONDecoder().decode(InferenceReply.self, from: data)
    if let error = reply.error { throw GPUCheckError(error) }
    return reply
}

@MainActor final class InferenceTunnels {
    static let shared = InferenceTunnels()
    struct Entry {
        let process: Process
        let local: Int
        let remote: Int
        let server: Server
    }
    private var entries: [UUID: Entry] = [:]

    func closeAll() {
        for id in Array(entries.keys) { close(id) }
    }

    func close(_ id: UUID) {
        if let entry = entries.removeValue(forKey: id), entry.process.isRunning { entry.process.terminate() }
    }

    func connect(_ server: Server, port: Int, key: String, model: String) async throws -> String {
        if let entry = entries[server.id], entry.process.isRunning, entry.remote == port, entry.server == server {
            return "http://127.0.0.1:\(entry.local)/v1"
        }
        close(server.id)
        let (process, args) = try SSHClient.sshProcess(server, forward: true)
        let local = Int.random(in: 49152...65535)
        process.arguments = args + ["-o", "ExitOnForwardFailure=yes", "-N", "-L", "127.0.0.1:\(local):127.0.0.1:\(port)", "--", "\(server.user)@\(server.host)"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        var connected = false
        defer { if !connected && process.isRunning { process.terminate() } }
        let base = "http://127.0.0.1:\(local)/v1"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 300_000_000)
            guard process.isRunning else { break }
            var req = URLRequest(url: URL(string: base + "/models")!, timeoutInterval: 2)
            req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            if let (data, response) = try? await session.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let info = try? JSONDecoder().decode(ModelList.self, from: data),
               info.data.contains(where: { $0.id == model }), process.isRunning {
                connected = true
                close(server.id)
                entries[server.id] = Entry(process: process, local: local, remote: port, server: server)
                return base
            }
        }
        throw GPUCheckError("远端模型已启动，但本机 SSH 端口转发未就绪。请检查服务器是否允许 SSH 转发。")
    }

    private struct ModelList: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }
}

struct InferencePanel: View {
    let server: Server
    @State private var models: [String] = []
    @State private var selected = ""
    @State private var phase = "checking"
    @State private var message = ""
    @State private var base = ""
    @State private var key = ""
    @State private var model = ""
    @State private var prompt = ""
    @State private var answer = ""
    @State private var sending = false
    @State private var busy = false
    @State private var reveal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("vLLM 模型推理").font(.title3.bold())
            Picker("模型", selection: $selected) {
                if models.isEmpty { Text("暂无可用模型").tag("") }
                ForEach(models, id: \.self) { Text($0).tag($0) }
            }
            HStack {
                Button("刷新模型") { Task { await perform("list") } }
                Button("启动 API") { Task { await perform("start") } }
                    .buttonStyle(.borderedProminent).disabled(selected.isEmpty || !["idle","failed"].contains(phase))
                Button("停止服务") { Task { await perform("stop") } }
                    .disabled(!["loading","ready","failed"].contains(phase))
            }.disabled(busy)
            Text(["checking":"正在连接", "idle":"未启动", "loading":"正在加载模型", "ready":"服务已就绪", "failed":"启动失败"][phase] ?? phase)
                .font(.headline)
            if !message.isEmpty { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            if !base.isEmpty {
                valueRow("本机 Base URL", base)
                valueRow("模型 ID", model)
                HStack {
                    Text("API Key").bold()
                    Text(reveal ? key : "sk-••••••••").font(.system(.body, design: .monospaced))
                    Button(reveal ? "隐藏" : "显示") { reveal.toggle() }
                    Button("复制密钥") { copy(key) }
                }
                TextField("输入提示词", text: $prompt)
                Button(sending ? "生成中…" : "发送测试请求") { Task { await infer() } }
                    .disabled(sending || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !answer.isEmpty { Text(answer).textSelection(.enabled) }
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading).cardStyle()
        .task(id: server) {
            await perform("list")
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
                await perform("status")
            }
        }
    }

    @MainActor private func infer() async {
        guard !sending, let url = URL(string: base + "/chat/completions") else { return }
        sending = true
        defer { sending = false }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let body: [String: Any] = ["model": model, "max_tokens": 256,
                                       "messages": [["role": "user", "content": prompt]]]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let choices = json?["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any] else {
                throw GPUCheckError((json?["error"] as? [String: Any])?["message"] as? String ?? "推理请求失败")
            }
            answer = [message["content"], message["reasoning_content"], message["reasoning"]]
                .compactMap { $0 as? String }.first(where: { !$0.isEmpty }) ?? "模型返回了空回复"
        } catch { answer = error.localizedDescription }
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        HStack { Text(title).bold(); Text(value).textSelection(.enabled); Button("复制") { copy(value) } }
    }
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @MainActor private func perform(_ action: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if action == "list" {
                models = try await inferenceRequest(server, "list").models ?? []
                if !models.contains(selected) { selected = models.first ?? "" }
            }
            let reply = try await inferenceRequest(server, action == "list" ? "status" : action, selected)
            phase = reply.phase ?? "idle"
            if action != "status" || reply.message != nil || phase == "ready" { message = reply.message ?? "" }
            if let port = reply.port, let secret = reply.key, let name = reply.model {
                base = try await InferenceTunnels.shared.connect(server, port: port, key: secret, model: name)
                key = secret; model = name
            } else {
                InferenceTunnels.shared.close(server.id)
                base = ""; key = ""; reveal = false
            }
        } catch {
            message = error.localizedDescription
            base = ""; key = ""; reveal = false
        }
    }
}
