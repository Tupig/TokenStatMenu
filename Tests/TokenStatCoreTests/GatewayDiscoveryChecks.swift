import Foundation
import Network
import TokenStatCore

extension CoreChecks {
    static func proxyChecks() throws {
        // Loopback-only smoke coverage: no credentials or remote service is contacted.
        var config = AppConfiguration(); config.port = 28765; config.endpoint = "http://127.0.0.1:28766/v1/chat/completions"
        let server = ProxyServer(engine: MetricsEngine())
        let ready = DispatchSemaphore(value: 0)
        server.onStatus = { status in if status.contains("监听 127.0.0.1") { ready.signal() } }
        server.start(config: config, apiKey: "synthetic-upstream", localKey: "local-fixture")
        defer { server.stop() }
        check(ready.wait(timeout: .now() + 3) == .success, "proxy binds loopback listener")

        func request(_ raw: String) -> (Int, String) {
            let sem = DispatchSemaphore(value: 0); var result = (0, "")
            var req = URLRequest(url: URL(string: "http://127.0.0.1:28765/v1/chat/completions")!)
            req.httpMethod = "POST"; req.httpBody = Data(raw.utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            URLSession.shared.dataTask(with: req) { data, response, _ in
                result = ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data ?? Data(), as: UTF8.self)); sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 3); return result
        }
        var health = URLRequest(url: URL(string: "http://127.0.0.1:28765/health")!); health.httpMethod = "GET"
        let healthSem = DispatchSemaphore(value: 0); var healthCode = 0
        URLSession.shared.dataTask(with: health) { _, response, _ in healthCode = (response as? HTTPURLResponse)?.statusCode ?? 0; healthSem.signal() }.resume()
        _ = healthSem.wait(timeout: .now() + 3)
        check(healthCode == 200, "proxy health endpoint is available")
        var status = URLRequest(url: URL(string: "http://127.0.0.1:28765/tokenstat/status")!); status.httpMethod = "GET"
        status.setValue("Bearer local-fixture", forHTTPHeaderField: "Authorization")
        let statusSem = DispatchSemaphore(value: 0); var statusCode = 0; var statusBody = ""
        URLSession.shared.dataTask(with: status) { data, response, _ in statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0; statusBody = String(decoding: data ?? Data(), as: UTF8.self); statusSem.signal() }.resume()
        _ = statusSem.wait(timeout: .now() + 3)
        check(statusCode == 200 && statusBody.contains("requests"), "authenticated status returns synthetic snapshot")
        var unauthorized = URLRequest(url: URL(string: "http://127.0.0.1:28765/tokenstat/status")!); unauthorized.httpMethod = "GET"
        let unauthorizedSem = DispatchSemaphore(value: 0); var unauthorizedCode = 0
        URLSession.shared.dataTask(with: unauthorized) { _, response, _ in unauthorizedCode = (response as? HTTPURLResponse)?.statusCode ?? 0; unauthorizedSem.signal() }.resume()
        _ = unauthorizedSem.wait(timeout: .now() + 3)
        check(unauthorizedCode == 401, "status rejects missing local token")
        let malformed = request("not-json")
        check((400...499).contains(malformed.0), "malformed request receives bounded client error")

        // End-to-end transport coverage against a synthetic loopback upstream.
        let upstreamReady = DispatchSemaphore(value: 0)
        let upstreamParameters = NWParameters.tcp
        upstreamParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let upstream = try NWListener(using: upstreamParameters)
        upstream.stateUpdateHandler = { state in if case .ready = state { upstreamReady.signal() } }
        upstream.newConnectionHandler = { connection in
            connection.start(queue: DispatchQueue.global(qos: .utility))
            var decoder = HTTPDecoder()
            func receiveRequest() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, complete, error in
                    guard error == nil, let data else { connection.cancel(); return }
                    do {
                        if let request = try decoder.feed(data) {
                            let payload = try JSONSerialization.jsonObject(with: request.body) as? [String: Any]
                            let streaming = payload?["stream"] as? Bool == true
                            let normal = #"{"choices":[{"message":{"content":"synthetic-ok"}}],"usage":{"prompt_tokens":7,"completion_tokens":3}}"#
                            let event = #"{"choices":[{"delta":{"content":"synthetic-event"}}],"usage":{"prompt_tokens":11,"completion_tokens":5}}"#
                            let body = Data((streaming ? "data: \(event)\n\ndata: [DONE]\n\n" : normal).utf8)
                            let type = streaming ? "text/event-stream" : "application/json"
                            var response = Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nX-Synthetic-Irrelevant: should-not-forward\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                            response.append(body)
                            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                        } else if complete { connection.cancel() }
                        else { receiveRequest() }
                    } catch { connection.cancel() }
                }
            }
            receiveRequest()
        }
        upstream.start(queue: DispatchQueue.global(qos: .utility))
        check(upstreamReady.wait(timeout: .now() + 3) == .success, "synthetic upstream binds loopback")
        guard let upstreamPort = upstream.port else {
            upstream.cancel(); return
        }
        let upstreamPortValue = Int(upstreamPort.rawValue)
        var transportConfig = AppConfiguration()
        transportConfig.port = 28766
        transportConfig.endpoint = "http://127.0.0.1:\(upstreamPortValue)/v1/chat/completions"
        transportConfig.model = "synthetic-model"
        let transportEngine = MetricsEngine()
        let transportProxy = ProxyServer(engine: transportEngine)
        let transportReady = DispatchSemaphore(value: 0)
        transportProxy.onStatus = { status in if status.contains("监听 127.0.0.1") { transportReady.signal() } }
        transportProxy.start(config: transportConfig, apiKey: "synthetic-upstream-key", localKey: "local-fixture")
        defer { transportProxy.stop(); upstream.cancel() }
        check(transportReady.wait(timeout: .now() + 3) == .success, "transport proxy binds loopback")
        for streaming in [false, true] {
            var outbound = URLRequest(url: URL(string: "http://127.0.0.1:28766/v1/chat/completions")!)
            outbound.httpMethod = "POST"
            outbound.setValue("application/json", forHTTPHeaderField: "Content-Type")
            outbound.setValue("Bearer local-fixture", forHTTPHeaderField: "Authorization")
            outbound.httpBody = Data("{\"stream\":\(streaming),\"messages\":[{\"role\":\"user\",\"content\":\"fixture\"}]}".utf8)
            let transportSem = DispatchSemaphore(value: 0)
            var transportData = Data()
            var transportResponse: HTTPURLResponse?
            let task = URLSession.shared.dataTask(with: outbound) { data, response, _ in
                transportData = data ?? Data()
                transportResponse = response as? HTTPURLResponse
                transportSem.signal()
            }
            task.resume()
            guard transportSem.wait(timeout: .now() + 5) == .success else {
                task.cancel()
                throw StatError.message("Synthetic proxy transfer timed out")
            }
            let text = String(decoding: transportData, as: UTF8.self)
            let correctPayload = streaming ? (text.contains("synthetic-event") && text.contains("[DONE]")) : text.contains("synthetic-ok")
            check(transportResponse?.statusCode == 200 && correctPayload, "proxy transfers synthetic JSON/SSE response")
            check(transportResponse?.value(forHTTPHeaderField: "X-Synthetic-Irrelevant") == nil,
                  "proxy strips irrelevant upstream response headers")
        }
        let snapshot = transportEngine.snapshot()
        check(snapshot.requests == 2 && snapshot.failures == 0 && snapshot.input == 18 && snapshot.output == 8,
              "proxy accounts for authoritative totals from both JSON and completed SSE")
    }

    static func gatewayChecks() throws {
        let text = #"""
        model_provider = "corp"
        model = "example-model"
        api_key = "fixture-secret-do-not-copy"
        [model_providers.corp]
        base_url = "https://gateway.example/airoute"
        wire_api = "responses"
        experimental_bearer_token = "fixture-private-token"
        [model_providers.local]
        base_url = 'http://localhost:1234/v1'
        wire_api = "chat"
        """#
        let found = GatewayDiscovery.codexCandidates(text, source: "fixture")
        check(found.count == 2 && found.first?.isActive == true, "discover active provider first")
        check(found.first?.endpoint == "https://gateway.example/airoute/responses", "preserve enterprise base path without inventing v1")
        check(found.first?.model == "example-model" && found.last?.model == "", "model belongs to selected provider only")
        check(GatewayDiscovery.originKey(found.first!.endpoint) == "https://gateway.example:443",
            "route verification reduces a provider endpoint to its credential-free origin")
        check(GatewayDiscovery.originKey("https://user:password@gateway.example/v1") == nil,
            "route origin matching rejects embedded credentials")
        var config = AppConfiguration(); config.endpoint = found[0].endpoint
        let mappedResponses = try config.upstreamURL(for: "/v1/responses")
        check(mappedResponses.absoluteString == "https://gateway.example/airoute/responses", "Responses proxy preserves non-v1 upstream")
        let mappedChat = try config.upstreamURL(for: "/v1/chat/completions")
        check(mappedChat.path == "/airoute/chat/completions", "Chat mapping preserves non-v1 upstream")
        _ = try config.validated()
        let profile = text + "\n[profiles.work]\nmodel_provider = \"local\"\nmodel = \"profile-model\"\n"
        let selected = GatewayDiscovery.codexCandidates("profile = \"work\"\n" + profile, source: "fixture")
        check(selected.first?.provider == "local" && selected.first?.model == "profile-model", "active profile overrides root model and provider")
        let bad = ["https://user:password@example.com/v1", "https://example.com/v1?api_key=fixture", "https://example.com/v1#fixture", "file:///tmp/config", "https://example.com/%0a/v1"]
        for url in bad {
            check(GatewayDiscovery.candidate(baseURL: url, provider: "fixture", source: "fixture") == nil, "reject credential-bearing or invalid discovery URL")
        }
        let duplicate = text + "\n[model_providers.corp]\nbase_url = \"https://other.example/v1\"\n"
        check(!GatewayDiscovery.codexCandidates(duplicate, source: "fixture").contains { $0.provider == "corp" }, "ambiguous duplicate base URL not imported")
        let embedded = "instructions = \"\"\"\n[model_providers.fake]\nbase_url = \"https://fake.example/v1\"\n\"\"\"\n" + text
        check(GatewayDiscovery.codexCandidates(embedded, source: "fixture").count == 2, "multiline instruction content never becomes provider config")
        let env = GatewayDiscovery.environmentCandidates(["OPENAI_BASE_URL":"https://example.com/v1", "OPENAI_API_KEY":"fixture-secret", "OLLAMA_HOST":"127.0.0.1:11434"])
        check(env.count == 2 && env.last?.endpoint == "http://127.0.0.1:11434/api/chat", "allowlisted environment discovery and native Ollama endpoint")
        let encoded = try JSONEncoder().encode(found + env)
        let output = String(decoding: encoded, as: UTF8.self)
        check(!output.contains("fixture-secret") && !output.contains("private-token") && !output.contains("api_key"), "candidate model contains no authentication fields")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.toml")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let disk = GatewayDiscovery.readCodexConfig(at: file, source: "fixture")
        check(disk.count == 2, "bounded local file discovery")
        try String(repeating: "a", count: 1_048_577).write(to: file, atomically: true, encoding: .utf8)
        check(GatewayDiscovery.readCodexConfig(at: file, source: "fixture").isEmpty, "oversized discovery file refused")
    }
}
