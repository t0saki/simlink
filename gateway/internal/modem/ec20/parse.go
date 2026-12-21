package ec20

import (
	"encoding/hex"
	"errors"
	"strconv"
	"strings"

	"simlink/gateway/internal/modem"
)

// params splits the value part of a response line ("+X: a,"b,c",d") into
// fields, honouring quotes and removing them.
func params(line, prefix string) ([]string, bool) {
	rest, ok := strings.CutPrefix(line, prefix)
	if !ok {
		return nil, false
	}
	rest = strings.TrimSpace(rest)
	var out []string
	var cur strings.Builder
	quoted := false
	for i := 0; i < len(rest); i++ {
		c := rest[i]
		switch {
		case c == '"':
			quoted = !quoted
		case c == ',' && !quoted:
			out = append(out, strings.TrimSpace(cur.String()))
			cur.Reset()
		default:
			cur.WriteByte(c)
		}
	}
	return append(out, strings.TrimSpace(cur.String())), true
}

func atoi(s string) (int, bool) {
	n, err := strconv.Atoi(s)
	return n, err == nil
}

// callEntry is one call the module knows about, from +CLCC or ccinfo.
type callEntry struct {
	id     int
	dir    int // 0 outgoing, 1 incoming
	stat   int // 0 active, 1 held, 2 dialing, 3 alerting, 4 incoming, 5 waiting, -1 released (ccinfo only)
	mode   int // 0 voice; the IMS data bearers show up as 1
	number string
}

func parseCallFields(f []string) (callEntry, bool) {
	if len(f) < 5 {
		return callEntry{}, false
	}
	var e callEntry
	var ok [4]bool
	e.id, ok[0] = atoi(f[0])
	e.dir, ok[1] = atoi(f[1])
	e.stat, ok[2] = atoi(f[2])
	e.mode, ok[3] = atoi(f[3])
	if !ok[0] || !ok[1] || !ok[2] || !ok[3] {
		return callEntry{}, false
	}
	if len(f) >= 6 {
		e.number = f[5]
	}
	return e, true
}

// parseCLCC returns the voice calls (mode 0) in an AT+CLCC response. The
// module always lists its IMS bearers too, as mode 1; those are not calls.
func parseCLCC(lines []string) []callEntry {
	var out []callEntry
	for _, l := range lines {
		f, ok := params(l, "+CLCC:")
		if !ok {
			continue
		}
		if e, ok := parseCallFields(f); ok && e.mode == 0 {
			out = append(out, e)
		}
	}
	return out
}

// parseCCInfo reads `+QIND: "ccinfo",<id>,<dir>,<state>,<mode>,<mpty>,<number>,<type>`.
func parseCCInfo(line string) (callEntry, bool) {
	f, ok := params(line, "+QIND:")
	if !ok || len(f) < 6 || f[0] != "ccinfo" {
		return callEntry{}, false
	}
	return parseCallFields(f[1:])
}

// parseCLIP reads the caller's number from `+CLIP: "<number>",<type>,...`.
// An empty number means it was withheld or is unavailable.
func parseCLIP(line string) (string, bool) {
	f, ok := params(line, "+CLIP:")
	if !ok || len(f) < 2 {
		return "", false
	}
	if len(f) >= 6 && f[5] != "" && f[5] != "0" {
		return "", true // CLI validity: withheld (1) or not available (2)
	}
	return f[0], true
}

// parseCMTI reads `+CMTI: "<mem>",<index>`.
func parseCMTI(line string) (string, int, bool) {
	f, ok := params(line, "+CMTI:")
	if !ok || len(f) < 2 {
		return "", 0, false
	}
	idx, ok := atoi(f[1])
	return f[0], idx, ok
}

// csqBars maps AT+CSQ's rssi (0–31, 99 unknown) to 0–5 bars. Steps follow
// the usual phone display: about 6 dB per bar above -107 dBm.
func csqBars(rssi int) int {
	switch {
	case rssi < 0 || rssi > 31:
		return -1
	case rssi <= 2:
		return 0
	case rssi <= 9:
		return 1
	case rssi <= 14:
		return 2
	case rssi <= 19:
		return 3
	case rssi <= 24:
		return 4
	default:
		return 5
	}
}

func parseCSQ(lines []string) (int, bool) {
	for _, l := range lines {
		if f, ok := params(l, "+CSQ:"); ok && len(f) >= 1 {
			return atoi(f[0])
		}
	}
	return 0, false
}

// parseCOPS reads `+COPS: <mode>[,<format>,"<oper>"[,<AcT>]]`. No operator
// means not registered.
func parseCOPS(lines []string) (oper, rat string) {
	for _, l := range lines {
		f, ok := params(l, "+COPS:")
		if !ok || len(f) < 3 {
			continue
		}
		oper = f[2]
		if len(f) >= 4 {
			if act, ok := atoi(f[3]); ok {
				rat = actName(act)
			}
		}
		return oper, rat
	}
	return "", ""
}

// actName names a 27.007 access technology.
func actName(act int) string {
	switch act {
	case 0, 1, 3:
		return "GSM"
	case 2, 4, 5, 6:
		return "UMTS"
	case 7:
		return "LTE"
	case 8:
		return "LTE-M"
	case 9:
		return "NB-IoT"
	case 13:
		return "NR"
	}
	return ""
}

// parseCEREG reads the registration state from the read form
// `+CEREG: <n>,<stat>[,...]`.
func parseCEREG(lines []string) (int, bool) {
	for _, l := range lines {
		if f, ok := params(l, "+CEREG:"); ok && len(f) >= 2 {
			return atoi(f[1])
		}
	}
	return 0, false
}

func parseCPIN(lines []string) string {
	for _, l := range lines {
		if f, ok := params(l, "+CPIN:"); ok && len(f) >= 1 {
			return f[0]
		}
	}
	return ""
}

// parseCAVIMS reads `+CAVIMS: <state>`, 1 meaning IMS voice is available.
func parseCAVIMS(lines []string) (bool, bool) {
	for _, l := range lines {
		if f, ok := params(l, "+CAVIMS:"); ok && len(f) >= 1 {
			return f[0] == "1", true
		}
	}
	return false, false
}

// parseQCFGIMS reads `+QCFG: "ims",<cfg>,<volte_state>`; the second value is
// 1 when VoLTE is registered.
func parseQCFGIMS(lines []string) (bool, bool) {
	for _, l := range lines {
		if f, ok := params(l, "+QCFG:"); ok && len(f) >= 3 && f[0] == "ims" {
			return f[2] == "1", true
		}
	}
	return false, false
}

// parseCPMS reads the read form `+CPMS: "ME",2,255,"ME",2,255,"ME",2,255`
// and returns the use of <mem3>, where new messages are stored.
func parseCPMS(lines []string) (used, total int, ok bool) {
	for _, l := range lines {
		f, found := params(l, "+CPMS:")
		if !found || len(f) < 3 {
			continue
		}
		i := 0
		if len(f) >= 9 {
			i = 6
		}
		u, ok1 := atoi(f[i+1])
		t, ok2 := atoi(f[i+2])
		if ok1 && ok2 {
			return u, t, true
		}
	}
	return 0, 0, false
}

// parseCNUM returns the first own number, "" when the SIM has none.
func parseCNUM(lines []string) string {
	for _, l := range lines {
		if f, ok := params(l, "+CNUM:"); ok && len(f) >= 2 && f[1] != "" {
			return f[1]
		}
	}
	return ""
}

func parseCEER(lines []string) string {
	for _, l := range lines {
		if rest, ok := strings.CutPrefix(l, "+CEER:"); ok {
			return strings.TrimSpace(rest)
		}
	}
	return ""
}

// parseCMGR reads `+CMGR: <stat>,[<alpha>],<length>` and the PDU line after
// it. found is false when the slot is empty (OK without a +CMGR line).
func parseCMGR(lines []string) (pdu []byte, found bool, err error) {
	for i, l := range lines {
		if !strings.HasPrefix(l, "+CMGR:") {
			continue
		}
		if i+1 < len(lines) {
			if b, err := hex.DecodeString(strings.TrimSpace(lines[i+1])); err == nil && len(b) > 0 {
				return b, true, nil
			}
		}
		return nil, true, errors.New("ec20: unreadable AT+CMGR response")
	}
	return nil, false, nil
}

// parseCMGL pairs each `+CMGL: <index>,<stat>,[<alpha>],<length>` header
// with the PDU line after it. Lines that do not fit are skipped: one
// damaged entry must not hide the others.
func parseCMGL(store string, lines []string) (parts []modem.SMSPart, bad int) {
	for i := 0; i < len(lines); i++ {
		f, ok := params(lines[i], "+CMGL:")
		if !ok || len(f) < 2 {
			continue
		}
		idx, ok := atoi(f[0])
		if !ok || i+1 >= len(lines) || strings.HasPrefix(lines[i+1], "+CMGL:") {
			bad++
			continue
		}
		i++
		pdu, err := hex.DecodeString(strings.TrimSpace(lines[i]))
		if err != nil || len(pdu) == 0 {
			bad++
			continue
		}
		parts = append(parts, modem.SMSPart{Store: store, Index: idx, PDU: pdu})
	}
	return parts, bad
}
