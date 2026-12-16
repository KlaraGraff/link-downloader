package torrent

import (
	"os"
	"testing"

	"pandl/internal/testiso"
)

func TestMain(m *testing.M) {
	os.Exit(testiso.RunMain(m))
}
