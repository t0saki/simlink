// Command modemtool exercises the EC20 driver on the machine the module is
// plugged into: status, events, SMS storage and test calls. It owns the
// module's ports while it runs, so stop the gateway first.
//
//	modemtool [--at PATH] [--pcm PATH] [-v] <command> [args]
//
//	status                          print the module status
//	watch                           print events until Ctrl-C
//	sms-list [--show-sender S]      list stored parts (metadata; text only for sender S)
//	sms-send <to> <text>            send a message
//	sms-delete <store> <index>      delete one stored part
//	call <number> --secs N [--dtmf 1,2] [--wav out.wav] [--tone]
//	answer --wait N --secs N [--wav out.wav] [--tone]
//
// Phone numbers are masked in everything it prints.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/ec20"
)

const usage = `usage: modemtool [--at PATH] [--pcm PATH] [--sysfs DIR] [-v] <command> [args]

commands:
  status
  watch
  sms-list [--show-sender SENDER]
  sms-send <to> <text>
  sms-delete <store> <index>
  call <number> --secs N [--dtmf 1,2] [--wav out.wav] [--tone]
  answer --wait N --secs N [--wav out.wav] [--tone]
`

// errUsage asks main to print the usage text.
var errUsage = errors.New("usage")

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	err := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	switch {
	case err == nil:
	case errors.Is(err, errUsage) || errors.Is(err, flag.ErrHelp):
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	default:
		fmt.Fprintln(os.Stderr, "modemtool:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, out, errOut io.Writer) error {
	global := flag.NewFlagSet("modemtool", flag.ContinueOnError)
	global.SetOutput(io.Discard)
	at := global.String("at", "", "AT port device (default: find USB interface 02)")
	pcm := global.String("pcm", "", "PCM port device (default: find USB interface 01)")
	sysfs := global.String("sysfs", "", "sysfs root for port discovery")
	verbose := global.Bool("v", false, "log AT traffic (numbers masked)")
	if err := global.Parse(args); err != nil {
		return err
	}
	if global.NArg() == 0 {
		return errUsage
	}
	cmd, rest := global.Arg(0), global.Args()[1:]

	level := slog.LevelInfo
	if *verbose {
		level = slog.LevelDebug
	}
	logger := slog.New(slog.NewTextHandler(errOut, &slog.HandlerOptions{Level: level}))
	open := func() *ec20.Driver {
		return ec20.New(ec20.Config{ATPath: *at, PCMPath: *pcm, Sysfs: *sysfs, Logger: logger})
	}

	switch cmd {
	case "status":
		if len(rest) != 0 {
			return errUsage
		}
		return cmdStatus(ctx, open(), out)
	case "watch":
		if len(rest) != 0 {
			return errUsage
		}
		return cmdWatch(ctx, open(), out)
	case "sms-list":
		fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		show := fs.String("show-sender", "", "print the text of messages from exactly this sender")
		pos, err := parseInterleaved(fs, rest)
		if err != nil || len(pos) != 0 {
			return errUsage
		}
		return cmdSMSList(ctx, open(), out, *show)
	case "sms-send":
		if len(rest) != 2 {
			return errUsage
		}
		return cmdSMSSend(ctx, open(), out, rest[0], rest[1])
	case "sms-delete":
		if len(rest) != 2 {
			return errUsage
		}
		var index int
		if _, err := fmt.Sscan(rest[1], &index); err != nil {
			return errUsage
		}
		return cmdSMSDelete(ctx, open(), out, rest[0], index)
	case "call", "answer":
		o, pos, err := parseCallFlags(cmd, rest)
		if err != nil {
			return err
		}
		if cmd == "call" {
			if len(pos) != 1 {
				return errUsage
			}
			o.number = pos[0]
		} else if len(pos) != 0 || o.wait <= 0 {
			return errUsage
		}
		return cmdCall(ctx, open(), out, o)
	}
	return errUsage
}

// parseInterleaved parses flags that may come before, between or after
// positional arguments ("call 10086 --secs 5").
func parseInterleaved(fs *flag.FlagSet, args []string) ([]string, error) {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		if fs.NArg() == 0 {
			return pos, nil
		}
		pos = append(pos, fs.Arg(0))
		args = fs.Args()[1:]
	}
}

type callOpts struct {
	number string // empty: answer an incoming call
	wait   time.Duration
	secs   time.Duration
	dtmf   []string
	wav    string
	tone   bool
}

func parseCallFlags(cmd string, args []string) (callOpts, []string, error) {
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	secs := fs.Int("secs", 10, "seconds to stay in the call once active")
	wait := fs.Int("wait", 0, "answer: seconds to wait for a call")
	dtmf := fs.String("dtmf", "", "comma-separated DTMF groups, sent 1.5 s apart once active")
	wav := fs.String("wav", "", "record the downlink to this WAV file")
	tone := fs.Bool("tone", false, "send a 1 kHz tone uplink instead of silence")
	pos, err := parseInterleaved(fs, args)
	if err != nil || *secs <= 0 {
		return callOpts{}, nil, errUsage
	}
	o := callOpts{
		wait: time.Duration(*wait) * time.Second,
		secs: time.Duration(*secs) * time.Second,
		wav:  *wav,
		tone: *tone,
	}
	for _, g := range strings.Split(*dtmf, ",") {
		if g = strings.TrimSpace(g); g != "" {
			o.dtmf = append(o.dtmf, g)
		}
	}
	return o, pos, nil
}

// waitOnline waits for the driver to report the module online. It returns
// the last status either way.
func waitOnline(ctx context.Context, d *ec20.Driver, timeout time.Duration) (modem.Status, bool) {
	deadline := time.Now().Add(timeout)
	for {
		st := d.Status()
		if st.Online {
			return st, true
		}
		if time.Now().After(deadline) || ctx.Err() != nil {
			return st, false
		}
		select {
		case <-ctx.Done():
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func formatStatus(st modem.Status) string {
	return fmt.Sprintf("online=%v operator=%q rat=%q bars=%d ims=%v in_call=%v number=%q sms=%d/%d",
		st.Online, st.Operator, st.RAT, st.SignalBars, st.IMSRegistered, st.InCall,
		ec20.MaskNumber(st.Number), st.SMSUsed, st.SMSTotal)
}

func cmdStatus(ctx context.Context, d *ec20.Driver, out io.Writer) error {
	defer d.Close()
	st, ok := waitOnline(ctx, d, 20*time.Second)
	fmt.Fprintln(out, formatStatus(st))
	if !ok {
		return errors.New("module not online")
	}
	return nil
}

func cmdWatch(ctx context.Context, d *ec20.Driver, out io.Writer) error {
	defer d.Close()
	for {
		select {
		case <-ctx.Done():
			return nil
		case ev, ok := <-d.Events():
			if !ok {
				return nil
			}
			fmt.Fprintf(out, "%s %s\n", time.Now().Format("15:04:05.000"), describe(ev))
		}
	}
}

func describe(ev modem.Event) string {
	switch e := ev.(type) {
	case modem.StatusEvent:
		return "status " + formatStatus(e.Status)
	case modem.CallEvent:
		return "call " + describeCall(e.Call)
	case modem.SMSEvent:
		var sb strings.Builder
		fmt.Fprintf(&sb, "sms %d part(s) stored", len(e.Parts))
		for _, p := range e.Parts {
			sb.WriteString("\n    " + partInfo(p, "").line())
		}
		return sb.String()
	}
	return fmt.Sprintf("%T", ev)
}

func describeCall(c modem.Call) string {
	dir := "out"
	if c.Incoming {
		dir = "in"
	}
	s := fmt.Sprintf("%s %s number=%q", c.State, dir, ec20.MaskNumber(c.Number))
	if c.State == modem.CallEnded {
		s += fmt.Sprintf(" reason=%s answered=%v detail=%q", c.Reason, c.WasActive, c.Detail)
	}
	return s
}

func cmdSMSList(ctx context.Context, d *ec20.Driver, out io.Writer, showSender string) error {
	defer d.Close()
	if _, ok := waitOnline(ctx, d, 20*time.Second); !ok {
		return errors.New("module not online")
	}
	parts, err := d.ListSMS(ctx)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "%d part(s) stored\n", len(parts))
	for _, p := range parts {
		fmt.Fprintln(out, partInfo(p, showSender).line())
	}
	return nil
}

func cmdSMSSend(ctx context.Context, d *ec20.Driver, out io.Writer, to, text string) error {
	defer d.Close()
	if _, ok := waitOnline(ctx, d, 20*time.Second); !ok {
		return errors.New("module not online")
	}
	t0 := time.Now()
	if err := d.SendSMS(ctx, to, text); err != nil {
		return err
	}
	fmt.Fprintf(out, "sent to %s in %.1f s\n", ec20.MaskNumber(to), time.Since(t0).Seconds())
	return nil
}

func cmdSMSDelete(ctx context.Context, d *ec20.Driver, out io.Writer, store string, index int) error {
	defer d.Close()
	if _, ok := waitOnline(ctx, d, 20*time.Second); !ok {
		return errors.New("module not online")
	}
	if err := d.DeleteSlot(ctx, store, index); err != nil {
		return err
	}
	fmt.Fprintf(out, "deleted %s %d\n", store, index)
	return nil
}
