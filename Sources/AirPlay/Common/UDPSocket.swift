import Foundation

/// A UDP socket: you drop a packet in, with no guarantee that it arrives.
/// That's on purpose: for live sound, a late packet is useless.
final class UDPSocket {
    let port: UInt16
    private let descriptor: Int32
    private var listener: DispatchSourceRead?

    /// Port 0: the system picks a free one.
    init(port request: UInt16 = 0) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = request.bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let code = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 ? getsockname(descriptor, $0, &size) : -1
            }
        }
        guard code == 0 else {
            let error = errno
            Darwin.close(descriptor)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
    }

    @discardableResult
    func send(_ packet: [UInt8], to ip: String, port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &address.sin_addr)
        let sent = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(descriptor, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return sent == packet.count
    }

    /// Calls `handler` with each packet and the address and port it came from.
    func listen(on queue: DispatchQueue, handler: @escaping @Sendable ([UInt8], String, UInt16) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [descriptor] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                var origin = sockaddr_in()
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &origin) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(descriptor, &buffer, buffer.count, 0, $0, &size)
                    }
                }
                guard count > 0 else { return }
                handler(Array(buffer[0..<count]), String(cString: inet_ntoa(origin.sin_addr)), UInt16(bigEndian: origin.sin_port))
            }
        }
        source.setCancelHandler { [descriptor] in Darwin.close(descriptor) }
        source.resume()
        listener = source
    }

    /// Closes the socket. If there is a listener, it closes the descriptor.
    func close() {
        if let listener { listener.cancel() } else { Darwin.close(descriptor) }
        listener = nil
    }
}
