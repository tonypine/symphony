package apply

import "errors"

// attributePrefix is of no use on Windows, which runs no environment.
const attributePrefix = "user."

var errNoFileStorage = errors.New("Windows holds no file storage")

func readFileAttributes(string) (map[string]string, error) { return nil, errNoFileStorage }

func setFileAttribute(string, string, string) error { return errNoFileStorage }

func setOwner(string, int, int) error { return errNoFileStorage }

func syncDisks() {}
