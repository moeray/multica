package imagemetadata

import (
	"bytes"
	"errors"
	"image"
	"image/png"
	"io"
	"testing"
)

type countingReadSeeker struct {
	reader    io.ReadSeeker
	reads     int
	seeks     int
	bytesRead int
}

func (r *countingReadSeeker) Read(p []byte) (int, error) {
	r.reads++
	n, err := r.reader.Read(p)
	r.bytesRead += n
	return n, err
}

func (r *countingReadSeeker) Seek(offset int64, whence int) (int64, error) {
	r.seeks++
	return r.reader.Seek(offset, whence)
}

type failSeekReader struct {
	*bytes.Reader
}

func (failSeekReader) Seek(int64, int) (int64, error) {
	return 0, errors.New("seek failed")
}

type failReadSeeker struct{}

func (failReadSeeker) Read([]byte) (int, error) {
	return 0, errors.New("read failed")
}

func (failReadSeeker) Seek(int64, int) (int64, error) {
	return 0, nil
}

func contentTypeTestPNG(t *testing.T, width, height int) []byte {
	t.Helper()
	var buf bytes.Buffer
	if err := png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, width, height))); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestReadImageDimensionsFromImage(t *testing.T) {
	reader := &countingReadSeeker{reader: bytes.NewReader(contentTypeTestPNG(t, 80, 40))}
	size, ok, err := ReadImageDimensionsFrom(reader, "image/png", 512<<10)
	if err != nil {
		t.Fatalf("ReadImageDimensionsFrom: %v", err)
	}
	if !ok || size.Width != 80 || size.Height != 40 {
		t.Fatalf("dimensions = %+v, ok=%v; want 80x40", size, ok)
	}
	if reader.reads == 0 || reader.seeks == 0 {
		t.Fatalf("image path did not read/seek: reads=%d seeks=%d", reader.reads, reader.seeks)
	}
	if reader.bytesRead > 512<<10 {
		t.Fatalf("read %d bytes, want at most 512 KiB", reader.bytesRead)
	}
	if pos, err := reader.reader.Seek(0, io.SeekCurrent); err != nil || pos != 0 {
		t.Fatalf("reader position = %d, err=%v; want 0", pos, err)
	}
}

func TestReadImageDimensionsFromSkipsNonImage(t *testing.T) {
	for _, contentType := range []string{"text/plain", "application/pdf"} {
		t.Run(contentType, func(t *testing.T) {
			reader := &countingReadSeeker{reader: bytes.NewReader([]byte("not an image"))}
			size, ok, err := ReadImageDimensionsFrom(reader, contentType, 512<<10)
			if err != nil {
				t.Fatalf("ReadImageDimensionsFrom: %v", err)
			}
			if ok || size != (Size{}) {
				t.Fatalf("dimensions = %+v, ok=%v; want none", size, ok)
			}
			if reader.reads != 0 || reader.seeks != 0 {
				t.Fatalf("non-image touched reader: reads=%d seeks=%d", reader.reads, reader.seeks)
			}
		})
	}
}

func TestReadImageDimensionsFromLargeFile(t *testing.T) {
	data := append(contentTypeTestPNG(t, 80, 40), make([]byte, 1<<20)...)
	reader := &countingReadSeeker{reader: bytes.NewReader(data)}
	size, ok, err := ReadImageDimensionsFrom(reader, "image/png", 512<<10)
	if err != nil {
		t.Fatalf("ReadImageDimensionsFrom: %v", err)
	}
	if !ok || size.Width != 80 || size.Height != 40 {
		t.Fatalf("dimensions = %+v, ok=%v; want 80x40", size, ok)
	}
	if reader.bytesRead != 512<<10 {
		t.Fatalf("read %d bytes, want exactly 512 KiB", reader.bytesRead)
	}
	got, err := io.ReadAll(reader)
	if err != nil {
		t.Fatalf("read full upload: %v", err)
	}
	if !bytes.Equal(got, data) {
		t.Fatalf("rewound reader did not return the full upload")
	}
}

func TestReadImageDimensionsFromTruncatedImage(t *testing.T) {
	reader := bytes.NewReader([]byte("\x89PNG\r\n\x1a\n"))
	size, ok, err := ReadImageDimensionsFrom(reader, "image/png", 512<<10)
	if err != nil {
		t.Fatalf("ReadImageDimensionsFrom: %v", err)
	}
	if ok || size != (Size{}) {
		t.Fatalf("dimensions = %+v, ok=%v; want none", size, ok)
	}
}

func TestReadImageDimensionsFromSeekError(t *testing.T) {
	reader := failSeekReader{bytes.NewReader(contentTypeTestPNG(t, 1, 1))}
	if _, _, err := ReadImageDimensionsFrom(reader, "image/png", 512<<10); err == nil {
		t.Fatal("ReadImageDimensionsFrom swallowed a seek error")
	}
}

func TestReadImageDimensionsFromReadError(t *testing.T) {
	if _, _, err := ReadImageDimensionsFrom(failReadSeeker{}, "image/png", 512<<10); err == nil {
		t.Fatal("ReadImageDimensionsFrom swallowed a read error")
	}
}

func TestReadImageDimensionsFromZeroLimit(t *testing.T) {
	t.Run("image", func(t *testing.T) {
		reader := bytes.NewReader(contentTypeTestPNG(t, 1, 1))
		if _, _, err := ReadImageDimensionsFrom(reader, "image/png", 0); err == nil {
			t.Fatal("ReadImageDimensionsFrom accepted a zero limit for an image")
		}
	})
	t.Run("non-image", func(t *testing.T) {
		reader := &countingReadSeeker{reader: bytes.NewReader([]byte("text"))}
		if _, ok, err := ReadImageDimensionsFrom(reader, "text/plain", 0); err != nil || ok {
			t.Fatalf("non-image zero limit = ok %v, err %v; want no error", ok, err)
		}
		if reader.reads != 0 || reader.seeks != 0 {
			t.Fatalf("non-image touched reader: reads=%d seeks=%d", reader.reads, reader.seeks)
		}
	})
}
