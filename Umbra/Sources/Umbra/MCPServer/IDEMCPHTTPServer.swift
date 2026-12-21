import Foundation
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix
import UmbraMCPSupport

/// Loopback-only (`127.0.0.1`) SwiftNIO HTTP/1.1 listener fronting `IDEMCPRouter`.
/// Supports streaming SSE responses with backpressure, 4 MiB request body caps, and request
/// cancellation when a client disconnects.
final class IDEMCPHTTPServer: @unchecked Sendable {
    static let maxBodySize = 4 << 20

    let port: Int
    let router: IDEMCPRouter

    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let activeChannels: ActiveChannelTracker
    private let activeTasks: ActiveTaskTracker
    private let stopLock = NSLock()
    private var isStopped = false

    private init(
        port: Int,
        router: IDEMCPRouter,
        group: MultiThreadedEventLoopGroup,
        channel: any Channel,
        activeChannels: ActiveChannelTracker,
        activeTasks: ActiveTaskTracker
    ) {
        self.port = port
        self.router = router
        self.group = group
        self.channel = channel
        self.activeChannels = activeChannels
        self.activeTasks = activeTasks
    }

    var endpointURLString: String {
        "http://127.0.0.1:\(port)\(UmbraMCPConstants.endpointPath)"
    }

    /// Binds to `127.0.0.1:<requestedPort>` (`0` selects an ephemeral port), initializes the router
    /// with the actual bound port (for `OriginValidator` and `ServerCard`), and starts serving.
    static func start(
        requestedPort: Int,
        token: String,
        permissions: IDEMCPServerPermissions,
        provider: any IDEMCPWorkspaceProvider,
        taskManager: TaskManager = TaskManager(),
        onSessionCountChanged: (@Sendable (Int) -> Void)? = nil
    ) async throws -> IDEMCPHTTPServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let routerBox = RouterBox()
        let activeChannels = ActiveChannelTracker()
        let activeTasks = ActiveTaskTracker()

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                activeChannels.add(channel)
                channel.closeFuture.whenComplete { _ in
                    activeChannels.remove(channel)
                }
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        IDEMCPHTTPChannelHandler(routerBox: routerBox, activeTasks: activeTasks)
                    )
                }
            }

        do {
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: requestedPort).get()
            guard let boundPort = channel.localAddress?.port else {
                try? await channel.close().get()
                try? await group.shutdownGracefully()
                throw IDEMCPWorkspaceError.operationFailed("Could not determine bound loopback port.")
            }

            let router = try IDEMCPRouter(
                port: boundPort,
                token: token,
                permissions: permissions,
                provider: provider,
                taskManager: taskManager,
                onSessionCountChanged: onSessionCountChanged
            )
            try await router.start()
            routerBox.set(router)
            return IDEMCPHTTPServer(
                port: boundPort,
                router: router,
                group: group,
                channel: channel,
                activeChannels: activeChannels,
                activeTasks: activeTasks
            )
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    func stop() async {
        let shouldStop: Bool = stopLock.withLock {
            if isStopped { return false }
            isStopped = true
            return true
        }
        guard shouldStop else { return }

        // Stop accepting new connections, close open child channels, stop the MCP router (which
        // finishes active SSE streams), wait for all in-flight handler tasks to drain, and then
        // shut down the NIO EventLoopGroup cleanly.
        try? await channel.close().get()
        await activeChannels.closeAll()
        await router.stop()
        await activeTasks.cancelAndWaitAll()
        try? await group.shutdownGracefully()
    }
}

private final class ActiveChannelTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: any Channel] = [:]

    func add(_ channel: any Channel) {
        lock.withLock {
            channels[ObjectIdentifier(channel)] = channel
        }
    }

    func remove(_ channel: any Channel) {
        lock.withLock {
            _ = channels.removeValue(forKey: ObjectIdentifier(channel))
        }
    }

    func closeAll() async {
        let snapshot: [any Channel] = lock.withLock { Array(channels.values) }
        for channel in snapshot {
            try? await channel.close().get()
        }
    }
}

private final class ActiveTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]

    @discardableResult
    func track(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            await operation()
            self.remove(id)
        }
        lock.withLock {
            tasks[id] = task
        }
        return task
    }

    private func remove(_ id: UUID) {
        lock.withLock {
            _ = tasks.removeValue(forKey: id)
        }
    }

    func cancelAndWaitAll() async {
        let snapshot: [Task<Void, Never>] = lock.withLock {
            let values = Array(tasks.values)
            return values
        }
        for task in snapshot {
            task.cancel()
        }
        for task in snapshot {
            await task.value
        }
    }
}

private final class RouterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var router: IDEMCPRouter?

    func set(_ router: IDEMCPRouter) {
        lock.withLock {
            self.router = router
        }
    }

    func get() -> IDEMCPRouter? {
        lock.withLock { router }
    }
}

private final class IDEMCPHTTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let routerBox: RouterBox
    private let activeTasks: ActiveTaskTracker
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var bodyTooLarge = false
    private var activeTask: Task<Void, Never>?

    init(routerBox: RouterBox, activeTasks: ActiveTaskTracker) {
        self.routerBox = routerBox
        self.activeTasks = activeTasks
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.clear()
            bodyTooLarge = false
        case .body(var chunk):
            guard !bodyTooLarge else { return }
            guard body.readableBytes + chunk.readableBytes <= IDEMCPHTTPServer.maxBodySize else {
                bodyTooLarge = true
                body.clear()
                return
            }
            body.writeBuffer(&chunk)
        case .end:
            guard let head else { return }
            let version = head.version
            let eventLoop = context.eventLoop
            let channel = context.channel
            if bodyTooLarge {
                let response = HTTPResponse.error(statusCode: 413, .invalidRequest("Request body too large"))
                nonisolated(unsafe) let context = context
                activeTask = activeTasks.track {
                    await self.write(response, version: version, eventLoop: eventLoop, channel: channel, context: context)
                    guard !Task.isCancelled else { return }
                    try? await eventLoop.submit {
                        if channel.isActive {
                            context.close(promise: nil)
                        }
                    }.get()
                }
                return
            }
            let request = makeRequest(head)
            let router = routerBox.get()
            nonisolated(unsafe) let context = context
            activeTask = activeTasks.track {
                let response: HTTPResponse
                if let router {
                    response = await router.handle(request)
                } else {
                    response = .error(statusCode: 503, .internalError("MCP server is starting"))
                }
                await self.write(response, version: version, eventLoop: eventLoop, channel: channel, context: context)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        activeTask?.cancel()
        activeTask = nil
        context.fireChannelInactive()
    }

    private func makeRequest(_ head: HTTPRequestHead) -> HTTPRequest {
        let bytes = body.readableBytes > 0 ? body.getBytes(at: body.readerIndex, length: body.readableBytes) : nil
        let path = String(head.uri.split(separator: "?").first ?? "")
        return HTTPRequest(
            method: head.method.rawValue,
            headerFields: Array(head.headers),
            body: bytes.map { Data($0) },
            path: path
        )
    }

    private func write(
        _ response: HTTPResponse,
        version: HTTPVersion,
        eventLoop: any EventLoop,
        channel: any Channel,
        context: ChannelHandlerContext
    ) async {
        guard !Task.isCancelled else { return }
        nonisolated(unsafe) let context = context
        var headers = HTTPHeaders(response.headers.map { ($0.key, $0.value) })
        if case .data(let data) = response.body, !headers.contains(name: "Content-Length") {
            headers.add(name: "Content-Length", value: String(data.count))
        } else if case .empty = response.body, !headers.contains(name: "Content-Length") {
            headers.add(name: "Content-Length", value: "0")
        }

        let responseHead = HTTPResponseHead(
            version: version,
            status: HTTPResponseStatus(statusCode: response.statusCode),
            headers: headers
        )

        let send: @Sendable (HTTPServerResponsePart) async throws -> Void = { part in
            guard !Task.isCancelled else {
                throw CancellationError()
            }
            try await eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
                guard channel.isActive else {
                    return eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                }
                return context.writeAndFlush(self.wrapOutboundOut(part))
            }.get()
        }

        do {
            try await send(.head(responseHead))
            switch response.body {
            case .empty:
                break
            case .data(let data):
                try await send(.body(.byteBuffer(ByteBuffer(bytes: data))))
            case .stream(let events):
                for try await chunk in events {
                    try await send(.body(.byteBuffer(ByteBuffer(bytes: chunk))))
                }
            }
            try await send(.end(nil))
        } catch {
            // Stream or write failed (e.g. client disconnected or server shutting down).
        }
    }
}
