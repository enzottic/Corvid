import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Whether a host is on the public internet, so `fetch_url` can't be pointed at the server's own network.
///
/// A web page can tell the model to fetch something, and the server can often reach what the internet can't: other
/// services on the machine, the home network, the tailnet, or a cloud VM's metadata endpoint with its credentials.
/// Hosts are checked by every address they resolve to. A name that resolves to a public address when checked and a
/// private one when fetched (DNS rebinding) isn't caught; this stops the plain cases.
enum PublicAddress {
    static func isPublic(host rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &results) == 0, let first = results else { return false }
        defer { freeaddrinfo(first) }

        var sawAddress = false
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            guard let address = info.pointee.ai_addr else { continue }
            switch Int32(info.pointee.ai_family) {
            case AF_INET:
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin_addr) { Array($0) }
                }
                guard isPublicIPv4(bytes) else { return false }
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
                }
                guard isPublicIPv6(bytes) else { return false }
            default:
                continue
            }
            sawAddress = true
        }
        return sawAddress
    }

    static func isPublicIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let (a, b) = (bytes[0], bytes[1])
        switch a {
        case 0, 10, 127: return false                       // "this network", private, loopback
        case 100 where (64...127).contains(b): return false  // carrier-grade NAT, which Tailscale uses
        case 169 where b == 254: return false                // link-local, including cloud metadata
        case 172 where (16...31).contains(b): return false   // private
        case 192 where b == 168: return false                // private
        case 192 where b == 0 && bytes[2] == 0: return false // IETF protocol assignments
        case 198 where b == 18 || b == 19: return false      // benchmarking
        case 224...: return false                            // multicast and reserved
        default: return true
        }
    }

    static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) { return false }                  // :: and ::1
        if bytes[0] & 0xfe == 0xfc { return false }                                // unique local
        if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { return false }              // link-local
        if bytes[0] == 0xff { return false }                                       // multicast
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return isPublicIPv4(Array(bytes[12...]))                               // IPv4-mapped
        }
        if bytes[0..<12] == [0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0] {
            return isPublicIPv4(Array(bytes[12...]))                               // NAT64
        }
        return true
    }
}

/// Follows a redirect only to a public address, so a public page can't bounce `fetch_url` into the server's network.
final class PublicRedirectsOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.allows(request) ? request : nil)
    }

    static func allows(_ request: URLRequest) -> Bool {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host() else { return false }
        return PublicAddress.isPublic(host: host)
    }
}
