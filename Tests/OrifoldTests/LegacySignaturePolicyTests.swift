import Security
import X509
import XCTest
@testable import Orifold

final class LegacySignaturePolicyTests: XCTestCase {
    // Both historical PyCA requests have correct signatures. This tests the verifier
    // against a genuine legacy signature without creating one in the app or the suite.
    func testCertificateRequestsParseButOnlyStrongSignatureVerifies() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Packages/swift-certificates/Tests")
        for name in ["rsa_sha1", "rsa_sha256"] {
            let data = try Data(contentsOf: fixtures.appendingPathComponent("\(name).der"))
            let request = try CertificateSigningRequest(derEncoded: Array(data))
            let strong = name == "rsa_sha256"
            XCTAssertEqual(request.signatureAlgorithm, strong ? .sha256WithRSAEncryption : .sha1WithRSAEncryption)
            XCTAssertEqual(request.publicKey.isValidSignature(request.signature, for: request), strong)
        }
    }

    func testEphemeralRSAKeyRefusesLegacySignature() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false]
        ]
        let ephemeral = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let key = try Certificate.PrivateKey(ephemeral)
        XCTAssertFalse(key.supportedSignatureAlgorithms.contains(.sha1WithRSAEncryption))
        let message = Data("Orifold signature policy".utf8)
        XCTAssertThrowsError(try key.sign(bytes: message, signatureAlgorithm: .sha1WithRSAEncryption))
        XCTAssertNoThrow(try key.sign(bytes: message, signatureAlgorithm: .sha256WithRSAEncryption))
    }
}
