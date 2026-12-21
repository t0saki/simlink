package core

import (
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/numbers"
)

// ModemJSON is the "modem" object of /v1/status and of the status stream
// event (docs/api.md 2.6). Fields the module could not read are null.
type ModemJSON struct {
	Online        bool    `json:"online"`
	Operator      *string `json:"operator"`
	RAT           *string `json:"rat"`
	SignalBars    *int    `json:"signal_bars"`
	IMSRegistered bool    `json:"ims_registered"`
	InCall        bool    `json:"in_call"`
}

// SMSStorageJSON is the "sms_storage" object.
type SMSStorageJSON struct {
	Used  int `json:"used"`
	Total int `json:"total"`
}

// StatusResponse is GET /v1/status.
type StatusResponse struct {
	Modem      ModemJSON       `json:"modem"`
	SMSStorage *SMSStorageJSON `json:"sms_storage"`
	ServerTS   int64           `json:"server_ts"`
	Version    string          `json:"version"`
}

// ConfigResponse is GET /v1/config. There is no "sip" block: calls use the
// call channel of docs/transport.md section 6, described by "media".
type ConfigResponse struct {
	SIM struct {
		Number   *string `json:"number"`
		Operator *string `json:"operator"`
	} `json:"sim"`
	Limits struct {
		SMSMaxChars int `json:"sms_max_chars"`
	} `json:"limits"`
	Features struct {
		Stream         bool `json:"stream"`
		DeliveryReport bool `json:"delivery_report"`
	} `json:"features"`
	Media struct {
		Codecs []string `json:"codecs"`
		PTime  int      `json:"ptime"`
	} `json:"media"`
}

func strOrNil(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func modemJSON(st modem.Status) ModemJSON {
	m := ModemJSON{Online: st.Online, Operator: strOrNil(st.Operator), RAT: strOrNil(st.RAT),
		IMSRegistered: st.IMSRegistered, InCall: st.InCall}
	if st.SignalBars >= 0 && st.SignalBars <= 5 {
		bars := st.SignalBars
		m.SignalBars = &bars
	}
	return m
}

// ModemStatus returns the latest module snapshot the service has seen.
func (s *Service) ModemStatus() modem.Status {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	return s.status
}

// Status builds the /v1/status response.
func (s *Service) Status() StatusResponse {
	st := s.ModemStatus()
	r := StatusResponse{Modem: modemJSON(st), ServerTS: s.nowMS(), Version: s.cfg.Version}
	if st.SMSUsed >= 0 && st.SMSTotal > 0 { // a capacity of 0 means the driver could not read it
		r.SMSStorage = &SMSStorageJSON{Used: st.SMSUsed, Total: st.SMSTotal}
	}
	return r
}

// ClientConfig builds the /v1/config response.
func (s *Service) ClientConfig() ConfigResponse {
	st := s.ModemStatus()
	var c ConfigResponse
	if st.Number != "" {
		c.SIM.Number = strOrNil(numbers.Normalize(st.Number))
	}
	c.SIM.Operator = strOrNil(st.Operator)
	c.Limits.SMSMaxChars = s.cfg.SMSMaxChars
	c.Features.Stream = true
	c.Features.DeliveryReport = false
	c.Media.Codecs = []string{"pcmu"}
	c.Media.PTime = 20
	return c
}

// onStatus caches a new module snapshot and tells the streams when the
// part the app shows changed.
func (s *Service) onStatus(st modem.Status) {
	s.statusMu.Lock()
	old := s.status
	s.status = st
	s.statusMu.Unlock()
	if modemJSONEqual(modemJSON(old), modemJSON(st)) {
		return
	}
	s.log.Info("modem status", "online", st.Online, "ims", st.IMSRegistered, "in_call", st.InCall, "bars", st.SignalBars)
	s.Publish(EventStatus, map[string]any{"modem": modemJSON(st)})
}

func modemJSONEqual(a, b ModemJSON) bool {
	eqS := func(x, y *string) bool { return (x == nil) == (y == nil) && (x == nil || *x == *y) }
	eqI := func(x, y *int) bool { return (x == nil) == (y == nil) && (x == nil || *x == *y) }
	return a.Online == b.Online && a.IMSRegistered == b.IMSRegistered && a.InCall == b.InCall &&
		eqS(a.Operator, b.Operator) && eqS(a.RAT, b.RAT) && eqI(a.SignalBars, b.SignalBars)
}
