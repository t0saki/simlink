package ec20

import (
	"regexp"
	"strconv"
	"strings"
)

// MaskNumber hides the middle of a phone number for logs: numbers longer
// than six characters keep their first three and last two.
func MaskNumber(n string) string {
	if len(n) <= 6 {
		return n
	}
	return n[:3] + strings.Repeat("*", len(n)-5) + n[len(n)-2:]
}

var (
	longDigits = regexp.MustCompile(`\+?\d{7,}`)
	hexLine    = regexp.MustCompile(`^[0-9A-Fa-f]{16,}$`)
)

// redactLine makes a line from or to the module safe to log: PDUs (they
// hold message text) are replaced by their length, and long digit runs
// (phone numbers) are masked.
func redactLine(line string) string {
	if hexLine.MatchString(line) {
		return "<pdu " + strconv.Itoa(len(line)/2) + " bytes>"
	}
	return longDigits.ReplaceAllStringFunc(line, MaskNumber)
}

// redactCommand makes an AT command safe to log. Dialled numbers are
// masked and DTMF digits hidden entirely, since they are often PINs.
func redactCommand(cmd string) string {
	upper := strings.ToUpper(cmd)
	switch {
	case strings.HasPrefix(upper, "AT+VTS="):
		return "AT+VTS=*"
	case strings.HasPrefix(upper, "ATD"):
		num := strings.TrimSuffix(cmd[3:], ";")
		return "ATD" + MaskNumber(num) + ";"
	case strings.HasPrefix(upper, "AT+CPIN="), strings.HasPrefix(upper, "AT+CLCK="), strings.HasPrefix(upper, "AT+CPWD="):
		return cmd[:8] + "***"
	}
	return redactLine(cmd)
}
