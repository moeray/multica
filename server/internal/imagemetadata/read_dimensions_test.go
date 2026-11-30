package imagemetadata

import (
	"bytes"
	"errors"
	"image"
	"image/png"
	"testing"
)

func testPNG(t *testing.T) []byte {
	t.Helper()
	var buf bytes.Buffer
	if err := png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 1, 1))); err != nil {
		t.Fatalf("encode png: %v", err)
	}
	return buf.Bytes()
}

func TestReadDimensionsFromRestoresReader(t *testing.T) {
	data := testPNG(t)
	reader := bytes.NewReader(data)

	size, ok, err := ReadDimensionsFrom(reader, 512<<10)
	if err != nil {
		t.Fatalf("ReadDimensionsFrom: %v", err)
	}
	if !ok || size.Width != 1 || size.Height != 1 {
		t.Fatalf("size = %+v ok=%v, want 1x1", size, ok)
	}
	if got := reader.Len(); got != len(data) {
		t.Fatalf("reader length after rewind = %d, want %d", got, len(data))
	}
}

func TestReadDimensionsFromReadsPastTheLimit(t *testing.T) {
	data := append(testPNG(t), make([]byte, 600<<10)...)
	reader := bytes.NewReader(data)

	size, ok, err := ReadDimensionsFrom(reader, 512<<10)
	if err != nil {
		t.Fatalf("ReadDimensionsFrom: %v", err)
	}
	if !ok || size.Width != 1 || size.Height != 1 {
		t.Fatalf("size = %+v ok=%v, want 1x1", size, ok)
	}
	if got := reader.Len(); got != len(data) {
		t.Fatalf("reader length after rewind = %d, want %d", got, len(data))
	}
}

func TestReadDimensionsFromReturnsSeekError(t *testing.T) {
	reader := &seekFailReader{Reader: bytes.NewReader(testPNG(t))}
	if _, _, err := ReadDimensionsFrom(reader, 512<<10); err == nil {
		t.Fatal("ReadDimensionsFrom accepted a reader that could not rewind")
	}
}

func TestReadDimensionsFromReturnsReadError(t *testing.T) {
	reader := &readFailSeeker{}
	if _, _, err := ReadDimensionsFrom(reader, 512<<10); err == nil {
		t.Fatal("ReadDimensionsFrom swallowed a reader error")
	}
}

func TestReadDimensionsFromRejectsNonPositiveLimit(t *testing.T) {
	if _, _, err := ReadDimensionsFrom(bytes.NewReader(nil), 0); err == nil {
		t.Fatal("ReadDimensionsFrom accepted a zero byte limit")
	}
}

type seekFailReader struct {
	*bytes.Reader
}

func (s *seekFailReader) Seek(int64, int) (int64, error) {
	return 0, errors.New("seek failed")
}

type readFailSeeker struct{}

func (r *readFailSeeker) Read([]byte) (int, error) {
	return 0, errors.New("read failed")
}

func (r *readFailSeeker) Seek(int64, int) (int64, error) {
	return 0, nil
}
