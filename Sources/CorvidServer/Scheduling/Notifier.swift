import AsyncHTTPClient
import CorvidShared
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import NIOCore

/// Where an APNs push goes and how to sign it. Read from `apns.json` and `apns-key.p8` in the data directory.
struct APNsCredentials: Sendable {
    var keyID: String
    var teamID: String
    var topic: String
    var privateKey: P256.Signing.PrivateKey

    private struct File: Decodable {
        var keyID: String
        var teamID: String
        var topic: String?
    }

    static let defaultTopic = "me.enzottic.corvid"

    static func load(from directory: URL) -> APNsCredentials? {
        let configURL = directory.appendingPathComponent("apns.json")
        let keyURL = directory.appendingPathComponent("apns-key.p8")
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: configURL))
            let pem = try String(contentsOf: keyURL, encoding: .utf8)
            return APNsCredentials(
                keyID: file.keyID.trimmingCharacters(in: .whitespacesAndNewlines),
                teamID: file.teamID.trimmingCharacters(in: .whitespacesAndNewlines),
                topic: file.topic ?? defaultTopic,
                privateKey: try P256.Signing.PrivateKey(pemRepresentation: pem)
            )
        } catch {
            print("WARNING: push notifications are off: couldn't read apns.json or apns-key.p8 (\(error)).")
            return nil
        }
    }
}

struct RegisteredDevice: Codable, Sendable, Equatable {
    var token: String
    var environment: RegisterDeviceRequest.Environment
    var name: String?
    var registeredAt: Date
}

struct PushMessage: Sendable, Equatable {
    var title: String
    var subtitle: String?
    var body: String
    var personaID: UUID?
    /// Tells the app what it's about, so it can skip a banner for something already on screen.
    var kind: Kind?

    enum Kind: String, Sendable {
        /// A persona is waiting for the user to allow or deny an action.
        case approval
    }
}

/// Sends push notifications to every registered device through APNs.
actor Notifier {
    private let credentials: APNsCredentials?
    private let devicesURL: URL
    private var devices: [RegisteredDevice]
    private var cachedJWT: (token: String, issuedAt: Date)?

    init(directory: URL, credentials: APNsCredentials?) {
        self.credentials = credentials
        devicesURL = directory.appendingPathComponent("devices.json")
        devices = (try? Data(contentsOf: devicesURL)).flatMap { try? JSONDecoder.corvid.decode([RegisteredDevice].self, from: $0) } ?? []
    }

    var status: NotificationStatus {
        NotificationStatus(isConfigured: credentials != nil, deviceCount: devices.count)
    }

    func register(_ request: RegisterDeviceRequest) -> Bool {
        let token = request.token.lowercased().filter(\.isHexDigit)
        guard token.count >= 32 else { return false }
        devices.removeAll { $0.token == token }
        devices.append(RegisteredDevice(token: token, environment: request.environment, name: request.name, registeredAt: Date()))
        persist()
        return true
    }

    func unregister(token: String) {
        devices.removeAll { $0.token == token.lowercased() }
        persist()
    }

    /// Sends to every device. Returns how many accepted it.
    @discardableResult
    func send(_ message: PushMessage) async -> Int {
        guard let credentials else {
            print("Notification (push not set up): \(message.title): \(message.body)")
            return 0
        }
        guard !devices.isEmpty else {
            print("Notification (no devices registered): \(message.title): \(message.body)")
            return 0
        }
        let payload = Self.payload(for: message)
        var delivered = 0
        for device in devices {
            switch await post(payload, to: device, credentials: credentials) {
            case .delivered:
                delivered += 1
            case .deviceGone:
                devices.removeAll { $0.token == device.token }
                persist()
            case .failed(let reason):
                print("WARNING: push to \(device.name ?? String(device.token.prefix(8))) failed: \(reason)")
            }
        }
        return delivered
    }

    static func payload(for message: PushMessage) -> Data {
        var alert: [String: String] = ["title": message.title, "body": String(message.body.prefix(1_000))]
        if let subtitle = message.subtitle { alert["subtitle"] = subtitle }
        var aps: [String: Any] = ["alert": alert, "sound": "default"]
        var root: [String: Any] = [:]
        if let personaID = message.personaID {
            aps["thread-id"] = personaID.uuidString
            root["personaID"] = personaID.uuidString
        }
        if let kind = message.kind { root["kind"] = kind.rawValue }
        root["aps"] = aps
        return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
    }

    private enum PostResult {
        case delivered
        case deviceGone
        case failed(String)
    }

    /// APNs only speaks HTTP/2, so this goes through AsyncHTTPClient, which does it the same way on macOS and Linux.
    private func post(_ payload: Data, to device: RegisteredDevice, credentials: APNsCredentials) async -> PostResult {
        let host = device.environment == .sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com"
        var request = HTTPClientRequest(url: "https://\(host)/3/device/\(device.token)")
        request.method = .POST
        request.headers.add(name: "authorization", value: "bearer \(jwt(credentials))")
        request.headers.add(name: "apns-topic", value: credentials.topic)
        request.headers.add(name: "apns-push-type", value: "alert")
        request.headers.add(name: "apns-priority", value: "10")
        request.body = .bytes(ByteBuffer(bytes: payload))
        do {
            let response = try await HTTPClient.shared.execute(request, timeout: .seconds(30))
            let body = try await response.body.collect(upTo: 64 * 1024)
            let status = Int(response.status.code)
            if status == 200 { return .delivered }
            let data = Data(body.readableBytesView)
            let reason = (try? JSONDecoder().decode([String: String].self, from: data))?["reason"] ?? "HTTP \(status)"
            if status == 410 || ["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"].contains(reason) {
                return .deviceGone
            }
            if status == 403 { cachedJWT = nil }
            return .failed(reason)
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// APNs wants a provider token refreshed between 20 and 60 minutes old.
    private func jwt(_ credentials: APNsCredentials, now: Date = Date()) -> String {
        if let cachedJWT, now.timeIntervalSince(cachedJWT.issuedAt) < 40 * 60 { return cachedJWT.token }
        let token = Self.makeJWT(credentials, issuedAt: now)
        cachedJWT = (token, now)
        return token
    }

    static func makeJWT(_ credentials: APNsCredentials, issuedAt: Date) -> String {
        let header = base64URL(Data(#"{"alg":"ES256","kid":"\#(credentials.keyID)"}"#.utf8))
        let claims = base64URL(Data(#"{"iss":"\#(credentials.teamID)","iat":\#(Int(issuedAt.timeIntervalSince1970))}"#.utf8))
        let signingInput = "\(header).\(claims)"
        let signature = (try? credentials.privateKey.signature(for: Data(signingInput.utf8)).rawRepresentation) ?? Data()
        return "\(signingInput).\(base64URL(signature))"
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func persist() {
        guard let data = try? JSONEncoder.corvid.encode(devices) else { return }
        try? data.write(to: devicesURL, options: .atomic)
    }
}
