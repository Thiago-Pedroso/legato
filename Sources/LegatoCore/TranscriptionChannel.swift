import Darwin
import Foundation

/// Lets `Legato --transcribe` use the model the open app already holds in memory, instead of
/// loading a copy of its own. A Unix socket in the app's support folder, readable by the user
/// alone: nothing listens on the network, and other accounts on the Mac cannot connect.
///
/// One request per connection, as a line of JSON each way.
public enum TranscriptionChannel {
    public static var socketPath: String { AppPaths.support.appendingPathComponent("transcribe.sock").path }

    public struct Request: Codable, Equatable {
        /// Absolute path of the audio file. The app's working directory is not the caller's.
        public var path: String
        public var model: LocalModel

        public init(path: String, model: LocalModel) {
            self.path = path
            self.model = model
        }
    }

    public struct Response: Codable, Equatable {
        /// The final text, as `--transcribe` prints it.
        public var text: String = ""
        /// What the model wrote before corrections, for the diagnostics on stderr.
        public var heard: String = ""
        public var confidence: Float = 0
        public var audioSeconds: Double = 0
        public var transcribeSeconds: Double = 0
        /// Set when the request had to load the model first.
        public var loadSeconds: Double?
        /// The language check would have held this back in a dictation.
        public var heldBack: Bool = false
        /// Why the app did not transcribe. The caller then loads the model itself.
        public var error: String?

        public init() {}
        public init(error: String) { self.error = error }
    }

    public enum Failure: LocalizedError, Equatable {
        /// No app listening, or the socket could not be set up.
        case unavailable(String)
        /// The app answered, but declined this request.
        case declined(String)
        case badReply

        public var errorDescription: String? {
            switch self {
            case .unavailable(let reason): return reason
            case .declined(let reason): return reason
            case .badReply: return "unexpected reply from the app"
            }
        }
    }

    /// Sends one request to the open app and waits for the text.
    public static func send(_ request: Request, to path: String = socketPath, timeout: TimeInterval = 120) throws -> Response {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable(String(cString: strerror(errno))) }
        defer { close(fd) }
        UnixSocket.configure(fd, timeout: timeout)
        var address = try UnixSocket.address(path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let reason = errno == ENOENT || errno == ECONNREFUSED ? "Legato is not open, or not sharing its model" : String(cString: strerror(errno))
            throw Failure.unavailable(reason)
        }
        guard UnixSocket.writeLine(fd, try JSONEncoder().encode(request)) else {
            throw Failure.unavailable("could not send the request")
        }
        guard let line = UnixSocket.readLine(fd), let response = try? JSONDecoder().decode(Response.self, from: line)
        else { throw Failure.badReply }
        if let error = response.error { throw Failure.declined(error) }
        return response
    }
}

/// The app side of the channel. Requests are answered one at a time, in the order they arrive.
public final class TranscriptionServer: @unchecked Sendable {
    public typealias Handler = @Sendable (TranscriptionChannel.Request) async -> TranscriptionChannel.Response

    public let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "Legato.TranscriptionServer")
    private var source: DispatchSourceRead?

    public init(path: String = TranscriptionChannel.socketPath, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    public func start() throws {
        guard source == nil else { return }
        // A socket left behind by a crash is replaced; anything else at that path is left alone.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else {
                throw TranscriptionChannel.Failure.unavailable("\(path) exists and is not a socket")
            }
            unlink(path)
        }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        // Bound inside a fresh owner-only folder, made 0600 and only then moved into place, so there
        // is no moment when another account could connect. umask would do it too, but it is
        // process-wide and would change the mode of files other threads create meanwhile.
        var template = Array((URL(fileURLWithPath: path).deletingLastPathComponent().path + "/.sock-XXXXXX").utf8CString)
        guard let folder = mkdtemp(&template).map({ String(cString: $0) }) else {
            throw TranscriptionChannel.Failure.unavailable(String(cString: strerror(errno)))
        }
        defer { rmdir(folder) }
        let staging = folder + "/s"
        var address = try UnixSocket.address(staging)
        _ = try UnixSocket.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TranscriptionChannel.Failure.unavailable(String(cString: strerror(errno))) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(staging, 0o600) == 0, rename(staging, path) == 0, listen(fd, 8) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(staging)
            close(fd)
            throw TranscriptionChannel.Failure.unavailable(reason)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }

    public func stop() {
        guard let source else { return }
        source.cancel()
        self.source = nil
        unlink(path)
    }

    deinit { stop() }

    private func acceptPending(_ listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            serve(client)
            close(client)
        }
    }

    private func serve(_ client: Int32) {
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        // A client that connects and then says nothing must not hold up the next one.
        UnixSocket.configure(client, timeout: 5)
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        let response: TranscriptionChannel.Response
        if let line = UnixSocket.readLine(client),
            let request = try? JSONDecoder().decode(TranscriptionChannel.Request.self, from: line)
        {
            response = Self.wait { [handler] in await handler(request) }
        } else {
            response = TranscriptionChannel.Response(error: "malformed request")
        }
        if let data = try? JSONEncoder().encode(response) { _ = UnixSocket.writeLine(client, data) }
    }

    /// Blocks this server's queue, never the app's, until the handler answers.
    private static func wait(_ work: @escaping @Sendable () async -> TranscriptionChannel.Response) -> TranscriptionChannel.Response {
        final class Box: @unchecked Sendable { var value = TranscriptionChannel.Response() }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await work()
            done.signal()
        }
        done.wait()
        return box.value
    }
}

enum UnixSocket {
    /// Requests are a path and a model name; a reply is a transcript. Anything this big is a mistake.
    static let lineLimit = 1 << 20

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            throw TranscriptionChannel.Failure.unavailable("socket path longer than \(capacity - 1) bytes: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    static func configure(_ fd: Int32, timeout: TimeInterval) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeLine(_ fd: Int32, _ data: Data) -> Bool {
        var bytes = [UInt8](data)
        bytes.append(UInt8(ascii: "\n"))
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    /// Reads up to the first newline. Nil on timeout, a closed connection or an oversized line.
    static func readLine(_ fd: Int32) -> Data? {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while line.count < lineLimit {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            if let end = buffer[..<count].firstIndex(of: UInt8(ascii: "\n")) {
                line.append(contentsOf: buffer[..<end])
                return line
            }
            line.append(contentsOf: buffer[..<count])
        }
        return nil
    }
}
