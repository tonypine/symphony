package apply

import (
	"archive/tar"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

// A site's file storage is an S3 server (VersityGW) that keeps each file as a file of its volume, and what S3 says of it
// (its ETag, its content type, its bucket's owner) as extended attributes of that file. The agent reads and writes the
// volume through the host's own folder of it.
const (
	fileStorageService = "file-storage"
	// fileStorageBucket is the one bucket a site has.
	fileStorageBucket = "files"
	// bucketsFolder is where in the volume the server keeps the buckets, and incomingFolder where a copy comes to.
	bucketsFolder  = "buckets"
	incomingFolder = "incoming"
	// readOnlyMark is the file in the volume that has the server start refusing writes.
	readOnlyMark = "read-only"
	// fileStorageCopyMark is copyMark's file in the volume of a file storage.
	fileStorageCopyMark = "symphony-copy"
	// uploadsFolder is the server's own folder in a bucket, of the uploads that are not whole yet.
	uploadsFolder = ".sgwtmp"
	// attributeRecord begins the name of an extended attribute in an archive, as GNU tar and bsdtar write it.
	attributeRecord = "SCHILY.xattr."
	// fileStorageHealthyWithin is how long the server has to be back after a restart.
	fileStorageHealthyWithin = 2 * time.Minute
)

// serverFolders are the server's own beside the buckets.
var serverFolders = []string{".vgwlocks", uploadsFolder, "lost+found"}

// fileStorageData is the folder of the project's file storage on the host, only while its image is mounted: without it
// the same path is on the host's own disk.
func (a Applier) fileStorageData(project string) (string, error) {
	folder := a.volumeMount(project, fileStorageService)
	device, err := a.deviceMountedAt(folder)
	if err != nil {
		return "", err
	}
	if device == "" {
		return "", errors.New("its volume is not mounted")
	}
	return filepath.Join(folder, volumeFolder), nil
}

// makeBucketScript makes the bucket, owned by the server's own key, which is then in no command of the host. A server's
// new bucket is lost with the host's power until it is synced.
const makeBucketScript = `
export ADMIN_ACCESS_KEY_ID="$(cat /run/secrets/file_storage_access_key_id)"
export ADMIN_SECRET_ACCESS_KEY="$(cat /run/secrets/file_storage_secret_access_key)"
said=$(versitygw admin --endpoint-url http://127.0.0.1:7070 create-bucket --owner "$ADMIN_ACCESS_KEY_ID" --bucket ` + fileStorageBucket + ` 2>&1) \
  || case "$said" in *BucketAlreadyOwnedByYou*) ;; *) echo "$said" >&2; exit 1 ;; esac
sync`

// ensureBucket makes the bucket of the project's file storage, when it has a file storage and no bucket. Its error is
// what the server said.
func (a Applier) ensureBucket(ctx context.Context, project string) error {
	container, err := a.containerOf(ctx, project, fileStorageService)
	if err != nil || container.id == "" {
		return err
	}
	data, err := a.fileStorageData(project)
	if err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(data, bucketsFolder, fileStorageBucket)); err == nil {
		return nil
	}
	if output, err := a.Run(ctx, "", "exec", container.id, "sh", "-ec", makeBucketScript); err != nil {
		if said := strings.TrimSpace(string(output)); said != "" {
			return errors.New(said)
		}
		return err
	}
	return nil
}

// Holding its writes

// refuseFileWrites has the project's file storage refuse every write, over restarts too, and makes sure that it does.
func (a Applier) refuseFileWrites(ctx context.Context, project, container string) error {
	data, err := a.fileStorageData(project)
	if err != nil {
		return err
	}
	mark := filepath.Join(data, readOnlyMark)
	if _, err := os.Stat(mark); err != nil {
		if err := writeMark(mark); err != nil {
			return err
		}
	}
	return a.restartFileStorage(ctx, container, true)
}

// allowFileWrites has the project's file storage take writes. It is no copy from then on, which is said first: one that
// took a write is never copied over.
func (a Applier) allowFileWrites(ctx context.Context, project, container string) error {
	data, err := a.fileStorageData(project)
	if err != nil {
		return err
	}
	for _, mark := range []string{fileStorageCopyMark, readOnlyMark} {
		if err := removeIfThere(filepath.Join(data, mark)); err != nil {
			return err
		}
	}
	return a.restartFileStorage(ctx, container, false)
}

func writeMark(mark string) error {
	if err := os.WriteFile(mark, nil, 0o644); err != nil {
		return err
	}
	return syncFile(mark)
}

// restartFileStorage has the server that runs be one that refuses writes, or takes them, as its marks say: it reads them
// only as it starts.
func (a Applier) restartFileStorage(ctx context.Context, container string, readOnly bool) error {
	if refuses, err := a.refusesFileWrites(ctx, container); err != nil || refuses == readOnly {
		return err
	}
	if output, err := a.Run(ctx, "", "restart", "-t", "30", container); err != nil {
		return fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output)))
	}
	if err := a.awaitHealthy(ctx, container, fileStorageHealthyWithin); err != nil {
		return err
	}
	refuses, err := a.refusesFileWrites(ctx, container)
	switch {
	case err != nil || refuses == readOnly:
		return err
	case readOnly:
		return errors.New("it still takes writes after its restart")
	}
	return errors.New("it still refuses writes after its restart")
}

// refusesFileWrites is whether the server that runs was started read-only. Its environment, which holds its keys, is
// read in the container and not printed.
func (a Applier) refusesFileWrites(ctx context.Context, container string) (bool, error) {
	output, err := a.Run(ctx, "", "exec", container, "sh", "-ec", `if tr '\0' '\n' < /proc/1/environ | grep -qx VGW_READ_ONLY=true; then echo refuses; else echo takes; fi`)
	switch said := strings.TrimSpace(string(output)); {
	case err != nil:
		return false, fmt.Errorf("whether it takes writes could not be read: %w: %s", err, said)
	case said == "refuses", said == "takes":
		return said == "refuses", nil
	default:
		return false, fmt.Errorf("whether it takes writes could not be read: %q", said)
	}
}

func (a Applier) awaitHealthy(ctx context.Context, container string, within time.Duration) error {
	deadline := time.Now().Add(within)
	for {
		output, err := a.Run(ctx, "", "inspect", "--format", "{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}", container)
		said := strings.TrimSpace(string(output))
		if err == nil && said == "running healthy" {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("it is not healthy again within %s of its restart: %s", within, said)
		}
		if err := pause(ctx, 500*time.Millisecond); err != nil {
			return err
		}
	}
}

// What it holds

// fileCounts are what both sides of a copy of the files are compared by. The attributes say whether what S3 knows of
// each file came with it.
type fileCounts struct{ files, bytes, attributes int64 }

// countFiles counts the files of the buckets in folder, without the server's own.
func countFiles(ctx context.Context, folder string) (fileCounts, error) {
	var counts fileCounts
	err := walkFiles(ctx, folder, func(name, at string, info fs.FileInfo) error {
		if info.IsDir() && isServerFolder(name) {
			return fs.SkipDir
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		attributes, err := readFileAttributes(at)
		counts.files++
		counts.bytes += info.Size()
		counts.attributes += int64(len(attributes))
		return err
	})
	return counts, err
}

// measureFiles is how many bytes the files in folder hold, the server's own among them, as a copy carries them.
func measureFiles(ctx context.Context, folder string) (int64, error) {
	var bytes int64
	err := walkFiles(ctx, folder, func(_, _ string, info fs.FileInfo) error {
		if info.Mode().IsRegular() {
			bytes += info.Size()
		}
		return nil
	})
	return bytes, err
}

// isServerFolder is whether the folder name, relative to the buckets, is the server's own: one beside the buckets, or a
// bucket's uploads.
func isServerFolder(name string) bool {
	bucket, inBucket, nested := strings.Cut(name, "/")
	if !nested {
		return slices.Contains(serverFolders, bucket)
	}
	return inBucket == uploadsFolder
}

// holdsFiles is whether a bucket in folder holds anything of a site's, an empty folder too: S3 has those as files whose
// name ends in a slash.
func holdsFiles(ctx context.Context, folder string) (bool, error) {
	errHolds := errors.New("it holds one")
	err := walkFiles(ctx, folder, func(name, _ string, info fs.FileInfo) error {
		switch {
		case info.IsDir() && isServerFolder(name):
			return fs.SkipDir
		case strings.Contains(name, "/"):
			return errHolds
		}
		return nil
	})
	if errors.Is(err, errHolds) {
		return true, nil
	}
	return false, err
}

// walkFiles visits folder and all in it, each by its name relative to folder ("." for itself, with forward slashes) and
// its path. Its errors name no file: a file's name is a site's own data. A folder that is not there holds nothing.
func walkFiles(ctx context.Context, folder string, visit func(name, at string, info fs.FileInfo) error) error {
	err := filepath.WalkDir(folder, func(at string, entry fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			if at == folder && errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		name, err := filepath.Rel(folder, at)
		if err != nil {
			return err
		}
		return visit(filepath.ToSlash(name), at, info)
	})
	return getErrorWithoutName(err)
}

// getErrorWithoutName is err as the system said it, without the path it is of.
func getErrorWithoutName(err error) error {
	var ofPath *fs.PathError
	if errors.As(err, &ofPath) {
		return fmt.Errorf("%s: %w", ofPath.Op, ofPath.Err)
	}
	var ofLink *os.LinkError
	if errors.As(err, &ofLink) {
		return fmt.Errorf("%s: %w", ofLink.Op, ofLink.Err)
	}
	return err
}

// Its archive

// archiveFiles writes folder and all in it to out as a tar with the extended attributes of each. The agent writes it
// itself: the tar of the server's image leaves them out and says nothing.
func archiveFiles(ctx context.Context, folder string, out io.Writer) error {
	archive := tar.NewWriter(out)
	err := walkFiles(ctx, folder, func(name, at string, info fs.FileInfo) error {
		header := &tar.Header{Typeflag: tar.TypeReg, Name: name, Size: info.Size(), Mode: int64(info.Mode().Perm()), ModTime: info.ModTime(),
			PAXRecords: map[string]string{}, Format: tar.FormatPAX}
		header.Uid, header.Gid = owner(info)
		switch {
		case info.IsDir():
			header.Typeflag, header.Size, header.Name = tar.TypeDir, 0, name+"/"
		case !info.Mode().IsRegular():
			return errors.New("it holds something that is neither a file nor a folder, which Symphony can't copy")
		}
		attributes, err := readFileAttributes(at)
		if err != nil {
			return err
		}
		for attribute, value := range attributes {
			header.PAXRecords[attributeRecord+attribute] = value
		}
		if err := archive.WriteHeader(header); err != nil {
			// What the archive says of a header it can't write quotes it.
			if strings.HasPrefix(err.Error(), "archive/tar: ") {
				return errors.New("it holds a file whose name or attributes no archive takes")
			}
			return err
		}
		if header.Typeflag == tar.TypeDir {
			return nil
		}
		return writeFileTo(archive, at)
	})
	if err != nil {
		return err
	}
	return archive.Close()
}

func writeFileTo(out io.Writer, at string) error {
	file, err := os.Open(at)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = io.Copy(out, file)
	return err
}

// unpackFiles makes folder, which is not there, of the archive that archiveFiles wrote. It takes files and folders by
// a plain name below folder, and nothing else.
func unpackFiles(archive io.Reader, folder string) error {
	if err := os.Mkdir(folder, 0o700); err != nil {
		return getErrorWithoutName(err)
	}
	reader := tar.NewReader(archive)
	// A folder gets its mode and its time once all in it is there.
	var folders []*tar.Header
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		name := strings.TrimSuffix(header.Name, "/")
		if !filepath.IsLocal(name) || path.Clean(name) != name {
			return errors.New("what came has a file with a path out of its folder")
		}
		header.Name = name
		at := filepath.Join(folder, filepath.FromSlash(name))
		switch header.Typeflag {
		case tar.TypeDir:
			if name != "." {
				err = os.Mkdir(at, 0o700)
			}
			folders = append(folders, header)
		case tar.TypeReg:
			err = unpackFile(reader, at)
		default:
			return errors.New("what came has something that is neither a file nor a folder")
		}
		if err == nil {
			err = setUnpackedAttributes(at, header)
		}
		if err == nil && header.Typeflag == tar.TypeReg {
			err = setModeAndTime(at, header)
		}
		if err != nil {
			return getErrorWithoutName(err)
		}
	}
	slices.Reverse(folders)
	for _, header := range folders {
		if err := setModeAndTime(filepath.Join(folder, filepath.FromSlash(header.Name)), header); err != nil {
			return getErrorWithoutName(err)
		}
	}
	return nil
}

func unpackFile(content io.Reader, at string) error {
	file, err := os.OpenFile(at, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(file, content)
	return errors.Join(err, file.Close())
}

func setUnpackedAttributes(at string, header *tar.Header) error {
	for record, value := range header.PAXRecords {
		name, found := strings.CutPrefix(record, attributeRecord)
		if !found {
			continue
		}
		if !strings.HasPrefix(name, attributePrefix) {
			return errors.New("what came has an attribute that is the system's own")
		}
		if err := setFileAttribute(at, name, value); err != nil {
			return fmt.Errorf("setting a file's attributes: %w", err)
		}
	}
	return nil
}

func setModeAndTime(at string, header *tar.Header) error {
	if err := setOwner(at, header.Uid, header.Gid); err != nil {
		return err
	}
	if err := os.Chmod(at, fs.FileMode(header.Mode).Perm()); err != nil {
		return err
	}
	return os.Chtimes(at, header.ModTime, header.ModTime)
}

// Receiving a copy

// receiveFiles puts the files that come in the place of the bucket's, which holds none or an earlier copy's. Until all of
// them came they are beside it.
func (c *DataCopier) receiveFiles(ctx context.Context, of dataService, incoming *incomingService) error {
	data, err := c.Applier.fileStorageData(of.project)
	if err != nil {
		return err
	}
	if err := checkHoldsNoSitesFiles(ctx, data); err != nil {
		return err
	}
	// An earlier copy goes first: the volume may have no room for two.
	if marked, err := hasCopyMark(data); err != nil {
		return err
	} else if marked {
		if err := emptyFolder(filepath.Join(data, bucketsFolder)); err != nil {
			return err
		}
	}
	folder := filepath.Join(data, incomingFolder)
	// What an earlier copy that was cut short left.
	if err := os.RemoveAll(folder); err != nil {
		return getErrorWithoutName(err)
	}
	unpacked := unpackFiles(incoming, folder)
	switch {
	case incoming.ended != nil && !errors.Is(incoming.ended, io.EOF):
		// What came is said first: an archive cut short fails too, in words of its own.
		err = incoming.ended
	case errors.Is(unpacked, syscall.ENOSPC):
		err = errors.New("the file storage here has no room for the files that come: raise its size limit")
	case unpacked != nil:
		err = unpacked
	default:
		err = incoming.whole()
	}
	if err == nil {
		err = c.Alone(func() error { return c.Applier.putFilesInPlace(ctx, of.container, data) })
	}
	if err != nil {
		return errors.Join(err, getErrorWithoutName(os.RemoveAll(folder)))
	}
	return nil
}

// checkHoldsNoSitesFiles is why the buckets in data are kept: they hold files, and no mark says that a copy brought them.
func checkHoldsNoSitesFiles(ctx context.Context, data string) error {
	if marked, err := hasCopyMark(data); err != nil || marked {
		return err
	}
	holds, err := holdsFiles(ctx, filepath.Join(data, bucketsFolder))
	if err == nil && holds {
		return errors.New("the file storage here already holds files that are no copy's, and is kept")
	}
	return err
}

func hasCopyMark(data string) (bool, error) {
	_, err := os.Stat(filepath.Join(data, fileStorageCopyMark))
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return err == nil, err
}

// putFilesInPlace puts what came in the place of the buckets, the server stopped meanwhile: one that runs goes on in the
// folder it started in.
func (a Applier) putFilesInPlace(ctx context.Context, container, data string) error {
	if output, err := a.Run(ctx, "", "stop", "-t", "30", container); err != nil {
		return fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output)))
	}
	// Asked again now that nothing can write: a file that came since the copy began is a site's.
	replaced := checkHoldsNoSitesFiles(ctx, data)
	if replaced == nil {
		replaced = replaceBuckets(data)
	}
	// Started again whatever came of it, and the agent's own stop: the next copy needs it.
	after, cancel := context.WithTimeout(context.WithoutCancel(ctx), time.Minute)
	defer cancel()
	if output, err := a.Run(after, "", "start", container); err != nil {
		return errors.Join(replaced, fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output))))
	}
	if replaced != nil {
		return replaced
	}
	return a.awaitHealthy(ctx, container, fileStorageHealthyWithin)
}

// emptyFolder removes all in folder, and not folder.
func emptyFolder(folder string) error {
	entries, err := os.ReadDir(folder)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	for _, entry := range entries {
		if err := os.RemoveAll(filepath.Join(folder, entry.Name())); err != nil {
			return getErrorWithoutName(err)
		}
	}
	return nil
}

func replaceBuckets(data string) error {
	// What came is on the disk before what it replaces goes, and the mark before both: a copy cut between them starts again.
	if err := writeMark(filepath.Join(data, fileStorageCopyMark)); err != nil {
		return err
	}
	syncDisks()
	buckets := filepath.Join(data, bucketsFolder)
	if err := os.RemoveAll(buckets); err != nil {
		return getErrorWithoutName(err)
	}
	if err := os.Rename(filepath.Join(data, incomingFolder), buckets); err != nil {
		return getErrorWithoutName(err)
	}
	syncDisks()
	return nil
}
