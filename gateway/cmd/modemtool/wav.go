package main

import (
	"encoding/binary"
	"io"
	"os"

	"simlink/gateway/internal/modem"
)

// wavWriter records 8 kHz 16-bit mono frames as a WAV file. The sizes in
// the header are filled in by Close.
type wavWriter struct {
	f    *os.File
	data int64
}

func createWAV(path string) (*wavWriter, error) {
	f, err := os.Create(path)
	if err != nil {
		return nil, err
	}
	w := &wavWriter{f: f}
	if err := w.header(); err != nil {
		f.Close()
		return nil, err
	}
	return w, nil
}

func (w *wavWriter) header() error {
	const rate, bits, channels = 8000, 16, 1
	h := make([]byte, 0, 44)
	h = append(h, "RIFF"...)
	h = binary.LittleEndian.AppendUint32(h, uint32(36+w.data))
	h = append(h, "WAVEfmt "...)
	h = binary.LittleEndian.AppendUint32(h, 16) // fmt chunk size
	h = binary.LittleEndian.AppendUint16(h, 1)  // PCM
	h = binary.LittleEndian.AppendUint16(h, channels)
	h = binary.LittleEndian.AppendUint32(h, rate)
	h = binary.LittleEndian.AppendUint32(h, rate*channels*bits/8)
	h = binary.LittleEndian.AppendUint16(h, channels*bits/8)
	h = binary.LittleEndian.AppendUint16(h, bits)
	h = append(h, "data"...)
	h = binary.LittleEndian.AppendUint32(h, uint32(w.data))
	if _, err := w.f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	_, err := w.f.Write(h)
	return err
}

func (w *wavWriter) WriteFrame(fr *modem.Frame) error {
	b := make([]byte, 0, 2*len(fr))
	for _, s := range fr {
		b = binary.LittleEndian.AppendUint16(b, uint16(s))
	}
	if _, err := w.f.Seek(44+w.data, io.SeekStart); err != nil {
		return err
	}
	n, err := w.f.Write(b)
	w.data += int64(n)
	return err
}

// Frames is how many 20 ms frames were written.
func (w *wavWriter) Frames() int64 { return w.data / 320 }

func (w *wavWriter) Close() error {
	err := w.header()
	if cerr := w.f.Close(); err == nil {
		err = cerr
	}
	return err
}
