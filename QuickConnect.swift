import Foundation
import Network

/// All callbacks run on the main queue, alongside the Sidecar controller.
final class QuickConnect {
    private var listener: NWListener?
    private var clients: [UUID: NWConnection] = [:]
    private var lastRequest = Date.distantPast
    private let token: String
    private let connect: () -> (Int, String)
    private(set) var status = "正在启动…"
    private(set) var port: UInt16?

    init(connect: @escaping () -> (Int, String)) {
        self.connect = connect
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "quickConnectToken") {
            token = saved
        } else {
            token = UUID().uuidString + UUID().uuidString
            defaults.set(token, forKey: "quickConnectToken")
        }
    }

    func start() {
        guard listener == nil else { return }
        do {
            let server = try NWListener(using: .tcp, on: 8766)
            listener = server
            server.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.port = server.port?.rawValue
                    self.status = "已开启"
                case .failed(let error):
                    self.status = "无法启动：\(error.localizedDescription)"
                    self.port = nil
                    self.stop()
                default: break
                }
            }
            server.newConnectionHandler = { [weak self] client in self?.accept(client) }
            server.start(queue: .main)
        } catch {
            status = "无法启动：\(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        port = nil
        for client in clients.values { client.cancel() }
        clients.removeAll()
    }

    var addresses: [String] {
        guard let port else { return [] }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            let item = entry.pointee
            guard String(cString: item.ifa_name).hasPrefix("en"), let address = item.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return "http://\(String(cString: host)):\(port)/connect/\(token)"
        }
    }

    private func accept(_ client: NWConnection) {
        guard clients.count < 8,
              case .hostPort(let host, _) = client.endpoint, Self.isLocal(host) else {
            client.cancel()
            return
        }
        let id = UUID()
        clients[id] = client
        client.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak client] in
            client?.cancel()
            self?.clients.removeValue(forKey: id)
        }
        receive(client, id: id, buffer: Data())
    }

    private static func isLocal(_ host: NWEndpoint.Host) -> Bool {
        let address = "\(host)".replacingOccurrences(of: "::ffff:", with: "")
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return address == "::1" }
        return parts[0] == 127 || parts[0] == 10 ||
            (parts[0] == 192 && parts[1] == 168) ||
            (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    private func receive(_ client: NWConnection, id: UUID, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, error == nil, let data, buffer.count + data.count <= 4096 else {
                client.cancel()
                return
            }
            let packet = buffer + data
            guard let end = packet.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete { self.receive(client, id: id, buffer: packet) }
                else { client.cancel() }
                return
            }
            let header = String(decoding: packet[..<end.lowerBound], as: UTF8.self)
            let lines = header.components(separatedBy: "\r\n")
            let request = lines.first?.split(separator: " ") ?? []
            var reply = (404, "地址无效")
            if request.count == 3, request[0] == "GET",
               request[1] == Substring("/connect/\(self.token)") {
                let browserRequest = lines.contains {
                    $0.lowercased().hasPrefix("origin:") ||
                    $0.lowercased().hasPrefix("sec-fetch-site: cross-site")
                }
                if browserRequest {
                    reply = (403, "请通过 iPad 快捷指令连接")
                } else if Date().timeIntervalSince(self.lastRequest) < 10 {
                    reply = (429, "已收到请求，请稍候再试")
                } else {
                    self.lastRequest = Date()
                    reply = self.connect()
                }
            }
            let body = Data(reply.1.utf8)
            let headerText = "HTTP/1.1 \(reply.0) Result\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n"
            client.send(content: Data(headerText.utf8) + body, completion: .contentProcessed { [weak self] _ in
                client.cancel()
                self?.clients.removeValue(forKey: id)
            })
        }
    }
}
