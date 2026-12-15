# P10: Extract `Run(...)` entrypoint in `pan/cmd/pan-engine/main.go`

## Proposed PR Title
`refactor(pan-engine): extract Run(dataDir, downloadDir, appVersion, stdin, stdout) from main`

## Description
`pan/cmd/pan-engine/main.go` currently parses CLI flags and reads/writes `os.Stdin` / `os.Stdout` inline inside `main()`, calling `os.Exit(2)` on fatal startup errors. Downstream embedders (such as in-process `gomobile` bindings or Go unit tests) must resort to brittle text replacement on `main.go` to supply in-memory `io.Reader`/`io.Writer` pipes.

This patch extracts the core loop into `Run(dataDir, downloadDir, appVersion string, stdin io.Reader, stdout io.Writer) error`:
- `main()` remains a thin wrapper parsing flags, configuring `log`, calling `Run(...)`, and exiting with status `2` on error.
- Fatal errors still emit the exact same `{"event":"fatal","data":...}` JSON line before returning a non-nil error.
- CLI flags, exit codes, and JSON-Lines protocol behavior are 100% unchanged.
