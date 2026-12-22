package channel

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
)

// The desktop frames Symphony reads (test/fixtures/vm_session/desktop_frames.json, read by Symphony's own test too)
// are the ones SessionDesktop writes: every field the fixture has, by the same name, and no other.
func TestSessionDesktopFramesHaveTheShapeSymphonyReads(t *testing.T) {
	data, err := os.ReadFile("../../../test/fixtures/vm_session/desktop_frames.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		What    string          `json:"what"`
		Desktop json.RawMessage `json:"desktop"`
	}
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	for _, each := range cases {
		decoder := json.NewDecoder(bytes.NewReader(each.Desktop))
		decoder.DisallowUnknownFields()
		var desktop SessionDesktop
		if err := decoder.Decode(&desktop); err != nil {
			t.Fatalf("%s: %v", each.What, err)
		}
		written, _ := json.Marshal(desktop)
		var want, got map[string]any
		_ = json.Unmarshal(each.Desktop, &want)
		_ = json.Unmarshal(written, &got)
		if wantJSON, gotJSON := mustJSON(want), mustJSON(got); wantJSON != gotJSON {
			t.Fatalf("%s: the agent writes %s, Symphony reads %s", each.What, gotJSON, wantJSON)
		}
	}
}

func mustJSON(value map[string]any) string {
	data, _ := json.Marshal(value)
	return string(data)
}
