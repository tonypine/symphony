package installui

import (
	"errors"
	"testing"
)

func TestACodeIsReadInAnyCaseWithOrWithoutItsDash(t *testing.T) {
	for _, text := range []string{"B9QT-AK8C", "b9qt-ak8c", " b9qtak8c ", "B9QT AK8C", "b9-qt-ak-8c"} {
		if code, err := ParseCode(text); err != nil || code != "B9QT-AK8C" {
			t.Fatalf("%q: %q, %v", text, code, err)
		}
	}
}

func TestACodeSymphonyNeverMintsIsRefusedBeforeItIsSent(t *testing.T) {
	// Too short, too long, a look-alike Symphony leaves out (0, O, 1, I, L), punctuation.
	for _, text := range []string{"", "B9QT-AK8", "B9QT-AK8CX", "B9QT-AK80", "O9QT-AK8C", "B9QT-1K8C", "B9QT-IK8C", "L9QT-AK8C", "B9QT_AK8C", "B9QT-AK8C!"} {
		if _, err := ParseCode(text); !errors.Is(err, ErrBadCode) {
			t.Fatalf("%q: %v", text, err)
		}
	}
}
