import Foundation
import Security

/// Offline framing checks. OpenVPN retains responsibility for unlocking keys,
/// validating key pairs and evaluating the TLS trust chain.
enum ProfileMaterialFormat {
    private static let certificateLabels: Set<String> = ["CERTIFICATE", "X509 CERTIFICATE"]
    private static let authorityLabels = certificateLabels.union(["TRUSTED CERTIFICATE"])
    private static let privateKeyLabels: Set<String> = [
        "PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "DSA PRIVATE KEY", "DH PRIVATE KEY"
    ]

    static func validCertificates(_ body: String, client: Bool) -> Bool {
        let blocks = pemBlocks(body, labels: client ? certificateLabels : authorityLabels)
        return !blocks.isEmpty && blocks.allSatisfy { block in
            guard let block, let bytes = decode(block.lines),
                  let envelope = ASN1(bytes).envelope(0x30, allowTrailing: block.label == "TRUSTED CERTIFICATE") else {
                return false
            }
            if envelope.end < bytes.count, ASN1(bytes.dropFirst(envelope.end)).envelope(0x30) == nil { return false }
            let certificateBytes = bytes.prefix(envelope.end)
            return SecCertificateCreateWithData(nil, certificateBytes as CFData) != nil
        }
    }

    static func validPrivateKey(_ body: String) -> Bool {
        guard let block = pemBlocks(body, labels: privateKeyLabels).first ?? nil else { return false }
        if block.lines.first == "Proc-Type: 4,ENCRYPTED" {
            guard ["RSA PRIVATE KEY", "EC PRIVATE KEY", "DSA PRIVATE KEY", "DH PRIVATE KEY"].contains(block.label),
                  block.lines.dropFirst().first?.hasPrefix("DEK-Info: ") == true else { return false }
            return decode(Array(block.lines.dropFirst(2))).map { !$0.isEmpty } == true
        }
        guard let bytes = decode(block.lines) else { return false }
        let reader = ASN1(bytes)
        guard let root = reader.envelope(0x30), let fields = reader.children(root, limit: 16) else { return false }
        switch block.label {
        case "PRIVATE KEY":
            return fields.count >= 3 && reader.integer(fields[0], isOneOf: [0, 1]) &&
                reader.algorithm(fields[1]) && fields[2].tag == 4 && !fields[2].content.isEmpty
        case "ENCRYPTED PRIVATE KEY":
            return fields.count == 2 && reader.algorithm(fields[0]) && fields[1].tag == 4 && !fields[1].content.isEmpty
        case "RSA PRIVATE KEY":
            return fields.count >= 9 && reader.integer(fields[0], isOneOf: [0, 1]) &&
                fields[1...8].allSatisfy { $0.tag == 2 && !$0.content.isEmpty }
        case "EC PRIVATE KEY":
            return fields.count >= 2 && reader.integer(fields[0], isOneOf: [1]) &&
                fields[1].tag == 4 && !fields[1].content.isEmpty
        default:
            return fields.count >= 2 && fields.allSatisfy { $0.tag == 2 && !$0.content.isEmpty }
        }
    }

    static func validStaticKey(_ body: String, minimumBytes: Int) -> Bool {
        let label = "OpenVPN Static key V1"
        guard let block = pemBlocks(body, labels: [label]).first ?? nil else { return false }
        let digits = block.lines.joined().utf8.filter { $0 != 32 && $0 != 9 }
        return (minimumBytes * 2 ... 512).contains(digits.count) && digits.count.isMultiple(of: 2) &&
            digits.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    static func validWrappedKey(_ body: String) -> Bool {
        let label = "OpenVPN tls-crypt-v2 client key"
        guard let block = pemBlocks(body, labels: [label]).first ?? nil, let bytes = decode(block.lines) else { return false }
        // The clear client key precedes a wrapped copy with a tag and a two-byte length.
        let wrappedLength = bytes.count - 256
        guard (290...1024).contains(wrappedLength), let low = bytes.last else { return false }
        return Int(bytes[bytes.count - 2]) * 256 + Int(low) == wrappedLength
    }

    enum PFXFormat { case invalid, valid, legacyRC2 }

    // pbeWithSHA1And40BitRC2-CBC is unavailable to the bundled engine's default provider.
    private static let rc2PBE: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 12, 1, 6]
    private static let safeBagOID: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 12, 10, 1]

    static func inspectPFX(_ data: Data) -> PFXFormat {
        let reader = ASN1(data)
        guard let root = reader.envelope(0x30), let fields = reader.children(root, limit: 3),
              (2...3).contains(fields.count), reader.integer(fields[0], isOneOf: [3]),
              let (oid, payload) = reader.contentInfo(fields[1]) else { return .invalid }
        let pkcs7: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 7]
        let dataOID = pkcs7 + [1]
        let encryptedDataOID = pkcs7 + [6]
        guard oid == dataOID, let safeBytes = reader.octetString(payload),
              fields.count == 2 || reader.validMac(fields[2]) else { return .invalid }
        let safe = ASN1(safeBytes)
        guard let sequence = safe.envelope(0x30), let entries = safe.children(sequence), !entries.isEmpty else { return .invalid }
        var hasSafeContents = false
        var legacyEncryption = false
        for entry in entries {
            guard let (oid, value) = safe.contentInfo(entry) else { return .invalid }
            if oid == dataOID {
                guard let bytes = safe.octetString(value) else { return .invalid }
                let bag = ASN1(bytes)
                guard let contents = bag.envelope(0x30) else { return .invalid }
                legacyEncryption = legacyEncryption || usesRC2(in: contents, reader: bag)
                hasSafeContents = true
            } else if oid == encryptedDataOID {
                guard value.tag == 0x30, !value.content.isEmpty else { return .invalid }
                if let fields = safe.children(value, limit: 3), fields.count >= 2, fields[0].tag == 2,
                   fields[1].tag == 0x30, let contents = safe.children(fields[1], limit: 3),
                   contents.count >= 2, contents[0].tag == 6,
                   safe.algorithmOID(contents[1])?.elementsEqual(rc2PBE) == true {
                    legacyEncryption = true
                }
                hasSafeContents = true
            }
        }
        guard hasSafeContents else { return .invalid }
        return legacyEncryption ? .legacyRC2 : .valid
    }

    private static func usesRC2(in contents: ASN1.Node, reader: ASN1, depth: Int = 0) -> Bool {
        guard contents.tag == 0x30, depth < 24, let bags = reader.children(contents) else { return false }
        for bag in bags {
            guard bag.tag == 0x30, let fields = reader.children(bag, limit: 3), fields.count >= 2,
                  fields[0].tag == 6, fields[1].tag == 0xa0,
                  let value = reader.children(fields[1], limit: 1)?.first else { continue }
            let oid = reader.bytes[fields[0].content]
            if oid.elementsEqual(safeBagOID + [2]), value.tag == 0x30,
               let key = reader.children(value, limit: 2), key.count == 2, key[1].tag == 4,
               reader.algorithmOID(key[0])?.elementsEqual(rc2PBE) == true { return true }
            if oid.elementsEqual(safeBagOID + [6]), usesRC2(in: value, reader: reader, depth: depth + 1) { return true }
        }
        return false
    }

    private struct PEM {
        let label: String
        var lines: [String] = []
    }
    private static func pemBlocks(_ text: String, labels: Set<String>) -> [PEM?] {
        let starts = Dictionary(uniqueKeysWithValues: labels.map { ("-----BEGIN \($0)-----", $0) })
        var current: PEM?
        var result: [PEM?] = []
        for line in ProfileSafety.lines(text) {
            var marker = line[...]
            while marker.last == " " || marker.last == "\t" { marker.removeLast() }
            let row = String(marker)
            if let label = starts[row] {
                if current != nil { result.append(nil) }
                current = PEM(label: label)
            } else if let label = current?.label {
                if row == "-----END \(label)-----" {
                    result.append(current)
                    current = nil
                } else {
                    current?.lines.append(row)
                }
            }
        }
        if current != nil { result.append(nil) }
        return result
    }

    private static func decode(_ lines: [String]) -> Data? {
        Data(base64Encoded: lines.joined().filter { !$0.isWhitespace })
    }

    private struct ASN1 {
        struct Node {
            let tag: UInt8
            let content: Range<Int>
            let end: Int
        }
        let bytes: [UInt8]
        init(_ data: Data) { bytes = Array(data) }

        func envelope(_ tag: UInt8, allowTrailing: Bool = false) -> Node? {
            guard let value = read(at: 0, limit: bytes.count), value.tag == tag,
                  allowTrailing || value.end == bytes.count else { return nil }
            return value
        }

        func children(_ node: Node, limit: Int = .max) -> [Node]? {
            var cursor = node.content.lowerBound
            var fields: [Node] = []
            while cursor < node.content.upperBound {
                guard fields.count < limit, let field = read(at: cursor, limit: node.content.upperBound) else { return nil }
                fields.append(field)
                cursor = field.end
            }
            return fields
        }

        func integer(_ node: Node, isOneOf values: [UInt8]) -> Bool {
            node.tag == 2 && node.content.count == 1 && values.contains(bytes[node.content.lowerBound])
        }

        func algorithm(_ node: Node) -> Bool {
            algorithmOID(node) != nil
        }

        func algorithmOID(_ node: Node) -> ArraySlice<UInt8>? {
            guard node.tag == 0x30, let oid = children(node, limit: 2)?.first,
                  oid.tag == 6, !oid.content.isEmpty else { return nil }
            return bytes[oid.content]
        }

        func contentInfo(_ node: Node) -> ([UInt8], Node)? {
            guard node.tag == 0x30, let fields = children(node, limit: 2), fields.count == 2,
                  fields[0].tag == 6, fields[1].tag == 0xa0,
                  let content = children(fields[1], limit: 1)?.first else { return nil }
            return (Array(bytes[fields[0].content]), content)
        }

        func octetString(_ node: Node) -> Data? {
            var result = Data()
            return appendOctets(node, to: &result, depth: 0) ? result : nil
        }

        private func appendOctets(_ node: Node, to result: inout Data, depth: Int) -> Bool {
            if node.tag == 0x04 {
                result.append(contentsOf: bytes[node.content])
                return true
            }
            guard node.tag == 0x24, depth < 24, let chunks = children(node) else { return false }
            return chunks.allSatisfy { appendOctets($0, to: &result, depth: depth + 1) }
        }

        func validMac(_ node: Node) -> Bool {
            guard node.tag == 0x30, let fields = children(node, limit: 3), (2...3).contains(fields.count),
                  fields[0].tag == 0x30, let digest = children(fields[0], limit: 2), digest.count == 2,
                  algorithm(digest[0]), digest[1].tag == 4, !digest[1].content.isEmpty,
                  fields[1].tag == 4 else { return false }
            return fields.count == 2 || (fields[2].tag == 2 && !fields[2].content.isEmpty)
        }

        private func read(at start: Int, limit: Int, depth: Int = 0) -> Node? {
            guard start + 2 <= limit, depth < 24 else { return nil }
            let tag = bytes[start]
            guard tag != 0, tag & 0x1f != 0x1f else { return nil }
            let encoded = Int(bytes[start + 1])
            var cursor = start + 2
            if encoded == 0x80 {
                guard tag & 0x20 != 0 else { return nil }
                let bodyStart = cursor
                while cursor + 2 <= limit {
                    if bytes[cursor] == 0 && bytes[cursor + 1] == 0 {
                        return .init(tag: tag, content: bodyStart..<cursor, end: cursor + 2)
                    }
                    guard let child = read(at: cursor, limit: limit, depth: depth + 1) else { return nil }
                    cursor = child.end
                }
                return nil
            }
            var size = encoded
            if encoded > 0x80 {
                let count = encoded & 0x7f
                guard count <= 4, cursor + count <= limit else { return nil }
                size = bytes[cursor..<(cursor + count)].reduce(0) { ($0 << 8) | Int($1) }
                cursor += count
            }
            guard size <= limit - cursor else { return nil }
            return .init(tag: tag, content: cursor..<(cursor + size), end: cursor + size)
        }
    }
}
