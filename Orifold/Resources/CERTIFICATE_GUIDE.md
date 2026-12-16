# Getting a Digital ID for Signing PDFs

Orifold signs with SHA-256. Older PDFs with SHA-1 signatures still open.
If the inspector says **SHA-1 unsupported**, Orifold cannot verify the signature
or confirm the identity. Ask the signer for a new copy signed with SHA-256.
Keep the original for your records.

Orifold is free and open source, and **signing costs you nothing**. This guide is only for people
who want their signature to show a **trusted, verified identity automatically** in Adobe Acrobat and
Reader. That requires a certificate issued by a trusted Certificate Authority (CA) — a paid,
third-party product. You buy it directly from the provider; Orifold never charges for signing.

---

## Which option is right for you?

| You want to… | Use | Cost | What recipients see |
|---|---|---|---|
| Sign for yourself, a team, or testing | **Self-signed** (generate in Orifold) | Free | "Valid, but identity not verified" until they trust it once |
| Use an ID already on your Mac | **Keychain Digital ID** | Free | Depends on that ID's issuer |
| Have Adobe trust your identity automatically | **CA-issued (AATL) Digital ID** | ~US $180–600 / yr | "Signed and valid — identity verified" ✅ |

**AATL** = the *Adobe Approved Trust List*. A certificate from an AATL provider is what makes
Acrobat/Reader trust your signature out of the box, with no manual step for the recipient. In the
EU, a **qualified certificate (eIDAS QES)** from a national Trust List provider gives the highest
legal standing.

---

## Free & self-signed (no purchase)

1. In Orifold's **Signatures** panel, choose **Digital Signature → Generate self-signed ID**.
2. Enter your name/email and a password to protect the key. Orifold stores it in your macOS Keychain.
3. Sign as normal. The signature is cryptographically valid and tamper-evident.
4. To make it show as *trusted* on another machine, the recipient adds your certificate to their
   trusted identities once (Acrobat → *Manage Trusted Certificates*). This is the free way to get a
   green check without paying a CA.

> A free self-signed ID is genuinely secure — it proves the document wasn't altered after signing.
> It just can't prove *who you are* to a stranger, because no independent authority vouches for it.

---

## Getting a CA-issued (AATL) Digital ID — step by step

1. **Pick a provider** (see list below) and choose a **Document Signing** / **Individual** or
   **Organization** certificate. "Document Signing" is the product you want — not an SSL/TLS or
   code-signing certificate.
2. **Complete identity validation.** The CA verifies who you are (ID documents for an individual, or
   business records for an organization). This can take from a few hours to a few days.
3. **Receive your Digital ID.** Providers deliver it either as a downloadable **`.p12` / `.pfx`
   file** (with a password) or on a **hardware USB token** (common for EU qualified certificates).
   - If it's a **`.p12`/`.pfx` file**: you can import it straight into Orifold.
   - If it's a **hardware token**: install the vendor's driver, then add the ID to your macOS
     Keychain; Orifold will list it under **Choose Keychain Digital ID**.
4. **Import into Orifold:** Signatures panel → **Digital Signature → Import .p12 Digital ID**, choose
   the file, enter its password.
5. **Sign & Export.** Place your signature appearance on the page, then **Sign & Export…**. Orifold
   embeds a PAdES B-B signature. If timestamping is enabled, current builds request a candidate
   token but do not embed or mark it until full CMS/PKI trust validation is available; export
   warns and continues as PAdES B-B.
6. **Verify:** open the exported PDF in Adobe Reader — the signature panel should show
   *"Signed and all signatures are valid"* with your verified identity.

---

## Trusted providers (Document Signing / AATL)

Pricing and product names change — check each provider's current "Document Signing" page.

- **SSL.com — Document Signing** — often the most affordable AATL option.
  https://www.ssl.com/certificates/document-signing/
- **Certum (Asseco) — Electronic Signature / Document Signing** — popular, low-cost, EU-based.
  https://www.certum.eu/en/data-security/electronic-signature/
- **GlobalSign — Digital Signatures / AATL** —
  https://www.globalsign.com/en/digital-signatures
- **Sectigo — Document Signing** —
  https://www.sectigo.com/ssl-certificates-tls/document-signing
- **DigiCert — Document Signing** —
  https://www.digicert.com/document-signing/
- **Entrust — Document Signing Certificates** —
  https://www.entrust.com/digital-security/certificate-solutions/products/digital-signing

**Reference — how Adobe trust works (AATL):**
https://helpx.adobe.com/acrobat/kb/approved-trust-list2.html

**EU / eIDAS qualified providers (national Trusted Lists browser):**
https://eidas.ec.europa.eu/efda/tl-browser/

---

## FAQ

**Do I have to pay to sign?** No. Signing in Orifold is always free. You only pay if you choose a
CA-issued certificate for automatic third-party trust.

**Is a self-signed signature "real"?** Yes — it's a real cryptographic PAdES signature and is
tamper-evident. It simply isn't backed by an independent identity check.

**Is a free email (S/MIME) certificate enough?** Some CAs offer free personal S/MIME certificates.
They can technically sign a PDF, but they are usually **not** on Adobe's AATL, so Acrobat will still
show "identity not verified" — similar to self-signed. For automatic trust you need a Document
Signing / AATL certificate.

**Does requesting a timestamp candidate cost anything?** No. Orifold can ask free public RFC-3161
timestamp authorities by sending only a SHA-256 hash of the signature. Current builds do not embed
the returned candidate because full CMS/PKI trust validation is not yet available, so the export
warns and remains PAdES B-B without a timestamp.

**Is my private key safe?** Yes. Keys stay in your macOS Keychain and signing happens locally on
your Mac. Nothing is uploaded except the optional timestamp request (which contains only a hash, not
your document).
