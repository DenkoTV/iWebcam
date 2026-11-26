import Foundation

enum SRTError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }

    static func last(_ what: String) -> SRTError {
        .failed("\(what): \(String(cString: srt_getlasterror_str()))")
    }
}

/// SRT-Server im Listener-Modus. OBS verbindet sich als Caller
/// (srt://<iPhone-IP>:<Port>?mode=caller). Es gibt immer höchstens einen
/// Empfänger; eine neue Verbindung ersetzt die alte.
final class SRTServer {
    let port: Int
    let latencyMs: Int

    /// Wird mit der IP des Empfängers aufgerufen, oder mit nil, wenn er weg ist.
    var onClientChanged: ((String?) -> Void)?

    private static let startup: Void = { _ = srt_startup() }()

    /// Live-Modus: jede Nachricht trägt höchstens 1316 Byte (7 TS-Pakete).
    private static let payloadSize = 1316

    private let lock = NSLock()
    private var listener: SRTSOCKET = SRT_INVALID_SOCK
    private var client: SRTSOCKET = SRT_INVALID_SOCK
    private var running = false

    init(port: Int, latencyMs: Int) {
        self.port = port
        self.latencyMs = latencyMs
        _ = SRTServer.startup
    }

    var hasClient: Bool {
        lock.lock()
        defer { lock.unlock() }
        return client != SRT_INVALID_SOCK
    }

    func start() throws {
        let socket = srt_create_socket()
        guard socket != SRT_INVALID_SOCK else { throw SRTError.last("SRT-Socket") }

        // Wird beim Verbindungsaufbau mit dem Empfänger ausgehandelt (das Maximum gilt).
        var latency = Int32(latencyMs)
        _ = srt_setsockflag(socket, SRTO_LATENCY, &latency, Int32(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                srt_bind(socket, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult != SRT_ERROR else {
            let error = SRTError.last("Port \(port)")
            srt_close(socket)
            throw error
        }
        guard srt_listen(socket, 1) != SRT_ERROR else {
            let error = SRTError.last("Listen")
            srt_close(socket)
            throw error
        }

        lock.lock()
        listener = socket
        running = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(listener: socket)
        }
        thread.name = "srt.accept"
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        let oldListener = listener
        let oldClient = client
        listener = SRT_INVALID_SOCK
        client = SRT_INVALID_SOCK
        lock.unlock()

        if oldClient != SRT_INVALID_SOCK { srt_close(oldClient) }
        if oldListener != SRT_INVALID_SOCK { srt_close(oldListener) }
    }

    /// Schickt fertige TS-Daten (Vielfaches von 188 Byte). Gibt false zurück,
    /// wenn kein Empfänger da ist oder die Verbindung abgerissen ist.
    @discardableResult
    func send(_ data: [UInt8]) -> Bool {
        lock.lock()
        let socket = client
        lock.unlock()
        guard socket != SRT_INVALID_SOCK else { return false }

        let ok: Bool = data.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let length = min(SRTServer.payloadSize, buffer.count - offset)
                let result = (base + offset).withMemoryRebound(to: CChar.self, capacity: length) {
                    srt_sendmsg2(socket, $0, Int32(length), nil)
                }
                if result == SRT_ERROR { return false }
                offset += length
            }
            return true
        }

        if !ok {
            lock.lock()
            let wasCurrent = client == socket
            if wasCurrent { client = SRT_INVALID_SOCK }
            lock.unlock()
            if wasCurrent {
                srt_close(socket)
                onClientChanged?(nil)
            }
        }
        return ok
    }

    private func acceptLoop(listener socket: SRTSOCKET) {
        while true {
            var storage = sockaddr_storage()
            var length = Int32(MemoryLayout<sockaddr_storage>.size)
            let accepted = withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    srt_accept(socket, $0, &length)
                }
            }

            lock.lock()
            let isRunning = running
            lock.unlock()

            if accepted == SRT_INVALID_SOCK {
                if !isRunning { return }
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if !isRunning {
                srt_close(accepted)
                return
            }

            let peer = SRTServer.describe(storage)
            lock.lock()
            let old = client
            client = accepted
            lock.unlock()
            if old != SRT_INVALID_SOCK { srt_close(old) }
            onClientChanged?(peer)
        }
    }

    private static func describe(_ address: sockaddr_storage) -> String {
        var copy = address
        let length = socklen_t(copy.ss_len)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafePointer(to: &copy) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return result == 0 ? String(cString: host) : "unbekannt"
    }
}
