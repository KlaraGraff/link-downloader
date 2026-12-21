package testiso

import (
	"fmt"
	"io"
	"log"
	"os"

	alog "github.com/anacrolix/log"
)

// Provider and queue records mix arbitrary server text, credentials and
// signed URLs. Once formatted they cannot be reliably split into fields.
// Report only the byte count of each complete record, never its contents.
type diagnosticWriter struct{ dst io.Writer }

func (w diagnosticWriter) Write(record []byte) (int, error) {
	if _, err := fmt.Fprintf(w.dst, "diagnostic: redacted %d bytes\n", len(record)); err != nil {
		return 0, err
	}
	return len(record), nil
}

// DiagnosticLogs installs process-wide redaction before starting any
// providers. Commands keep it through exit. Serial tests restore it after
// closing their clients. Shipped engines never install these handlers.
func DiagnosticLogs() func() {
	old, handlers := log.Writer(), alog.Default.Handlers
	w := diagnosticWriter{os.Stderr}
	log.SetOutput(w)
	// The torrent library captures stderr independently of the standard logger.
	alog.Default.Handlers = []alog.Handler{alog.StreamHandler{W: w, Fmt: alog.DefaultHandler.Fmt}}
	return func() {
		alog.Default.Handlers = handlers
		log.SetOutput(old)
	}
}
