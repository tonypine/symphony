package tray

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"image/png"
	"net/http/httptest"
	"runtime"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/status"
)

func TestTheIconShowsTheAgentsSummaryOrThatItIsDown(t *testing.T) {
	board := status.NewBoard("0.3.0")
	board.Reported(nil, &status.HostVM{SlotsUsed: 2})
	board.SawVM(status.VM{Exists: true, State: "Running"})
	server := httptest.NewServer(board.Handler())
	defer server.Close()
	client := server.Client()

	if light, line := View(Read(context.Background(), client, server.URL+"/")); light != status.Green || line != "Host up · 2 runs" {
		t.Fatalf("view = %s %q", light, line)
	}
	if light, line := View(Read(context.Background(), client, server.URL+"/missing/")); light != status.Red || line != "Symphony agent not running" {
		t.Fatalf("view = %s %q", light, line)
	}
	if _, err := Read(context.Background(), client, "http://127.0.0.1:1/"); err == nil {
		t.Fatal("no agent is an error")
	}
	if _, err := Read(context.Background(), client, "::not a url"); err == nil {
		t.Fatal("a bad address is an error")
	}
	if light, line := View(status.Snapshot{}, errors.New("refused")); light != status.Red || line != "Symphony agent not running" {
		t.Fatalf("view = %s %q", light, line)
	}
	if StatusURL != "http://127.0.0.1:47100/" {
		t.Fatalf("status URL = %s", StatusURL)
	}
}

func TestIconsAreWindowsIconsOfTheirColour(t *testing.T) {
	for light, want := range map[status.Light][3]uint8{status.Green: {0x1a, 0x7f, 0x37}, status.Amber: {0xd4, 0x8a, 0x00}, status.Red: {0xcf, 0x22, 0x2e}} {
		icon := Icon(light)
		var header [3]uint16
		_ = binary.Read(bytes.NewReader(icon), binary.LittleEndian, &header)
		if header != [3]uint16{0, 1, 1} || icon[6] != 32 {
			t.Fatalf("%s header = %v", light, icon[:8])
		}
		picture, err := png.Decode(bytes.NewReader(icon[22:]))
		if err != nil {
			t.Fatal(err)
		}
		r, g, b, _ := picture.At(16, 16).RGBA()
		if [3]uint8{uint8(r >> 8), uint8(g >> 8), uint8(b >> 8)} != want {
			t.Fatalf("%s centre = %d %d %d", light, r>>8, g>>8, b>>8)
		}
		if _, _, _, a := picture.At(0, 0).RGBA(); a != 0 {
			t.Fatalf("%s corner is not clear", light)
		}
	}
}

func TestTheIconIsWindowsOnly(t *testing.T) {
	if runtime.GOOS != "windows" && Run("agent.log") == nil {
		t.Fatal("no tray outside Windows")
	}
}
