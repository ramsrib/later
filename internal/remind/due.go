package remind

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ramsrib/later/internal/store"
)

const (
	// namedLimit is how many reminders the hook lists by name. It runs on every
	// prompt, so the block has to stay short.
	namedLimit = 3
	// alertIDLimit is how many alert ids fit on the one line alerts get.
	alertIDLimit = 4
	// staleAfter is how overdue a reminder gets before it stops competing for a
	// named line on recency. Showing oldest-first made every prompt repeat the
	// same few rotten items. Folding stale ones into a bare count hid them for
	// good, so they take turns on the "waiting" line instead.
	staleAfter = 14 * 24 * time.Hour
	// payloadWait bounds how long check waits for the hook payload. Agents write
	// it before the hook starts; a caller that leaves the pipe open and silent
	// must not hang the prompt.
	payloadWait = 250 * time.Millisecond
	payloadMax  = 4 << 20
)

// writeDue renders the due list a session sees, shared by the plain-text and
// hook-envelope paths so every agent reads the same summary.
//
// Reminders come before alerts, and this session's own reminders before
// everyone else's: the session that left a note is the one that can act on it.
// A reminder that doesn't make the named lines gets the "waiting" line in turn,
// so each one is named sooner or later whatever else is due.
func (a *app) writeDue(w io.Writer, due []store.Item, session string, queue *store.Store) {
	now := a.now()
	var own, fresh, stale, alerts []store.Item
	for _, item := range due {
		switch {
		case item.Alert:
			alerts = append(alerts, item)
		case session != "" && item.Session == session:
			own = append(own, item)
		case now.Sub(item.NotBefore) >= staleAfter:
			stale = append(stale, item)
		default:
			fresh = append(fresh, item)
		}
	}
	// Most recently due first: what just came due is what a session can act on.
	for _, group := range [][]store.Item{own, fresh, alerts} {
		sort.SliceStable(group, func(i, j int) bool { return group[i].NotBefore.After(group[j].NotBefore) })
	}
	candidates := append(append([]store.Item{}, own...), fresh...)
	named := candidates[:min(namedLimit, len(candidates))]
	waiting := append(append([]store.Item{}, candidates[len(named):]...), stale...)

	fmt.Fprintf(w, "[later] %d due:\n", len(due))
	idWidth := widestID(named, 16)
	for _, item := range named {
		subject := item.Subject
		if session != "" && item.Session == session {
			subject = "(set by this session) " + subject
		}
		a.writeItem(w, "  ", item, subject, idWidth)
	}
	if len(waiting) > 0 {
		pick := nextInTurn(waiting, now, queue)
		fmt.Fprintf(w, "  %d more waiting (later list), one shown per prompt; done, cancel or move it:\n", len(waiting))
		a.writeItem(w, "    ", pick, pick.Subject, 0)
	}
	if len(alerts) > 0 {
		var ids []string
		for _, item := range alerts[:min(alertIDLimit, len(alerts))] {
			ids = append(ids, item.ID)
		}
		line := strings.Join(ids, ", ")
		if extra := len(alerts) - len(ids); extra > 0 {
			line += fmt.Sprintf(", +%d more", extra)
		}
		noun := "alerts"
		if len(alerts) == 1 {
			noun = "alert"
		}
		fmt.Fprintf(w, "  %d %s from background jobs: %s\n", len(alerts), noun, line)
	}
	fmt.Fprintln(w, "  `later show <id>` for detail · `later done <id>` when handled")
}

func (a *app) writeItem(w io.Writer, indent string, item store.Item, subject string, idWidth int) {
	when := relativeWhen(item.NotBefore, a.now())
	prefix := fmt.Sprintf("%s%-*s %-12s %-12s ", indent, idWidth, item.ID, truncate(scopeLabel(item.Scope), 12), truncate(when, 12))
	fmt.Fprintln(w, prefix+truncate(subject, max(30, 100-len([]rune(prefix)))))
}

// nextInTurn picks the waiting item that was shown longest ago, one never shown
// first, and records that it was shown. The record is a hint, kept outside the
// queue so the hook never rewrites reminders: if it can't be saved, the clock
// picks instead, so the line still moves on rather than sticking on one item.
func nextInTurn(waiting []store.Item, now time.Time, queue *store.Store) store.Item {
	order := append([]store.Item{}, waiting...)
	sort.SliceStable(order, func(i, j int) bool { return order[i].NotBefore.Before(order[j].NotBefore) })
	byClock := order[int(now.Unix()/60)%len(order)]
	if queue == nil {
		return byClock
	}
	path := filepath.Join(filepath.Dir(queue.Path()), "shown.json")
	shown := map[string]time.Time{}
	if b, err := os.ReadFile(path); err == nil {
		if json.Unmarshal(b, &shown) != nil || shown == nil {
			shown = map[string]time.Time{}
		}
	}
	pick := order[0]
	for _, item := range order[1:] {
		if shown[item.ID].Before(shown[pick.ID]) {
			pick = item
		}
	}
	shown[pick.ID] = now.UTC()
	// Other projects' entries stay; ones untouched for a year are gone reminders.
	for id, at := range shown {
		if now.Sub(at) > 365*24*time.Hour {
			delete(shown, id)
		}
	}
	if saveShown(path, shown) != nil {
		return byClock
	}
	return pick
}

func saveShown(path string, shown map[string]time.Time) error {
	b, err := json.Marshal(shown)
	if err != nil {
		return err
	}
	// Prompts in several sessions can land together, so each writer gets its own
	// temporary file. A lost update only shows one item twice.
	f, err := os.CreateTemp(filepath.Dir(path), ".shown-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

// currentSession is the id of the session being prompted. In a hook the payload
// on stdin names it, and wins over the environment: a Codex session started
// from a Claude one inherits Claude's variable.
func (a *app) currentSession(hook bool) string {
	if hook {
		if id := payloadSession(a.stdin); id != "" {
			return id
		}
	}
	return detectOrigin().session
}

func payloadSession(in *os.File) string {
	if in == nil {
		return ""
	}
	// Only a pipe or a file can carry a payload; a terminal would wait for typing.
	info, err := in.Stat()
	if err != nil || info.Mode()&os.ModeCharDevice != 0 {
		return ""
	}
	found := make(chan string, 1)
	go func() {
		var payload struct {
			SessionID      string `json:"session_id"`
			ConversationID string `json:"conversationId"`
		}
		// Decode stops at the end of the object, so it doesn't need EOF.
		if json.NewDecoder(io.LimitReader(in, payloadMax)).Decode(&payload) != nil {
			found <- ""
			return
		}
		if payload.SessionID != "" {
			found <- payload.SessionID
			return
		}
		found <- payload.ConversationID
	}()
	select {
	case id := <-found:
		return id
	case <-time.After(payloadWait):
		return ""
	}
}
