import Darwin
import Foundation

/// Long-lived VMs and the replacement helper must survive DevHub, including Force Quit.
enum DetachedProcess {
    @discardableResult
    static func launch(_ executable: String, arguments: [String], onExit: @escaping (Int32) -> Void = { _ in }) throws -> pid_t {
        try launch(executable, arguments: arguments, environmentOverrides: [:], captureOutput: false) { status, _ in onExit(status) }
    }

    @discardableResult
    static func launchCapturingOutput(_ executable: String, arguments: [String], environmentOverrides: [String: String] = [:],
                                      onExit: @escaping (Int32, String) -> Void) throws -> pid_t {
        try launch(executable, arguments: arguments, environmentOverrides: environmentOverrides, captureOutput: true, onExit: onExit)
    }

    private static func launch(_ executable: String, arguments: [String], environmentOverrides: [String: String], captureOutput: Bool,
                               onExit: @escaping (Int32, String) -> Void) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        func check(_ status: Int32) throws {
            if status != 0 { throw MirrorError("Cannot start \(URL(fileURLWithPath: executable).lastPathComponent): \(String(cString: strerror(status)))") }
        }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        sigfillset(&mask)
        try check(posix_spawnattr_setsigdefault(&attributes, &mask))
        // libSystem SPI also used by Chromium/LLDB: don't attribute the child to this app.
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else {
            throw MirrorError("This macOS version cannot start independent device processes.")
        }
        try check(unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1))

        var sockets: [Int32] = [-1, -1]
        defer { for socket in sockets where socket >= 0 { close(socket) } }
        if captureOutput {
            try check(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 ? 0 : errno)
            for socket in sockets {
                try check(fcntl(socket, F_SETFD, FD_CLOEXEC) == 0 ? 0 : errno)
            }
            // A detached emulator can keep writing after DevHub quits or is force quit.
            var enabled: Int32 = 1
            try check(setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 ? 0 : errno)
        }
        for descriptor in [STDOUT_FILENO, STDERR_FILENO] {
            if captureOutput {
                try check(posix_spawn_file_actions_adddup2(&actions, sockets[1], descriptor))
            } else {
                try check(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_WRONLY, 0))
            }
        }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        let strings = ([executable] + arguments).map { strdup($0)! }
        defer { strings.forEach { free($0) } }
        var argv = strings.map { Optional($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.merging(environmentOverrides) { _, override in override }
            .map { strdup("\($0.key)=\($0.value)")! }
        defer { environment.forEach { free($0) } }
        var envp = environment.map { Optional($0) } + [nil]
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
        let output = captureOutput ? OutputCapture(reader: sockets[0]) : nil
        sockets[0] = -1  // OutputCapture now owns the read descriptor.
        let child = pid
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child, &status, 0) } while result == -1 && errno == EINTR
            onExit(result == -1 ? -1 : status, output?.finish() ?? "")
        }
        return pid
    }
}

private final class OutputCapture {
    private let queue = DispatchQueue(label: "DevHub.detachedOutput", qos: .utility)
    private let reader: Int32
    private let source: DispatchSourceRead
    private var tail = Data()
    private static let limit = 64 * 1024

    init(reader: Int32) {
        self.reader = reader
        source = DispatchSource.makeReadSource(fileDescriptor: reader, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(reader) }
        source.activate()
    }

    func finish() -> String {
        queue.sync {
            // Helpers may still hold a writer after the emulator has exited.
            drain()
            source.cancel()
            return String(decoding: tail, as: UTF8.self)
        }
    }

    private func drain() {
        guard !source.isCancelled else { return }
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        for _ in 0..<8 {
            let count = recv(reader, &bytes, bytes.count, MSG_DONTWAIT)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                if count == 0 || errno != EAGAIN { source.cancel() }
                return
            }
            tail.append(contentsOf: bytes.prefix(count))
            if tail.count > Self.limit { tail.removeFirst(tail.count - Self.limit) }
        }
    }
}
