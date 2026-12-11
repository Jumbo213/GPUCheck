import Foundation

struct ChatTurn: Identifiable {
    let id = UUID()
    let prompt: String
    var answer = ""
    var note = ""
    var completed = false

    var context: [[String: String]] {
        guard completed, !answer.isEmpty else { return [] }
        // Some chat templates put internal reasoning inline before the final reply.
        let reply = answer.components(separatedBy: "</think>").last ?? answer
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [["role": "user", "content": prompt], ["role": "assistant", "content": reply]]
    }
}

struct InferenceStream {
    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let message: Delta?
            let finish_reason: String?
        }
        struct Failure: Decodable { let message: String? }
        let choices: [Choice]?
        let error: Failure?
    }

    static func request(base: String, key: String, model: String, prompt: String,
                        history: [ChatTurn], thinking: Bool, limit: Int) throws -> URLRequest {
        guard let url = URL(string: base + "/chat/completions") else { throw GPUCheckError("推理地址无效") }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let messages = history.flatMap(\.context) + [["role": "user", "content": prompt]]
        var body: [String: Any] = [
            "model": model, "stream": true, "messages": messages,
            "chat_template_kwargs": ["enable_thinking": thinking]
        ]
        if limit > 0 { body["max_tokens"] = limit }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    @MainActor static func read(_ request: URLRequest, update: (String) -> Void) async throws -> String {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw GPUCheckError("无法读取推理响应") }
        if http.statusCode != 200 || http.mimeType == "application/json" {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let chunk = try? JSONDecoder().decode(Chunk.self, from: data)
            guard http.statusCode == 200, let choice = chunk?.choices?.first else {
                throw GPUCheckError(chunk?.error?.message ?? "推理请求失败（HTTP \(http.statusCode)）")
            }
            update(choice.message?.content ?? "")
            return choice.finish_reason ?? "stop"
        }
        var finish: String?
        var text = ""
        var lastUpdate = Date.distantPast
        defer { update(text) }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { return finish ?? "stop" }
            let chunk = try JSONDecoder().decode(Chunk.self, from: Data(payload.utf8))
            if let error = chunk.error { throw GPUCheckError(error.message ?? "模型生成失败") }
            guard let choice = chunk.choices?.first else { continue }
            if let reason = choice.finish_reason { finish = reason }
            guard let part = choice.delta?.content, !part.isEmpty else { continue }
            text += part
            if Date().timeIntervalSince(lastUpdate) >= 0.08 {
                update(text)
                lastUpdate = Date()
            }
        }
        guard let finish else { throw GPUCheckError("连接中断，回复可能不完整。") }
        return finish
    }
}
