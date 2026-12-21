package push

import (
	"context"
	"errors"
	"hash/fnv"
	"io"
	"log/slog"
	"sync"
	"time"
)

// Errors returned when a push cannot be queued.
var (
	ErrClosed    = errors.New("push: sender closed")
	ErrQueueFull = errors.New("push: send queue full")
)

// SenderConfig configures a Sender.
type SenderConfig struct {
	Client *Client      // required
	Tokens TokenRemover // required: dead tokens must be forgotten
	Claims VoIPClaimer  // required: VoIP pushes are at most once per call and device

	Logger *slog.Logger

	// Workers is the number of goroutines sending pushes of either kind.
	// One extra worker only ever sends VoIP pushes, so a ringing call never
	// waits behind alert retries. Each worker has its own alert lane and a
	// device's alerts always use the same lane, so they reach APNs in the
	// order they were queued and an older badge never lands last. Default 4.
	Workers int
	// QueueSize bounds the VoIP queue and each worker's alert lane.
	// Default 256.
	QueueSize int
	// EnqueueTimeout is the longest a Send* call waits for queue space
	// before giving up with ErrQueueFull. Default 1s.
	EnqueueTimeout time.Duration
	// VoIPMaxDelay drops a VoIP push that waited in the queue longer than
	// this: by the time it would arrive the call may well be over, and a late
	// call push is worse than none (docs/api.md 5.1). Default 15s.
	VoIPMaxDelay time.Duration
	// CallbackTimeout bounds each TokenRemover / VoIPClaimer call. Default 5s.
	CallbackTimeout time.Duration

	// DefaultBundleID is the topic for devices that never reported a
	// bundle_id. Empty means such devices are skipped.
	DefaultBundleID string
	// EnvOverride, if set, replaces every device's push_env.
	EnvOverride Environment

	// Rand supplies AES-GCM nonces; it must be safe for concurrent use.
	// Default crypto/rand.
	Rand io.Reader
	// Clock measures queue delay. Default time.Now.
	Clock func() time.Time

	// OnDelivery, if set, is called once for every device a push was meant
	// for, including skipped ones, from the worker goroutine. It must not
	// block for long.
	OnDelivery func(Delivery)
}

// Delivery reports what happened to one push for one device. It holds no
// personal data: the token is masked and no payload is included.
type Delivery struct {
	Kind         Kind
	Type         string // payload type: "call", "sms" or "call_missed"
	Ref          string // call_id or message id
	DeviceID     string
	Token        string // masked
	Env          Environment
	Skipped      string // non-empty when nothing was sent, and why
	Result       Result // zero when skipped
	TokenRemoved bool   // the token was dead and has been forgotten
}

// Sender queues pushes and delivers them in the background, so a caller (the
// modem event loop, an HTTP handler) is never held up by APNs.
type Sender struct {
	client *Client
	tokens TokenRemover
	claims VoIPClaimer
	log    *slog.Logger

	enqueueTimeout  time.Duration
	voipMaxDelay    time.Duration
	callbackTimeout time.Duration
	defaultBundleID string
	envOverride     Environment
	rand            io.Reader
	clock           func() time.Time
	onDelivery      func(Delivery)

	voipQ  chan job
	alertQ []chan job // one lane per worker; see laneFor

	// mu guards closed and the queues' lifetime: enqueuers hold it shared
	// while sending, Close holds it exclusively to close the queues.
	mu        sync.RWMutex
	closed    bool
	stopping  chan struct{} // closed first by Close, to wake blocked enqueuers
	closeOnce sync.Once

	ctx    context.Context // cancelled when Close gives up waiting
	cancel context.CancelFunc
	wg     sync.WaitGroup
}

type job struct {
	queued time.Time
	run    func(ctx context.Context, queued time.Time)
}

// NewSender starts the worker pool. Call Close to stop it.
func NewSender(cfg SenderConfig) (*Sender, error) {
	if cfg.Client == nil || cfg.Tokens == nil || cfg.Claims == nil {
		return nil, errors.New("push: sender needs a Client, a TokenRemover and a VoIPClaimer")
	}
	if cfg.EnvOverride != "" && cfg.EnvOverride != Sandbox && cfg.EnvOverride != Production {
		return nil, errors.New("push: EnvOverride must be sandbox or production")
	}
	if cfg.DefaultBundleID != "" && !validBundleID(cfg.DefaultBundleID) {
		return nil, errors.New("push: invalid DefaultBundleID")
	}
	s := &Sender{
		client:          cfg.Client,
		tokens:          cfg.Tokens,
		claims:          cfg.Claims,
		log:             cfg.Logger,
		enqueueTimeout:  cfg.EnqueueTimeout,
		voipMaxDelay:    cfg.VoIPMaxDelay,
		callbackTimeout: cfg.CallbackTimeout,
		defaultBundleID: cfg.DefaultBundleID,
		envOverride:     cfg.EnvOverride,
		rand:            cfg.Rand,
		clock:           cfg.Clock,
		onDelivery:      cfg.OnDelivery,
		stopping:        make(chan struct{}),
	}
	if s.log == nil {
		s.log = slog.New(slog.DiscardHandler)
	}
	if s.enqueueTimeout <= 0 {
		s.enqueueTimeout = time.Second
	}
	if s.voipMaxDelay <= 0 {
		s.voipMaxDelay = 15 * time.Second
	}
	if s.callbackTimeout <= 0 {
		s.callbackTimeout = 5 * time.Second
	}
	if s.clock == nil {
		s.clock = time.Now
	}
	workers, queue := cfg.Workers, cfg.QueueSize
	if workers <= 0 {
		workers = 4
	}
	if queue <= 0 {
		queue = 256
	}
	s.voipQ = make(chan job, queue)
	s.alertQ = make([]chan job, workers)
	s.ctx, s.cancel = context.WithCancel(context.Background())

	s.wg.Add(workers + 1)
	go s.worker(s.voipQ, nil)
	for i := range workers {
		s.alertQ[i] = make(chan job, queue)
		go s.worker(s.voipQ, s.alertQ[i])
	}
	return s, nil
}

// laneFor picks the alert lane of a device. One worker drains each lane in
// order, so a device's alerts never overtake each other (a retried older
// one would otherwise set the badge back); other devices only wait behind
// it if they hash to the same lane.
func (s *Sender) laneFor(deviceID string) chan job {
	h := fnv.New32a()
	_, _ = h.Write([]byte(deviceID))
	return s.alertQ[h.Sum32()%uint32(len(s.alertQ))]
}

// worker runs jobs until both queues are closed and drained, always taking a
// waiting VoIP push before an alert.
func (s *Sender) worker(voip, alert chan job) {
	defer s.wg.Done()
	for voip != nil || alert != nil {
		select {
		case j, ok := <-voip:
			if !ok {
				voip = nil
			} else {
				j.run(s.ctx, j.queued)
			}
			continue
		default:
		}
		select {
		case j, ok := <-voip:
			if !ok {
				voip = nil
				continue
			}
			j.run(s.ctx, j.queued)
		case j, ok := <-alert:
			if !ok {
				alert = nil
				continue
			}
			j.run(s.ctx, j.queued)
		}
	}
}

// Close stops accepting pushes and waits for the queued ones to be sent.
// If ctx ends first, in-flight requests are cancelled, the rest of the queue
// is dropped (reported as skipped), and ctx's error is returned.
func (s *Sender) Close(ctx context.Context) error {
	s.closeOnce.Do(func() {
		close(s.stopping)
		s.mu.Lock()
		s.closed = true
		close(s.voipQ)
		for _, q := range s.alertQ {
			close(q)
		}
		s.mu.Unlock()
	})
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
		s.cancel()
		return nil
	case <-ctx.Done():
		s.cancel()
		<-done
		return ctx.Err()
	}
}

func (s *Sender) enqueue(ctx context.Context, kind Kind, deviceID string, run func(context.Context, time.Time)) error {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.closed {
		return ErrClosed
	}
	q := s.voipQ
	if kind == KindAlert {
		q = s.laneFor(deviceID)
	}
	j := job{queued: s.clock(), run: run}
	select {
	case q <- j:
		return nil
	default:
	}
	t := time.NewTimer(s.enqueueTimeout)
	defer t.Stop()
	select {
	case q <- j:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-s.stopping:
		return ErrClosed
	case <-t.C:
		return ErrQueueFull
	}
}

// SendIncomingCall queues a VoIP push (docs/api.md 5.1) to every device that
// reported a VoIP token. Devices without one are skipped, which is not an
// error. Each (call, device) pair is sent at most once, ever: the claim is
// taken just before sending, through the VoIPClaimer. ctx only bounds the
// queueing; the send itself runs on the sender's own lifetime.
func (s *Sender) SendIncomingCall(ctx context.Context, call IncomingCall, devices []Device) error {
	payload, err := VoIPPayload(call)
	if err != nil {
		return err
	}
	var errs []error
	for _, dev := range devices {
		d := Delivery{Kind: KindVoIP, Type: "call", Ref: call.CallID, DeviceID: dev.ID, Token: MaskToken(dev.VoIPToken)}
		if dev.VoIPToken == "" {
			d.Token, d.Skipped = "", "no voip_token"
			s.report(d)
			continue
		}
		err := s.enqueue(ctx, KindVoIP, dev.ID, func(ctx context.Context, queued time.Time) {
			s.deliverVoIP(ctx, d, call.CallID, dev, payload, queued)
		})
		if err != nil {
			errs = append(errs, err)
			d.Skipped = "not queued: " + err.Error()
			s.report(d)
		}
	}
	return errors.Join(errs...)
}

func (s *Sender) deliverVoIP(ctx context.Context, d Delivery, callID string, dev Device, payload []byte, queued time.Time) {
	if ctx.Err() != nil {
		d.Skipped = "sender closed"
		s.report(d)
		return
	}
	if wait := s.clock().Sub(queued); wait > s.voipMaxDelay {
		d.Skipped = "waited " + wait.Round(time.Millisecond).String() + " in queue; a late call push is worse than none"
		s.report(d)
		return
	}
	n, err := s.notification(KindVoIP, dev, dev.VoIPToken, payload, callID)
	d.Env = n.Env
	if err != nil {
		d.Skipped = err.Error()
		s.report(d)
		return
	}
	cctx, cancel := context.WithTimeout(ctx, s.callbackTimeout)
	claimed, err := s.claims.ClaimVoIP(cctx, callID, dev.ID)
	cancel()
	switch {
	case err != nil:
		// Without a durable claim we cannot promise "at most once"; the
		// missed-call alert covers the call if nobody answers.
		d.Skipped = "dedupe store failed: " + err.Error()
		s.report(d)
		return
	case !claimed:
		d.Skipped = "already pushed for this call"
		s.report(d)
		return
	}
	d.Result = s.client.Send(ctx, n)
	s.finish(ctx, &d, dev.ID, KindVoIP, dev.VoIPToken)
	s.report(d)
}

// SendSMS queues the new-message alert of docs/api.md 5.2 for one device.
// badge is the device's unread SMS plus unseen missed calls. A device without
// an APNs token is skipped (nil error).
func (s *Sender) SendSMS(ctx context.Context, msg SMS, dev Device, badge int) error {
	if msg.ID == "" {
		return errors.New("push: message id is required")
	}
	return s.queueAlert(ctx, "sms", msg.ID, dev, func(key []byte) ([]byte, error) {
		return SMSPayload(msg, key, badge, s.rand)
	})
}

// SendMissedCall queues the missed-call alert of docs/api.md 5.3 for one
// device, to be sent when an incoming call ends as missed.
func (s *Sender) SendMissedCall(ctx context.Context, call MissedCall, dev Device, badge int) error {
	if call.CallID == "" {
		return errors.New("push: call id is required")
	}
	return s.queueAlert(ctx, "call_missed", call.CallID, dev, func(key []byte) ([]byte, error) {
		return MissedCallPayload(call, key, badge, s.rand)
	})
}

func (s *Sender) queueAlert(ctx context.Context, typ, ref string, dev Device, build func(key []byte) ([]byte, error)) error {
	d := Delivery{Kind: KindAlert, Type: typ, Ref: ref, DeviceID: dev.ID, Token: MaskToken(dev.APNsToken)}
	if dev.APNsToken == "" {
		d.Token, d.Skipped = "", "no apns_token"
		s.report(d)
		return nil
	}
	if len(dev.PushKey) != PushKeySize {
		d.Skipped = "push key is not 32 bytes"
		s.report(d)
		return errors.New("push: device push key must be 32 bytes")
	}
	// The caller may reuse its slice; the job runs later.
	dev.PushKey = append([]byte(nil), dev.PushKey...)
	err := s.enqueue(ctx, KindAlert, dev.ID, func(ctx context.Context, _ time.Time) {
		s.deliverAlert(ctx, d, dev, build)
	})
	if err != nil {
		d.Skipped = "not queued: " + err.Error()
		s.report(d)
	}
	return err
}

func (s *Sender) deliverAlert(ctx context.Context, d Delivery, dev Device, build func(key []byte) ([]byte, error)) {
	if ctx.Err() != nil {
		d.Skipped = "sender closed"
		s.report(d)
		return
	}
	payload, err := build(dev.PushKey)
	if err != nil {
		d.Skipped = "cannot build payload: " + err.Error()
		s.report(d)
		return
	}
	n, err := s.notification(KindAlert, dev, dev.APNsToken, payload, "")
	d.Env = n.Env
	if err != nil {
		d.Skipped = err.Error()
		s.report(d)
		return
	}
	d.Result = s.client.Send(ctx, n)
	s.finish(ctx, &d, dev.ID, KindAlert, dev.APNsToken)
	s.report(d)
}

// notification resolves environment and topic for a device and validates
// the result before anything irreversible (the VoIP claim) happens.
func (s *Sender) notification(kind Kind, dev Device, token string, payload []byte, collapseID string) (Notification, error) {
	env := ParseEnvironment(dev.PushEnv)
	if s.envOverride != "" {
		env = s.envOverride
	}
	bundle := dev.BundleID
	if bundle == "" {
		bundle = s.defaultBundleID
	}
	n := Notification{Kind: kind, Token: token, Env: env, BundleID: bundle, CollapseID: collapseID, Payload: payload}
	if bundle == "" {
		return n, errors.New("device has no bundle_id and no default is configured")
	}
	return n, n.validate()
}

// finish forgets a dead token. The removal outlives a Close in progress:
// leaving a dead token behind would make every later push fail the same way.
func (s *Sender) finish(ctx context.Context, d *Delivery, deviceID string, kind Kind, token string) {
	if d.Result.Outcome != OutcomeTokenDead {
		return
	}
	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), s.callbackTimeout)
	defer cancel()
	if err := s.tokens.RemoveToken(cctx, deviceID, kind, token); err != nil {
		s.log.Error("push: cannot remove dead token", "device", deviceID, "kind", kind, "token", MaskToken(token), "err", err)
		return
	}
	d.TokenRemoved = true
}

// report logs one line per device and notifies the observer. Only status,
// APNs reason and identifiers are logged, never the payload.
func (s *Sender) report(d Delivery) {
	attrs := []any{
		"kind", d.Kind.String(), "type", d.Type, "ref", d.Ref, "device", d.DeviceID, "token", d.Token,
	}
	switch {
	case d.Skipped != "":
		attrs = append(attrs, "skipped", d.Skipped)
		level := slog.LevelInfo
		if d.Skipped == "no voip_token" || d.Skipped == "no apns_token" {
			level = slog.LevelDebug
		}
		s.log.Log(context.Background(), level, "push skipped", attrs...)
	default:
		r := d.Result
		attrs = append(attrs, "env", string(d.Env), "outcome", r.Outcome.String(), "status", r.Status, "attempts", r.Attempts)
		if r.Reason != "" {
			attrs = append(attrs, "reason", r.Reason)
		}
		if r.APNsID != "" {
			attrs = append(attrs, "apns_id", r.APNsID)
		}
		if r.UniqueID != "" {
			attrs = append(attrs, "apns_unique_id", r.UniqueID)
		}
		if d.TokenRemoved {
			attrs = append(attrs, "token_removed", true)
		}
		switch r.Outcome {
		case OutcomeSent, OutcomeDryRun:
			s.log.Info("push sent", attrs...)
		case OutcomeBadTopic:
			s.log.Error("push rejected: bundle_id does not match the token, or the key's team lacks this App ID", attrs...)
		case OutcomeAuth:
			s.log.Error("push rejected: provider token (check key, key ID, team ID, clock)", attrs...)
		default:
			s.log.Warn("push failed", attrs...)
		}
	}
	if s.onDelivery != nil {
		s.onDelivery(d)
	}
}
