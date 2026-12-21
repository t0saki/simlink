package calls

import "sync"

// mailbox is an unbounded FIFO of functions run by one goroutine. Posting
// never blocks, which matters because the modem event sink runs on core's
// event loop and must not wait for call work. Call events are a handful
// per call, so the queue never grows large in practice.
type mailbox struct {
	mu   sync.Mutex
	q    []func()
	wake chan struct{}
}

func newMailbox() *mailbox { return &mailbox{wake: make(chan struct{}, 1)} }

func (b *mailbox) post(f func()) {
	b.mu.Lock()
	b.q = append(b.q, f)
	b.mu.Unlock()
	select {
	case b.wake <- struct{}{}:
	default:
	}
}

// take returns everything queued so far, in order.
func (b *mailbox) take() []func() {
	b.mu.Lock()
	defer b.mu.Unlock()
	q := b.q
	b.q = nil
	return q
}
