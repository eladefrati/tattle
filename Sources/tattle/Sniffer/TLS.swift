import Foundation

enum TLS {
    enum HelloResult {
        case needMore
        case notClientHello
        case hello(sni: String?)
    }

    // Parses a handshake-message stream (no record layer) that should start with a
    // ClientHello and returns its server_name extension, if any. The stream may stop short
    // of the hello's end: a hello can outgrow one segment or one Initial, and the capture
    // cuts a segment at its snap length. The name is returned as soon as its extension is
    // in hand, and "no name" only once nothing still to come could hold one, so a prefix
    // never says anything the whole hello would not.
    static func clientHello(_ data: [UInt8]) -> HelloResult {
        guard data.count >= 4 else { return .needMore }
        guard data[0] == 1 else { return .notClientHello }
        let length = Int(data[1]) << 16 | Int(data[2]) << 8 | Int(data[3])
        // Where the hello ends by its own header; the reader ends there or where the bytes do.
        let helloEnd = 4 + length
        // What running out of bytes means: a malformed hello when it is all here, else wait.
        let short: HelloResult = data.count >= helloEnd ? .hello(sni: nil) : .needMore
        var r = ByteReader(data, from: 4, to: helloEnd)
        do {
            try r.skip(2 + 32)  // legacy version, random
            try r.skip(Int(try r.u8()))  // session id
            try r.skip(Int(try r.u16()))  // cipher suites
            try r.skip(Int(try r.u8()))  // compression methods
            guard r.remaining >= 2 else { return short }
            let extensionsLength = Int(try r.u16())
            let extensionsEnd = min(helloEnd, r.pos + extensionsLength)
            r.end = min(r.end, extensionsEnd)
            while r.remaining >= 4 {
                let type = try r.u16()
                let length = Int(try r.u16())
                if type == 0 {
                    let end = min(extensionsEnd, r.pos + length)
                    guard end <= data.count else { return .needMore }
                    // The whole extension is here: what it says, the rest cannot change.
                    var e = ByteReader(data, from: r.pos, to: end)
                    do {
                        try e.skip(2)  // list length
                        let nameType = try e.u8()
                        let name = try e.take(Int(try e.u16()))
                        guard nameType == 0 else { return .hello(sni: nil) }
                        return .hello(sni: HostName(name)?.text)
                    } catch {
                        return .hello(sni: nil)
                    }
                }
                try r.skip(length)
            }
            // Fewer than four bytes left of the extensions block, or of what has come of it.
            return r.end == extensionsEnd ? .hello(sni: nil) : .needMore
        } catch {
            return short
        }
    }

    // Strips the TLS record layer from a TCP byte stream and hands the concatenated
    // handshake fragments to clientHello. A partial trailing record is included; clientHello
    // decides whether more bytes are needed.
    static func clientHelloFromRecords(_ stream: [UInt8]) -> HelloResult {
        guard !stream.isEmpty else { return .needMore }
        guard stream[0] == 0x16 else { return .notClientHello }
        var r = ByteReader(stream)
        var handshake: [UInt8] = []
        do {
            while r.remaining >= 5 {
                let type = try r.u8()
                guard type == 0x16 else { break }
                try r.skip(2)
                let length = Int(try r.u16())
                let fragment = try r.take(min(length, r.remaining))
                handshake.append(contentsOf: fragment)
            }
        } catch {
            return .needMore
        }
        return clientHello(handshake)
    }
}

enum HTTP {
    /// A plaintext HTTP/1.x request, and the name its Host header gives the destination:
    /// nil when there is no Host header or its value is not a host name.
    struct Request {
        let host: String?
        /// Whether the request carried a Host header, whatever its value.
        let hasHostHeader: Bool
    }

    enum RequestResult {
        /// A request whose Host line, or the end of its headers, has not come.
        case needMore
        case notRequest
        case request(Request)
    }

    /// The most bytes of a request read for its Host header.
    static let headLimit = 2048

    /// Reads the start of a TCP stream, which may stop short of the request's headers' end:
    /// a request can outgrow one segment. A line counts once its line end is in hand, so a
    /// prefix that holds the method says nothing the whole request would not, short of
    /// `headLimit`: a request with no Host line in that many bytes is read as having none.
    /// A stream that stops inside the method is not read as a request.
    static func request(_ stream: ArraySlice<UInt8>) -> RequestResult {
        let text = String(decoding: stream.prefix(headLimit), as: UTF8.self)
        let methods = ["GET ", "POST ", "HEAD ", "PUT ", "DELETE ", "OPTIONS ", "CONNECT ", "PATCH "]
        guard methods.contains(where: { text.hasPrefix($0) }) else { return .notRequest }
        // What follows the last line end is a line still to be completed, or nothing.
        for line in text.split(separator: "\r\n", omittingEmptySubsequences: false).dropLast().dropFirst() {
            if line.isEmpty { return .request(Request(host: nil, hasHostHeader: false)) }
            if line.lowercased().hasPrefix("host:") {
                let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                return .request(Request(host: HostName(value.utf8, allowingPort: true)?.text, hasHostHeader: true))
            }
        }
        return stream.count < headLimit ? .needMore : .request(Request(host: nil, hasHostHeader: false))
    }
}
