package remind

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ramsrib/later/internal/store"
)

func dueQueue(t *testing.T) *store.Store {
	t.Helper()
	t.Setenv("LATER_STORE", filepath.Join(t.TempDir(), "items.jsonl"))
	queue, err := store.Open(true)
	if err != nil {
		t.Fatal(err)
	}
	return queue
}

var dueNow = time.Date(2026, 12, 23, 12, 0, 0, 0, time.UTC)

func render(due []store.Item, session string, queue *store.Store, now time.Time) string {
	a := &app{now: func() time.Time { return now }}
	var buf bytes.Buffer
	a.writeDue(&buf, due, session, queue)
	return buf.String()
}

func reminder(id string, overdue time.Duration) store.Item {
	return store.Item{ID: id, Subject: "about " + id, Scope: "global", By: "claude", NotBefore: dueNow.Add(-overdue)}
}

func before(t *testing.T, out string, ids ...string) {
	t.Helper()
	last := -1
	for _, id := range ids {
		at := strings.Index(out, id)
		if at < 0 || at < last {
			t.Fatalf("want %v in that order, got:\n%s", ids, out)
		}
		last = at
	}
}

// The bug this order exists for: a job files an alert every few minutes, and
// three fresh alerts hid every reminder a session had left.
func TestAlertsNeverTakeANamedLine(t *testing.T) {
	due := []store.Item{reminder("year-end", 3*24*time.Hour)}
	for i := range 6 {
		alert := reminder(fmt.Sprintf("load-%d", i), time.Duration(i+1)*time.Minute)
		alert.Alert, alert.By = true, "shell"
		due = append(due, alert)
	}
	out := render(due, "", dueQueue(t), dueNow)
	before(t, out, "year-end", "6 alerts from background jobs: load-0, load-1, load-2, load-3, +2 more")
	if strings.Contains(out, "about load-") {
		t.Fatalf("an alert got its own line:\n%s", out)
	}
	if !strings.Contains(out, "[later] 7 due:") {
		t.Fatalf("header should count everything:\n%s", out)
	}
}

func TestOwnSessionFirstEvenWhenStale(t *testing.T) {
	mine := reminder("mine", 40*24*time.Hour)
	mine.Session = "s-1"
	due := []store.Item{mine, reminder("a", time.Minute), reminder("b", 2*time.Minute), reminder("c", 3*time.Minute)}
	out := render(due, "s-1", dueQueue(t), dueNow)
	before(t, out, "mine", "(set by this session)", "about a", "about b", "1 more waiting", "about c")
	// Another session sees it only in its turn, with no claim to it.
	other := render(due, "s-2", dueQueue(t), dueNow)
	before(t, other, "about a", "about b", "about c", "1 more waiting", "about mine")
	if strings.Contains(other, "set by this session") {
		t.Fatalf("claimed another session's reminder:\n%s", other)
	}
}

func TestEveryWaitingReminderIsNamedInTurn(t *testing.T) {
	queue := dueQueue(t)
	var due []store.Item
	for i := range 3 {
		due = append(due, reminder(fmt.Sprintf("new-%d", i), time.Duration(i+1)*time.Minute))
	}
	want := map[string]bool{"over-0": true, "over-1": true}
	for i := range 2 { // fresh, but crowded out of the named lines
		due = append(due, reminder(fmt.Sprintf("over-%d", i), time.Duration(i+1)*time.Hour))
	}
	for i := range 5 {
		id := fmt.Sprintf("rotten-%d", i)
		want[id] = true
		due = append(due, reminder(id, time.Duration(20+i)*24*time.Hour))
	}
	seen := map[string]int{}
	for prompt := range 2 * len(want) {
		out := render(due, "", queue, dueNow.Add(time.Duration(prompt)*time.Second))
		for id := range want {
			if strings.Contains(out, "about "+id) {
				seen[id]++
			}
		}
	}
	for id := range want {
		if seen[id] != 2 {
			t.Fatalf("%s named %d times in two rounds, want 2 (all: %v)", id, seen[id], seen)
		}
	}
}

func TestRotationSurvivesACorruptOrUnwritableRecord(t *testing.T) {
	queue := dueQueue(t)
	dir := filepath.Dir(queue.Path())
	due := []store.Item{reminder("old-a", 20*24*time.Hour), reminder("old-b", 21*24*time.Hour)}
	for _, junk := range []string{"{not json", "null", "[]"} {
		if err := os.WriteFile(filepath.Join(dir, "shown.json"), []byte(junk), 0o600); err != nil {
			t.Fatal(err)
		}
		if out := render(due, "", queue, dueNow); !strings.Contains(out, "about old-") {
			t.Fatalf("record %q: nothing shown:\n%s", junk, out)
		}
	}
	if os.Getuid() == 0 {
		t.Skip("root ignores directory permissions")
	}
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(dir, 0o700) //nolint:errcheck
	first := render(due, "", queue, dueNow)
	second := render(due, "", queue, dueNow.Add(time.Minute))
	if first == second {
		t.Fatalf("read-only store: the line stuck on one item:\n%s", first)
	}
}

func TestAlertFlagAndEnvironment(t *testing.T) {
	queue := dueQueue(t)
	clearAgentEnv(t)
	t.Setenv("LATER_ALERT", "")
	if err := runCmd(t, queue, "add", addArgs("plain", "p")...); err != nil {
		t.Fatal(err)
	}
	if err := runCmd(t, queue, "add", addArgs("flagged", "f", "--alert")...); err != nil {
		t.Fatal(err)
	}
	t.Setenv("LATER_ALERT", "1")
	if err := runCmd(t, queue, "add", addArgs("from-env", "e")...); err != nil {
		t.Fatal(err)
	}
	if err := runCmd(t, queue, "add", addArgs("opted-out", "o", "--alert=false")...); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]bool{"plain": false, "flagged": true, "from-env": true, "opted-out": false} {
		if got := onlyItem(t, queue, id).Alert; got != want {
			t.Errorf("%s: alert = %v, want %v", id, got, want)
		}
	}
	b, err := os.ReadFile(queue.Path())
	if err != nil {
		t.Fatal(err)
	}
	if n := strings.Count(string(b), `"alert":true`); n != 2 {
		t.Errorf("stored alert key %d times, want 2:\n%s", n, b)
	}
}

// pipe returns a read end holding payload; open leaves the write end unclosed,
// as a caller that never sends EOF would.
func pipe(t *testing.T, payload string, open bool) *os.File {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.WriteString(payload); err != nil {
		t.Fatal(err)
	}
	if open {
		t.Cleanup(func() { w.Close() })
	} else {
		w.Close()
	}
	t.Cleanup(func() { r.Close() })
	return r
}

func TestCurrentSession(t *testing.T) {
	clearAgentEnv(t)
	t.Setenv("CLAUDE_CODE_SESSION_ID", "inherited")
	cases := []struct {
		name    string
		payload string
		open    bool
		hook    bool
		want    string
	}{
		{"claude and codex payload", `{"session_id":"s-1","prompt":"hi"}`, false, true, "s-1"},
		{"agy payload", `{"conversationId":"a-1"}`, false, true, "a-1"},
		{"payload without EOF", `{"session_id":"s-1"}`, true, true, "s-1"},
		{"silent open pipe falls back", "", true, true, "inherited"},
		{"empty stdin falls back", "", false, true, "inherited"},
		{"junk falls back", "hello", false, true, "inherited"},
		{"manual check leaves stdin alone", `{"session_id":"s-1"}`, false, false, "inherited"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			a := &app{stdin: pipe(t, tc.payload, tc.open)}
			start := time.Now()
			if got := a.currentSession(tc.hook); got != tc.want {
				t.Fatalf("session = %q, want %q", got, tc.want)
			}
			if took := time.Since(start); took > 2*time.Second {
				t.Fatalf("took %s; a silent caller must not hang the prompt", took)
			}
		})
	}
}
