package core

import (
	"errors"
	"fmt"
	"net/http"

	"simlink/gateway/internal/modem"
)

// Error is a failure the app is meant to see, with the HTTP status and the
// stable code of docs/api.md 1.4. Message is for logs and as the app's last
// resort; it never contains numbers, bodies or secrets. Extra fields are
// merged into the error object (e.g. "call" for 409 call_ended).
type Error struct {
	Status  int
	Code    string
	Message string
	Extra   map[string]any
}

func (e *Error) Error() string { return fmt.Sprintf("%d %s: %s", e.Status, e.Code, e.Message) }

// Is makes errors.Is match on status and code, so callers can compare with
// the sentinel values below even when the message differs.
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	return ok && t.Status == e.Status && t.Code == e.Code
}

func newError(status int, code, msg string) *Error {
	return &Error{Status: status, Code: code, Message: msg}
}

// Sentinel errors, one per row of the docs/api.md 1.4 table. Use errors.Is
// to test for them; construct variants with a different message through
// the helper functions.
var (
	ErrBadRequest    = newError(http.StatusBadRequest, "bad_request", "参数缺失或类型不对")
	ErrBadJSON       = newError(http.StatusBadRequest, "bad_json", "请求体不是合法的 JSON")
	ErrBadCode       = newError(http.StatusBadRequest, "bad_code", "配对码无效或已过期")
	ErrTooLong       = newError(http.StatusBadRequest, "too_long", "短信太长")
	ErrUnauthorized  = newError(http.StatusUnauthorized, "unauthorized", "token 无效或已撤销")
	ErrEmergency     = newError(http.StatusForbidden, "emergency_blocked", "紧急号码不能经网关拨出，请用系统电话")
	ErrNotOwner      = newError(http.StatusForbidden, "not_owner", "这通电话在另一台设备上")
	ErrNotFound      = newError(http.StatusNotFound, "not_found", "资源不存在")
	ErrBusy          = newError(http.StatusConflict, "busy", "模块正在通话中")
	ErrCallEnded     = newError(http.StatusConflict, "call_ended", "通话已结束")
	ErrConflict      = newError(http.StatusConflict, "conflict", "状态冲突")
	ErrCursorExpired = newError(http.StatusGone, "cursor_expired", "游标已失效，请从 0 重新同步")
	ErrRateLimited   = newError(http.StatusTooManyRequests, "rate_limited", "请求太频繁，请稍后再试")
	ErrInternal      = newError(http.StatusInternalServerError, "internal", "服务端内部错误")
	ErrModemOffline  = newError(http.StatusServiceUnavailable, "modem_offline", "模块不在线")
)

// BadRequest is a 400 bad_request with a specific message.
func BadRequest(msg string) *Error { return newError(http.StatusBadRequest, "bad_request", msg) }

// NotFound is a 404 not_found with a specific message.
func NotFound(msg string) *Error { return newError(http.StatusNotFound, "not_found", msg) }

// CallEnded is a 409 call_ended carrying the final record.
func CallEnded(call any) *Error {
	e := newError(http.StatusConflict, "call_ended", ErrCallEnded.Message)
	e.Extra = map[string]any{"call": call}
	return e
}

// AsError maps any error to an *Error for the wire: *Error values pass
// through, the modem's sentinel errors become modem_offline and busy, and
// everything else is an internal error. The second result is false for
// errors that were not anticipated, which the caller should log.
func AsError(err error) (*Error, bool) {
	var e *Error
	switch {
	case errors.As(err, &e):
		return e, true
	case errors.Is(err, modem.ErrOffline):
		return ErrModemOffline, true
	case errors.Is(err, modem.ErrBusy):
		return ErrBusy, true
	case errors.Is(err, modem.ErrNoCall):
		return ErrCallEnded, true
	}
	return ErrInternal, false
}
