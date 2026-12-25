Vendored crates (`cargo vendor`). Only crates on the allowlist in
`spec/SPEC.md` section 4 may appear here.

`mozilla-roots/cacert.pem` is the list of certificate authorities Mozilla
trusts for websites, as curl publishes it at
<https://curl.se/docs/caextract.html>. It is taken whole and never edited, and
never from a machine's own store. `SHA256SUMS` holds the published checksum;
a desktop image is not built from any other file.
