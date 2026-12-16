# Swift Certificates in Orifold

The two build systems use the library sources from [Swift Certificates 1.19.2](https://github.com/apple/swift-certificates/tree/eaa10d47d19919979dd8df22ff4fd6349b1108d4)
at `eaa10d47d19919979dd8df22ff4fd6349b1108d4`. Swift Crypto and Swift ASN.1 still resolve through the app's lockfiles. The library and its notices are under the Apache 2.0 license.

Orifold needs X.509 parsing, including the ability to read old certificates. The upstream library also offered RSA/SHA-1 signing and verification. This copy rejects those operations in Swift and via Security.framework. It reports a distinct unsupported result for a CMS signer declaring SHA-1. Other uses of identifiers, including subject key identifiers, are unchanged. See Orifold CodeQL findings [2](https://github.com/udhawan97/Orifold/security/code-scanning/2) and [3](https://github.com/udhawan97/Orifold/security/code-scanning/3).

## Review or update

Compare with an independent checkout of the exact revision from Apple. Run the following from the Orifold root with `UPSTREAM` pointing to that checkout. The last diff intentionally reports the local changes.

```sh
revision=eaa10d47d19919979dd8df22ff4fd6349b1108d4
reference=$(mktemp -d)
git -C "$UPSTREAM" archive "$revision" Package.swift Sources LICENSE.txt NOTICE.txt 'Tests/X509Tests/CSR Vectors/cryptography' | tar -xf - -C "$reference"
for file in rsa_sha1.der rsa_sha256.der LICENSE.APACHE
do
  cmp "$reference/Tests/X509Tests/CSR Vectors/cryptography/$file" "Packages/swift-certificates/Tests/$file" || exit 1
done
diff -ru -x 'CMakeLists.txt' -x 'Docs.docc' "$reference/Sources" Packages/swift-certificates/Sources
```

Only Swift library sources are included. The manifest omits upstream test targets and cross-repository CI setup. License and notice files have trailing whitespace removed. The two public PyCA signing requests in Tests retain their Apache license. The diagnostic string in VerificationDiagnostic.swift spells a trailing space as an escape. The remaining six modified source files carry a change notice.

Check upstream advisories and new releases manually while the dependency is local. When upstream supports the same policy, switch both manifests back together. Regenerate Xcode, verify both resolved files, run `swift test --filter 'LegacySignaturePolicyTests|SignatureValidationTests'`, run both full suites and check the actual CodeQL analysis before merging.
