package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"flag"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
)

func TestUsageErrors(t *testing.T) {
	for _, args := range [][]string{
		nil,
		{"bogus"},
		{"status", "extra"},
		{"sms-send", "10086"},
		{"sms-delete", "ME", "x"},
		{"call"},
		{"call", "10086", "--secs", "0"},
		{"answer", "--secs", "5"}, // --wait missing
		{"sms-list", "stray"},
	} {
		err := run(context.Background(), args, &bytes.Buffer{}, &bytes.Buffer{})
		if !errors.Is(err, errUsage) && !errors.Is(err, flag.ErrHelp) {
			t.Errorf("%q: err = %v, want usage", args, err)
		}
	}
}

func TestParseCallFlagsInterleaved(t *testing.T) {
	o, pos, err := parseCallFlags("call", []string{"--secs", "7", "10086", "--dtmf", "1, 2#,", "--tone", "--wav", "x.wav"})
	if err != nil {
		t.Fatal(err)
	}
	if len(pos) != 1 || pos[0] != "10086" || o.secs != 7*time.Second || !o.tone || o.wav != "x.wav" {
		t.Errorf("opts %+v pos %q", o, pos)
	}
	if strings.Join(o.dtmf, "|") != "1|2#" {
		t.Errorf("dtmf groups %q", o.dtmf)
	}
}

func TestWAVHeader(t *testing.T) {
	path := filepath.Join(t.TempDir(), "out.wav")
	w, err := createWAV(path)
	if err != nil {
		t.Fatal(err)
	}
	var f modem.Frame
	f[0], f[159] = 1234, -2
	for i := 0; i < 3; i++ {
		if err := w.WriteFrame(&f); err != nil {
			t.Fatal(err)
		}
	}
	if w.Frames() != 3 {
		t.Errorf("frames %d", w.Frames())
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(b) != 44+3*320 || string(b[:4]) != "RIFF" || string(b[8:16]) != "WAVEfmt " || string(b[36:40]) != "data" {
		t.Fatalf("bad layout, %d bytes", len(b))
	}
	le := binary.LittleEndian
	if le.Uint32(b[4:]) != 36+960 || le.Uint32(b[40:]) != 960 || le.Uint32(b[24:]) != 8000 || le.Uint16(b[34:]) != 16 {
		t.Error("bad header fields")
	}
	if int16(le.Uint16(b[44:])) != 1234 || int16(le.Uint16(b[44+318:])) != -2 {
		t.Error("samples not little-endian")
	}
}

func TestPartInfoHidesTextAndNumbers(t *testing.T) {
	pdus, err := pdu.EncodeDeliver(pdu.DeliverParams{From: "+8613800138000", Text: "secret 482913", Time: time.Unix(0, 0).UTC()})
	if err != nil {
		t.Fatal(err)
	}
	p := modem.SMSPart{Store: "ME", Index: 3, PDU: pdus[0]}
	line := partInfo(p, "").line()
	if strings.Contains(line, "secret") || strings.Contains(line, "13800138000") {
		t.Errorf("leaks: %s", line)
	}
	if !strings.Contains(line, "ME#3") || !strings.Contains(line, "chars=13") || !strings.Contains(line, "+86*********00") {
		t.Errorf("metadata missing: %s", line)
	}
	if line := partInfo(p, "+86138001380").line(); strings.Contains(line, "secret") {
		t.Errorf("text shown for a non-exact sender: %s", line)
	}
	if line := partInfo(p, "+8613800138000").line(); !strings.Contains(line, `text="secret 482913"`) {
		t.Errorf("text not shown for the exact sender: %s", line)
	}
	bad := partInfo(modem.SMSPart{Store: "SM", Index: 1, PDU: []byte{0x00}}, "").line()
	if !strings.Contains(bad, "undecodable") {
		t.Errorf("bad part: %s", bad)
	}
}

func TestDescribeMasksNumbers(t *testing.T) {
	s := describe(modem.CallEvent{Call: modem.Call{State: modem.CallEnded, Incoming: true, Number: "+8613800138000", Reason: modem.EndRemote}})
	if strings.Contains(s, "13800138000") || !strings.Contains(s, "reason=remote") {
		t.Errorf("describe = %s", s)
	}
	s = describe(modem.StatusEvent{Status: modem.Status{Online: true, Number: "+8613800138000"}})
	if strings.Contains(s, "13800138000") {
		t.Errorf("status leaks own number: %s", s)
	}
}
