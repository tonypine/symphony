// Package tray is a machine's tray icon: green, amber or red, with a one-line hover ("Host up ·
// 2 runs", "Restarting VM", "Symphony unreachable") and a menu (Open status, Open logs). It runs as
// the person logged in, started at login, and reads the agent's local status page
// (status.Address), so it shows the agent's own view even when Symphony is unreachable, and says so
// when the agent itself does not answer. The icon itself is Windows only (tray_windows.go, the
// fyne.io/systray library, pure Go there); what it shows is decided here, on every platform.
package tray

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/status"
)

// StatusURL is the agent's status page.
const StatusURL = "http://" + status.Address + "/"

// PollInterval is how often the icon reads the agent's status.
const PollInterval = 5 * time.Second

// Read is the agent's status from its page at base (StatusURL).
func Read(ctx context.Context, client *http.Client, base string) (status.Snapshot, error) {
	var snapshot status.Snapshot
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"status.json", nil)
	if err != nil {
		return snapshot, err
	}
	response, err := client.Do(request)
	if err != nil {
		return snapshot, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return snapshot, fmt.Errorf("the agent's status page answered %d", response.StatusCode)
	}
	err = json.NewDecoder(response.Body).Decode(&snapshot)
	return snapshot, err
}

// View is the icon's colour and hover for what Read answered: the agent's summary, or red when the
// agent does not answer.
func View(snapshot status.Snapshot, err error) (status.Light, string) {
	if err != nil {
		return status.Red, "Symphony agent not running"
	}
	return status.Summary(snapshot)
}

// Icon is the tray icon of light: a filled circle, as a Windows icon (.ico holding one PNG).
func Icon(light status.Light) []byte {
	fill := map[status.Light]color.RGBA{
		status.Green: {0x1a, 0x7f, 0x37, 0xff},
		status.Amber: {0xd4, 0x8a, 0x00, 0xff},
		status.Red:   {0xcf, 0x22, 0x2e, 0xff},
	}[light]
	const size = 32
	picture := image.NewRGBA(image.Rect(0, 0, size, size))
	for y := 0; y < size; y++ {
		for x := 0; x < size; x++ {
			dx, dy := float64(x)-15.5, float64(y)-15.5
			if dx*dx+dy*dy <= 13*13 {
				picture.Set(x, y, fill)
			}
		}
	}
	var encoded bytes.Buffer
	_ = png.Encode(&encoded, picture)

	var icon bytes.Buffer
	// ICONDIR: reserved, type 1 (icon), one image; then its ICONDIRENTRY, the PNG right after.
	_ = binary.Write(&icon, binary.LittleEndian, []uint16{0, 1, 1})
	icon.Write([]byte{size, size, 0, 0})
	_ = binary.Write(&icon, binary.LittleEndian, []uint16{1, 32})
	_ = binary.Write(&icon, binary.LittleEndian, []uint32{uint32(encoded.Len()), 6 + 16})
	icon.Write(encoded.Bytes())
	return icon.Bytes()
}
