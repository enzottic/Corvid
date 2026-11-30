import Foundation
import CorvidShared
import NIOCore

/// A run's events as a server-sent event body, with a comment line every `heartbeat` while nothing else is sent.
///
/// A tool call or an approval can keep a run quiet for minutes. Without a heartbeat, proxies drop the idle connection,
/// and a client can't tell a quiet run from a connection that died without closing, like a phone moving from Wi-Fi
/// to cellular. With one, a client that hears nothing for a few heartbeats knows to reconnect.
enum EventStream {
    static let heartbeat: Duration = .seconds(15)
    static let heartbeatLine = ": ping\n\n"

    static func body(_ events: AsyncStream<SequencedEvent>, heartbeat: Duration = heartbeat) -> AsyncStream<ByteBuffer> {
        let (stream, continuation) = AsyncStream.makeStream(of: ByteBuffer.self, bufferingPolicy: .unbounded)
        let encoder = JSONEncoder.corvid
        let forward = Task {
            for await event in events {
                let json = (try? encoder.encode(event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                continuation.yield(ByteBuffer(string: "id: \(event.seq)\ndata: \(json)\n\n"))
            }
            continuation.finish()
        }
        let ping = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: heartbeat)
                guard !Task.isCancelled else { break }
                continuation.yield(ByteBuffer(string: heartbeatLine))
            }
        }
        continuation.onTermination = { _ in
            forward.cancel()
            ping.cancel()
        }
        return stream
    }
}
