# P02: Handle `runtime.GOOS == "ios"` in pan Telegram and BitTorrent providers

## Proposed PR Title
`pan: add iOS case to Telegram device info and mobile torrent connection cap`

## Description
`pan/internal/provider/telegram/telegram.go` already switches on `runtime.GOOS` for `android`, `darwin`, and `linux`, and `pan/internal/provider/torrent/torrent.go` already caps `EstablishedConnsPerTorrent` on `android` to protect mobile file-descriptor and memory limits.

This 3-line patch extends both checks to `runtime.GOOS == "ios"`:
- Reports `("iPhone", "iOS")` in `telegram.go`'s `device()` switch.
- Keeps the mobile connection cap when `runtime.GOOS == "ios"` in `torrent.go`.

Zero external dependencies, zero maintenance overhead, and no behavior change on Windows, Linux, macOS, or Android.
