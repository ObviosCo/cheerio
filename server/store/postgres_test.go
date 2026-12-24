package store

import (
	"bytes"
	"context"
	"errors"
	"fmt"

	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

func testStore(t *testing.T) *Postgres {
	t.Helper()
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set")
	}
	admin, err := pgxpool.New(t.Context(), url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(admin.Close)
	name := fmt.Sprintf("cheerio_test_%d", time.Now().UnixNano())
	schema := pgx.Identifier{name}.Sanitize()
	if _, err := admin.Exec(t.Context(), "CREATE SCHEMA "+schema); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if _, err := admin.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE"); err != nil {
			t.Error(err)
		}
	})
	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		t.Fatal(err)
	}
	cfg.ConnConfig.RuntimeParams["search_path"] = name
	pool, err := pgxpool.NewWithConfig(t.Context(), cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)

	for range 2 {
		if err := Migrate(t.Context(), pool); err != nil {
			t.Fatal(err)
		}
	}
	return NewPostgres(pool)
}

func meetingFixture(uuid string) Meeting {
	return Meeting{
		UUID: uuid, Kind: "meeting", Title: "Synthetic meeting",
		StartedAt: "2026-01-02T03:04:05Z", EndedAt: "2026-01-02T03:20:05Z",
		ParticipantNames: new([]string{"Example attendee"}),
		RoughNotes:       new("synthetic rough phrase"), EnhancedNotes: new("synthetic enhancement"),
		ActionItems: []ActionItem{{Text: "Watch item", IsOwner: new(false), Disposition: "followUp"}},
		Segments:    []Segment{{DisplayLabel: new("Example speaker"), Channel: "them", StartTime: new(0.0), EndTime: new(1.0), Text: new("synthetic delta"), IsOwner: new(false)}},
	}
}

func TestPostgresMeetingOwnershipAndVersions(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	m := meetingFixture("01234567-89AB-CDEF-0123-456789ABCDEF")
	created, err := s.PutMeeting(ctx, ana, m, 0)
	if err != nil || created.Version != 1 || created.Meeting.UUID != m.UUID {
		t.Fatalf("create: %+v %v", created, err)
	}
	duplicate, err := s.PutMeeting(ctx, ana, m, 0)
	if err != nil || duplicate.Version != 1 || duplicate.UpdatedAt != created.UpdatedAt {
		t.Fatalf("duplicate create: %+v %v", duplicate, err)
	}
	for _, other := range []Actor{teammate, otherTeam} {
		if _, err := s.GetMeeting(ctx, other, m.UUID); !errors.Is(err, ErrNotFound) {
			t.Fatalf("unexpected access for nonowner: %v", err)
		}
		if _, err := s.PutMeeting(ctx, other, m, 1); !errors.Is(err, ErrNotFound) {
			t.Fatalf("unexpected update for nonowner: %v", err)
		}
		list, err := s.ListMeetings(ctx, other, "", 0, 30)
		if err != nil || list.Total != 0 || len(list.Meetings) != 0 {
			t.Fatalf("unexpected list for nonowner: %+v %v", list, err)
		}
	}
	for _, query := range []string{"Synthetic meeting", "ATTENDEE", "rough phrase", "enhancement", "DELTA", "example speaker"} {
		list, err := s.ListMeetings(ctx, ana, query, 0, 30)
		if err != nil || list.Total != 1 || len(list.Meetings) != 1 || list.Meetings[0].UUID != m.UUID {
			t.Fatalf("query %q: %+v %v", query, list, err)
		}
	}
	second := meetingFixture("11234567-89AB-CDEF-0123-456789ABCDEF")
	if _, err := s.PutMeeting(ctx, ana, second, 0); err != nil {
		t.Fatal(err)
	}
	page, err := s.ListMeetings(ctx, ana, "", 1, 1)
	if err != nil || page.Total != 2 || len(page.Meetings) != 1 || page.Meetings[0].UUID != second.UUID {
		t.Fatalf("stable paging: %+v %v", page, err)
	}
	page, err = s.ListMeetings(ctx, ana, "", 2, 1)
	if err != nil || page.Total != 2 || len(page.Meetings) != 0 {
		t.Fatalf("empty page must still report total: %+v %v", page, err)
	}

	// Both edits have version 1, but only the first winner can advance it.
	outcomes := make(chan error, 2)
	for _, title := range []string{"First competing edit", "Second competing edit"} {
		go func() {
			next := m
			next.Title = title
			_, err := s.PutMeeting(ctx, ana, next, 1)
			outcomes <- err
		}()
	}
	successes, conflicts := 0, 0
	for range 2 {
		switch err := <-outcomes; {
		case err == nil:
			successes++
		case errors.Is(err, ErrConflict):
			conflicts++
		default:
			t.Fatal(err)
		}
	}
	if successes != 1 || conflicts != 1 {
		t.Fatalf("got %d successful writes and %d conflicts", successes, conflicts)
	}
	stored, err := s.GetMeeting(ctx, ana, m.UUID)
	if err != nil || stored.Version != 2 {
		t.Fatalf("winning version: %+v %v", stored, err)
	}
	retry, err := s.PutMeeting(ctx, ana, stored.Meeting, 1)
	if err != nil || retry.Version != 2 || retry.UpdatedAt != stored.UpdatedAt {
		t.Fatalf("stale but identical retry: %+v %v", retry, err)
	}
	if _, err := s.PutMeeting(ctx, ana, m, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale different retry: %v", err)
	}
}

func TestPostgresVoiceSharingAndWithdrawal(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	first, err := s.PutVoice(ctx, ana, "Example speaker", pcm, nil)
	if err != nil || !first.Mine || first.Duration != 5 || first.ID == "" {
		t.Fatalf("enrollment: %+v %v", first, err)
	}
	voices, err := s.ListVoices(ctx, teammate)
	if err != nil || len(voices) != 1 || voices[0].Mine || voices[0].ID != first.ID {
		t.Fatalf("team list: %+v %v", voices, err)
	}
	voices, err = s.ListVoices(ctx, otherTeam)
	if err != nil || len(voices) != 0 {
		t.Fatalf("cross-team list: %+v %v", voices, err)
	}
	got, err := s.GetVoice(ctx, teammate, first.ID)
	if err != nil || !bytes.Equal(got, pcm) {
		t.Fatalf("team download: length=%d %v", len(got), err)
	}
	if _, err := s.GetVoice(ctx, otherTeam, first.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross-team download: %v", err)
	}
	updated, err := s.PutVoice(ctx, ana, "Example speaker", pcm, nil)
	if err != nil || updated.ID == first.ID {
		t.Fatalf("replacement must rotate identifier: %+v %v", updated, err)
	}
	if _, err := s.GetVoice(ctx, teammate, first.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("old identifier still accessible: %v", err)
	}
	for _, actor := range []Actor{teammate, otherTeam} {
		if err := s.DeleteVoice(ctx, actor); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.GetVoice(ctx, teammate, updated.ID); err != nil {
		t.Fatalf("wrong actor withdrew the enrollment: %v", err)
	}
	if err := s.DeleteVoice(ctx, ana); err != nil {
		t.Fatal(err)
	}
	if _, err := s.GetVoice(ctx, teammate, updated.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("withdrawn identifier still accessible: %v", err)
	}
}
