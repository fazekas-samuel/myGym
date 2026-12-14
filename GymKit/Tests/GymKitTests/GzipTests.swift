import Foundation
import Testing
@testable import GymKit

/// A push as gzip (RFC 1952), the way myGym's sync gateway reads it (api/fork/sync-gateway.js: zlib.gunzipSync).
@Suite struct GzipTests {
  @Test func theChecksumIsCRC32() {
    #expect(Gzip.crc32(Data()) == 0)
    #expect(Gzip.crc32(Data("123456789".utf8)) == 0xCBF4_3926)   // the standard check value
    #expect(Gzip.crc32(Data("The quick brown fox jumps over the lazy dog".utf8)) == 0x414F_A339)
  }

  @Test func aMemberIsTheHeaderTheStreamTheChecksumAndTheLength() {
    let original = Data("123456789".utf8)
    let stream = Data([0xAA, 0xBB])
    let gz = Gzip.frame(deflated: stream, original: original)
    #expect(Array(gz.prefix(10)) == [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])   // magic, deflate, no flags, no time, unknown OS
    #expect(Array(gz.dropFirst(10).prefix(2)) == [0xAA, 0xBB])
    #expect(Array(gz.suffix(8)) == [0x26, 0x39, 0xF4, 0xCB, 9, 0, 0, 0])        // CRC-32 and length, little-endian
  }

  #if canImport(Darwin)
  @Test func aDocumentComesBackWhole() throws {
    let doc = try DocumentTests.fixture("demo-state")
    let gz = try #require(Gzip.compress(doc))
    #expect(gz.count < doc.count / 4, "\(doc.count) → \(gz.count) bytes")
    #expect(gunzipped(gz) == doc)
  }
  #endif
}

/// What a server reads out of a gzipped body: nil when it is not one this app writes, or does not check out.
func gunzipped(_ gz: Data) -> Data? {
  #if canImport(Darwin)
  let b = [UInt8](gz)
  guard b.count >= 18, Array(b.prefix(4)) == [0x1F, 0x8B, 8, 0],
        let out = try? (Data(b[10..<(b.count - 8)]) as NSData).decompressed(using: .zlib) as Data else { return nil }
  let tail = b.suffix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
  guard UInt32(tail & 0xFFFF_FFFF) == Gzip.crc32(out), UInt32(tail >> 32) == UInt32(truncatingIfNeeded: out.count) else { return nil }
  return out
  #else
  return nil   // no inflater in Foundation here; nothing is gzipped on this platform either (Gzip.compress is nil)
  #endif
}
