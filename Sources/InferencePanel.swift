import SwiftUI
import AppKit

private struct InferenceReply: Decodable {
    var phase: String?
    var stage: String?
    var elapsed: Int?
    var completed: Int?
    var total: Int?
    var models: [String]?
    var model: String?
    var apiModel: String?
    var path: String?
    var runID: String?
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
        let preference = "GPUCheck.inference.port." + server.id.uuidString
        let saved = UserDefaults.standard.integer(forKey: preference)
        let local = (1024...65535).contains(saved) ? saved : Int.random(in: 49152...65535)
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
                try Task.checkCancellation()
                UserDefaults.standard.set(local, forKey: preference)
                connected = true
                close(server.id)
                entries[server.id] = Entry(process: process, local: local, remote: port, server: server)
                return base
            }
        }
        throw GPUCheckError("远端模型已启动，本机连接失败。请检查端口 \(local) 是否被占用，以及服务器是否允许 SSH 转发。")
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
    @State private var turns: [ChatTurn] = []
    @State private var apiModel = ""
    @State private var runID: String?
    @AppStorage("GPUCheck.inference.thinking") private var thinking = false
    @State private var generation: Task<Void, Never>?
    @State private var limit = 2048
    @State private var stage = ""
    @State private var started: Date?
    @State private var progress: InferenceReply?
    @State private var lastFailure = ""
    private var deploying: Bool { ["starting", "loading", "connecting"].contains(phase) }
    @State private var actionInProgress = false
    @State private var statusTask: Task<Void, Never>?
    @State private var reveal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("vLLM 模型推理").font(.title3.bold())
            Picker("模型", selection: $selected) {
                if models.isEmpty { Text("暂无可用模型").tag("") }
                ForEach(models, id: \.self) { Text($0).tag($0) }
            }
            .disabled(deploying || phase == "ready")
            HStack {
                Button("刷新模型") { Task { await perform("list") } }
                Button("启动 API") { Task { await perform("start") } }
                    .buttonStyle(.borderedProminent).disabled(selected.isEmpty || !["idle","failed"].contains(phase))
                Button("停止服务") { Task { await perform("stop") } }
                    .disabled(!["loading","connecting","ready","failed"].contains(phase))
            }.disabled(actionInProgress)
            if deploying {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text(stage).font(.headline)
                        Spacer()
                        if let started {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                let seconds = max(0, Int(context.date.timeIntervalSince(started)))
                                Text(String(format: "已用时 %02d:%02d", seconds / 60, seconds % 60))
                                    .monospacedDigit().foregroundStyle(Color.muted)
                            }
                        }
                    }
                    if let done = progress?.completed, let total = progress?.total, total > 0 {
                        ProgressView(value: Double(done), total: Double(total)).tint(Color.accent)
                        Text("\(done) / \(total)  ·  \(Int((Double(done) * 100 / Double(total)).rounded()))%")
                            .monospacedDigit()
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(Color.accent)
                    }
                    Text(model).foregroundStyle(Color.muted)
                }.padding(15).background(Color.canvas, in: RoundedRectangle(cornerRadius: 12))
            } else {
                Text(["checking":"正在连接", "idle":"未启动", "ready":"服务已就绪", "failed":"启动失败"][phase] ?? phase)
                    .font(.headline)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            if !base.isEmpty {
                valueRow("本机 Base URL", base)
                valueRow("模型 ID", apiModel)
                if apiModel != "Qwen" {
                    Text("当前为旧版服务，重新启动后模型 ID 将固定为 Qwen。").foregroundStyle(Color.muted)
                }
                HStack {
                    Text("API Key").bold()
                    Text(reveal ? key : "sk-••••••••").font(.system(.body, design: .monospaced))
                    Button(reveal ? "隐藏" : "显示") { reveal.toggle() }
                    Button("复制密钥") { copy(key) }
                }
                Divider()
                HStack {
                    Text("测试对话").font(.headline)
                    Spacer()
                    Toggle("思考模式", isOn: $thinking)
                        .toggleStyle(.switch).controlSize(.small).tint(Color.accent)
                        .help("对下一条请求生效，具体行为取决于模型的聊天模板。")
                        .disabled(generation != nil)
                    Button("新对话") {
                        turns.removeAll()
                        prompt = ""
                    }.disabled(generation != nil || (turns.isEmpty && prompt.isEmpty))
                }
                ForEach(turns) { turn in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(turn.prompt).textSelection(.enabled)
                            .padding(12).background(Color.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        if !turn.answer.isEmpty {
                            HStack {
                                Text(apiModel).font(.headline)
                                Spacer()
                                Text("\(turn.answer.count) 字符").foregroundStyle(Color.muted)
                                Button("复制全文") { copy(turn.answer) }
                            }
                            Text(turn.answer).textSelection(.enabled).lineSpacing(5)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(15).background(Color.canvas, in: RoundedRectangle(cornerRadius: 12))
                        }
                        if !turn.note.isEmpty { Text(turn.note).foregroundStyle(Color.muted).textSelection(.enabled) }
                    }
                }
                TextField(turns.isEmpty ? "输入提示词" : "继续提问", text: $prompt, axis: .vertical).lineLimit(2...6)
                HStack {
                    Picker("最大输出", selection: $limit) {
                        Text("1,024 tokens").tag(1024)
                        Text("2,048 tokens").tag(2048)
                        Text("3,072 tokens").tag(3072)
                        Text("服务端默认").tag(0)
                    }.fixedSize().disabled(generation != nil)
                    Spacer()
                    if generation != nil {
                        ProgressView().controlSize(.small)
                        Button("停止生成") { generation?.cancel() }
                    } else {
                        Button("发送测试请求") { generation = Task { await infer() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading).cardStyle()
        .onDisappear { generation?.cancel() }
        .task(id: server) {
            await perform("list")
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: deploying ? 2_000_000_000 : 4_000_000_000) } catch { return }
                guard !actionInProgress else { continue }
                let poll = Task { await perform("status") }
                statusTask = poll
                await withTaskCancellationHandler {
                    await poll.value
                } onCancel: {
                    poll.cancel()
                }
                statusTask = nil
            }
        }
    }

    @MainActor private func infer() async {
        defer { generation = nil }
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        let history = turns
        let turn = ChatTurn(prompt: question)
        turns.append(turn)
        prompt = ""
        let index = turns.count - 1
        do {
            let request = try InferenceStream.request(base: base, key: key, model: apiModel,
                                                      prompt: question, history: history, thinking: thinking, limit: limit)
            let finish = try await InferenceStream.read(request) { text in
                if turns.last?.id == turn.id { turns[index].answer = text }
            }
            try Task.checkCancellation()
            guard turns.last?.id == turn.id else { return }
            turns[index].completed = true
            if finish == "length" {
                turns[index].note = "已达到长度上限。可调高最大输出，或新建对话以释放上下文。"
            } else if turns[index].answer.isEmpty {
                turns[index].note = "模型未返回正文。"
            }
        } catch {
            guard turns.last?.id == turn.id else { return }
            turns[index].note = Task.isCancelled ? "已停止生成" : error.localizedDescription
            if !Task.isCancelled && prompt.isEmpty { prompt = question }
        }
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        HStack { Text(title).bold(); Text(value).textSelection(.enabled); Button("复制") { copy(value) } }
    }
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @MainActor private func perform(_ action: String) async {
        guard !Task.isCancelled, !actionInProgress else { return }
        // A user action supersedes an in-flight poll, including its tunnel check.
        let foreground = action != "status"
        if foreground {
            statusTask?.cancel()
            actionInProgress = true
        }
        defer { if foreground { actionInProgress = false } }
        if action == "start" {
            phase = "starting"
            model = URL(fileURLWithPath: selected).lastPathComponent
            message = ""
            lastFailure = ""
            started = Date()
            progress = nil
            stage = "正在检查模型和 GPU 资源"
        }
        do {
            if action == "list" {
                let list = try await inferenceRequest(server, "list")
                try Task.checkCancellation()
                models = list.models ?? []
                if !models.contains(selected) { selected = models.first ?? "" }
            }
            let reply = try await inferenceRequest(server, action == "list" ? "status" : action, selected)
            try Task.checkCancellation()
            if let name = reply.model, reply.phase != "failed" {
                model = name
                if let path = reply.path ?? models.first(where: { URL(fileURLWithPath: $0).lastPathComponent == name }) {
                    selected = path
                }
            }
            if let port = reply.port, let secret = reply.key, let name = reply.model {
                let served = reply.apiModel ?? name
                if runID != reply.runID || key != secret || model != name {
                    clearService()
                }
                if base.isEmpty || key != secret {
                    phase = "connecting"
                    stage = "正在验证本机 SSH 通道"
                    progress = nil
                    if started == nil { started = Date() }
                }
                let endpoint = try await InferenceTunnels.shared.connect(server, port: port, key: secret, model: served)
                try Task.checkCancellation()
                apiModel = served
                runID = reply.runID
                base = endpoint
                key = secret
                phase = "ready"
                started = nil
                lastFailure = ""
                message = ""
            } else {
                InferenceTunnels.shared.close(server.id)
                clearService()
                phase = reply.phase ?? "idle"
                if phase == "loading" {
                    progress = reply
                    stage = reply.stage ?? "正在加载模型"
                    if let elapsed = reply.elapsed {
                        let remoteStart = Date().addingTimeInterval(-Double(elapsed))
                        started = min(started ?? remoteStart, remoteStart)
                    } else if started == nil { started = Date() }
                    lastFailure = ""
                } else {
                    started = nil
                    progress = nil
                }
                if action == "stop" || action == "list" { lastFailure = "" }
                message = lastFailure.isEmpty ? (reply.message ?? "") : lastFailure
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
            if action == "start" {
                phase = "failed"
                lastFailure = message
                started = nil
            } else if phase == "connecting" {
                stage = "等待本机连接，正在重试"
            }
        }
    }

    @MainActor private func clearService() {
        generation?.cancel()
        base = ""
        key = ""
        reveal = false
        turns.removeAll()
        prompt = ""
        runID = nil
        apiModel = ""
    }
}
