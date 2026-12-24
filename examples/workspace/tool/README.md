`tool` is the install fixture: it builds one binary and declares `bin` and
`links`, so a test can install it, check both names land on PATH, break one and
see `loki verify` refuse.
