package edge

import "testing"

func TestAssignment(t *testing.T) {
	conn := func(seq uint64) *homeConn { return &homeConn{seq: seq} }
	a, b, d := conn(1), conn(2), conn(3)

	cases := []struct {
		name     string
		cs       []candidate
		request  *homeConn
		callPick *homeConn
	}{
		{
			name:     "idle pair: requests oldest, call newest idle",
			cs:       []candidate{{hc: a, fresh: true}, {hc: b, fresh: true}},
			request:  a,
			callPick: b,
		},
		{
			name:     "requests on the oldest even when busy; call takes the idle one",
			cs:       []candidate{{hc: a, fresh: true, streams: 5}, {hc: b, fresh: true}},
			request:  a,
			callPick: b,
		},
		{
			name:     "oldest carries a call: requests move on",
			cs:       []candidate{{hc: a, fresh: true, streams: 1, calls: 1}, {hc: b, fresh: true}, {hc: d, fresh: true}},
			request:  b,
			callPick: d,
		},
		{
			name:     "a silent connection loses to a fresh one",
			cs:       []candidate{{hc: a, fresh: false}, {hc: b, fresh: true}},
			request:  b,
			callPick: b,
		},
		{
			name:     "no idle connection: share, preferring one without a call",
			cs:       []candidate{{hc: a, fresh: true, streams: 3}, {hc: b, fresh: true, streams: 1, calls: 1}},
			request:  a,
			callPick: a,
		},
		{
			name:     "every connection has a call: least loaded",
			cs:       []candidate{{hc: a, fresh: true, streams: 4, calls: 1}, {hc: b, fresh: true, streams: 1, calls: 1}},
			request:  a,
			callPick: b,
		},
		{
			name:     "single connection",
			cs:       []candidate{{hc: a, fresh: true, streams: 2}},
			request:  a,
			callPick: a,
		},
		{name: "none", cs: nil},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := requestConn(tc.cs); got != tc.request {
				t.Errorf("request conn %v, want %v", seqOf(got), seqOf(tc.request))
			}
			if got := callConn(tc.cs); got != tc.callPick {
				t.Errorf("call conn %v, want %v", seqOf(got), seqOf(tc.callPick))
			}
		})
	}
}

func seqOf(h *homeConn) any {
	if h == nil {
		return nil
	}
	return h.seq
}
