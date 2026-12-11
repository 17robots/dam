# Security Policy

## Reporting a Vulnerability

Please do not open a public issue for a security vulnerability. Report it privately
through GitHub Security Advisories (`https://github.com/17robots/dam/security/advisories/new`)
with the affected version (`dam version`), how to reproduce it, and its impact.

## Release Integrity

- Releases from v0.32.2 on carry `SHA256SUMS.txt.minisig`, a minisign (Ed25519)
  signature of `SHA256SUMS.txt` made in CI with the 17robots release key `13081604649E754A`
  (public key `RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix`). `dam self-update` and `scripts/install.sh` refuse such a
  release when its signature is missing, does not verify, names another release, or comes
  from a key they do not trust.
- Each archive and `SHA256SUMS.txt` has a GitHub build provenance attestation (Sigstore),
  made by kit's reusable release workflow:
  `gh attestation verify FILE -R 17robots/dam --signer-workflow 17robots/kit/.github/workflows/release.yml`.
- `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` disables the signature check; use it only in an
  emergency and only for a release you have verified another way.
- Report a suspected compromise of the release key like any vulnerability; the key is then
  rotated as kit's README ("Release signing") describes.
