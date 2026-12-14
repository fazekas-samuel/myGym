import Foundation

/// A push as gzip (RFC 1952), for myGym's sync gateway (api/fork/sync-gateway.js in the myGym repo), which inflates a
/// `Content-Encoding: gzip` body before upstream's server reads it. A profile's JSON packs to about a tenth.
public enum Gzip {
  /// `data` as one gzip member; nil where Foundation has no deflate (a Linux build), and the push goes plain.
  public static func compress(_ data: Data) -> Data? {
    #if canImport(Darwin)
    // Apple's `.zlib` is a raw DEFLATE stream (RFC 1951), with neither zlib's header nor its checksum.
    guard let stream = try? (data as NSData).compressed(using: .zlib) as Data else { return nil }
    return frame(deflated: stream, original: data)
    #else
    return nil
    #endif
  }

  /// A raw DEFLATE stream wrapped as a gzip member: the 10-byte header (no name, no time, unknown OS), the stream,
  /// then the CRC-32 and the length of the original, both little-endian.
  static func frame(deflated: Data, original: Data) -> Data {
    var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
    out.append(deflated)
    for word in [crc32(original), UInt32(truncatingIfNeeded: original.count)] {
      out.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) })
    }
    return out
  }

  /// CRC-32 (IEEE 802.3, the one gzip checks).
  static func crc32(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return ~c
  }

  private static let table: [UInt32] = (0..<256).map { n in
    (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
  }
}
