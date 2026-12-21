package core_test

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/store"
)

// How far a failed send got decides its reason: a part that may have gone
// out says so, a long message cut after some parts says only part was sent,
// and a send that never reached the network keeps its old reason. Status is
// "failed" in every case (the old app knows it), and nothing is re-sent.
func TestSendFailureReasons(t *testing.T) {
	e := newEnv(t)
	e.mdm.OnSend(func(ctx context.Context, to, text string) error {
		switch text {
		case "unconfirmed":
			return fmt.Errorf("ec20: sms part 1 of 1 not confirmed: %w (port closed)", modem.ErrSMSUnconfirmed)
		case "partly":
			return fmt.Errorf("ec20: sms part 2 of 3 failed after 1 sent: %w (+CMS ERROR: 500)", modem.ErrSMSPartlySent)
		case "offline":
			return fmt.Errorf("ec20: sms part 1 of 1 failed: %w", modem.ErrOffline)
		case "rejected":
			return errors.New("ec20: AT+CMGS=20: +CMS ERROR: 500")
		}
		return nil
	})
	e.run()
	ids := map[string]string{}
	for _, text := range []string{"unconfirmed", "partly", "offline", "rejected"} {
		m, _, err := e.svc.SendMessage(e.ctx, "d", "10086", text, "")
		if err != nil {
			t.Fatal(err)
		}
		ids[text] = m.ID
	}
	byText := map[string]store.Message{}
	eventually(t, "all failed", func() bool {
		got := map[string]store.Message{}
		for _, m := range e.messages() {
			got[m.Body] = m
		}
		for text := range ids {
			if got[text].Status != store.StatusFailed {
				return false
			}
		}
		byText = got
		return true
	})
	if r := byText["unconfirmed"].Error; !strings.Contains(r, "可能已发出") || strings.Contains(r, "重启") {
		t.Errorf("unconfirmed: %q", r)
	}
	if r := byText["partly"].Error; !strings.Contains(r, "一部分") || r == byText["rejected"].Error {
		t.Errorf("partly: %q", r)
	}
	if r := byText["offline"].Error; !strings.Contains(r, "未发出") {
		t.Errorf("offline: %q", r)
	}
	if r := byText["rejected"].Error; r == "" || strings.Contains(r, "可能已发出") || strings.Contains(r, "一部分") {
		t.Errorf("rejected: %q", r)
	}
	time.Sleep(50 * time.Millisecond)
	calls := 0
	for {
		select {
		case <-e.mdm.SendCalls():
			calls++
			continue
		default:
		}
		break
	}
	if calls != len(ids) {
		t.Errorf("%d SendSMS calls for %d messages", calls, len(ids))
	}
}
