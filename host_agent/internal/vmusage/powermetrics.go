package vmusage

import (
	"bufio"
	"bytes"
	"encoding/xml"
	"errors"
	"io"
	"strconv"
)

// powermetricsArguments have macOS's powermetrics print what each process used, grouped by the launchd job that started it (its
// coalition), each processInterval until it is stopped, as property lists with a NUL between them, a line at a time: one kept back would come with the next
// sample. It takes root.
var powermetricsArguments = []string{"--samplers", "tasks", "--show-process-coalition", "--format", "plist", "--buffer-size", "1", "--sample-rate", strconv.Itoa(int(processInterval.Milliseconds()))}

// maxPowermetricsSample is the most of one sample that is read.
const maxPowermetricsSample = 32 << 20

// coalition is a launchd job in a sample: cores is what all its processes used, those that ended meanwhile among them, and
// byPID what each that still runs did.
type coalition struct {
	name  string
	cores float64
	byPID map[int]float64
}

// readPowermetrics calls taken with the coalitions of each sample powermetrics prints, and unread with why one did not read.
func readPowermetrics(from io.Reader, taken func([]coalition), unread func(error)) error {
	scanner := bufio.NewScanner(from)
	scanner.Buffer(make([]byte, 1<<20), maxPowermetricsSample)
	scanner.Split(func(data []byte, atEnd bool) (int, []byte, error) {
		// The NUL comes before each sample but the first, so one is whole at the end of its property list.
		const end = "</plist>"
		if at := bytes.Index(data, []byte(end)); at >= 0 {
			return at + len(end), bytes.TrimLeft(data[:at+len(end)], "\x00\r\n "), nil
		}
		return 0, nil, nil
	})
	for scanner.Scan() {
		// One that does not read (a program may name itself anything) is left out, and top's figures stand for it.
		if coalitions, err := parseCoalitions(scanner.Bytes()); err == nil {
			taken(coalitions)
		} else {
			unread(err)
		}
	}
	return scanner.Err()
}

func parseCoalitions(plist []byte) ([]coalition, error) {
	read, err := parsePropertyList(plist)
	if err != nil {
		return nil, err
	}
	sample, _ := read.(map[string]any)
	elapsed, _ := sample["elapsed_ns"].(float64)
	listed, _ := sample["coalitions"].([]any)
	if elapsed <= 0 || len(listed) == 0 {
		return nil, errors.New("powermetrics said no coalition")
	}
	var coalitions []coalition
	for _, one := range listed {
		said, _ := one.(map[string]any)
		name, _ := said["name"].(string)
		used, _ := said["cputime_ns"].(float64)
		made := coalition{name: name, cores: used / elapsed, byPID: map[int]float64{}}
		tasks, _ := said["tasks"].([]any)
		for _, task := range tasks {
			said, _ := task.(map[string]any)
			pid, hasPID := said["pid"].(float64)
			used, _ := said["cputime_ns"].(float64)
			// The one of a negative pid stands for those that ended.
			if hasPID && pid >= 0 {
				made.byPID[int(pid)] = used / elapsed
			}
		}
		coalitions = append(coalitions, made)
	}
	return coalitions, nil
}

// parsePropertyList is a property list's value: a map, a list, a string, a number or a bool; a date or data is its text.
func parsePropertyList(plist []byte) (any, error) {
	decoder := xml.NewDecoder(bytes.NewReader(bytes.ToValidUTF8(plist, []byte("?"))))
	decoder.Strict = false
	for {
		token, err := decoder.Token()
		if err != nil {
			return nil, err
		}
		if element, ok := token.(xml.StartElement); ok && element.Name.Local != "plist" {
			return parsePropertyListValue(decoder, element)
		}
	}
}

func parsePropertyListValue(decoder *xml.Decoder, element xml.StartElement) (any, error) {
	switch element.Name.Local {
	case "dict", "array":
		return parsePropertyListItems(decoder, element.Name.Local == "dict")
	case "true", "false":
		return element.Name.Local == "true", decoder.Skip()
	}
	var text string
	if err := decoder.DecodeElement(&text, &element); err != nil {
		return nil, err
	}
	if element.Name.Local == "integer" || element.Name.Local == "real" {
		return strconv.ParseFloat(text, 64)
	}
	return text, nil
}

func parsePropertyListItems(decoder *xml.Decoder, isDictionary bool) (any, error) {
	items, dictionary, key := []any{}, map[string]any{}, ""
	for {
		token, err := decoder.Token()
		if err != nil {
			return nil, err
		}
		switch token := token.(type) {
		case xml.EndElement:
			if isDictionary {
				return dictionary, nil
			}
			return items, nil
		case xml.StartElement:
			value, err := parsePropertyListValue(decoder, token)
			if err != nil {
				return nil, err
			}
			switch text, isText := value.(string); {
			case !isDictionary:
				items = append(items, value)
			case token.Name.Local == "key" && isText:
				key = text
			default:
				dictionary[key] = value
			}
		}
	}
}
