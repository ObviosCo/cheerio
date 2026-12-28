package store

import (
	"errors"
	"testing"
)

func TestPostgresMeetingDeletion(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	m := meetingFixture("01234567-89AB-CDEF-0123-456789ABCDEF")
	if err := s.DeleteMeeting(ctx, ana, m.UUID, 1); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing meeting: %v", err)
	}
	if _, err := s.PutMeeting(ctx, ana, m, 0); err != nil {
		t.Fatal(err)
	}
	edited := m
	edited.Title = "Edited elsewhere"
	if _, err := s.PutMeeting(ctx, ana, edited, 1); err != nil {
		t.Fatal(err)
	}
	for _, other := range []Actor{{Team: "team-a", Subject: "person-b"}, {Team: "team-b", Subject: "person-a"}} {
		if err := s.DeleteMeeting(ctx, other, m.UUID, 2); !errors.Is(err, ErrNotFound) {
			t.Fatalf("nonowner: %v", err)
		}
	}
	// An edit that the deleting device never saw survives.
	if err := s.DeleteMeeting(ctx, ana, m.UUID, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale delete: %v", err)
	}
	for range 2 {
		if err := s.DeleteMeeting(ctx, ana, m.UUID, 2); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.GetMeeting(ctx, ana, m.UUID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("deleted meeting is still readable: %v", err)
	}
	for _, query := range []string{"", "synthetic"} {
		if list, err := s.ListMeetings(ctx, ana, query, 0, 30); err != nil || list.Total != 0 || len(list.Meetings) != 0 {
			t.Fatalf("deleted meeting is still listed: %+v %v", list, err)
		}
	}
	var erased bool
	if err := s.pool.QueryRow(ctx, `SELECT num_nulls(title, started_at, ended_at, content, search_text) = 5
		FROM cheerio_meetings`).Scan(&erased); err != nil || !erased {
		t.Fatalf("text remains after deletion: %v", err)
	}
	gone, err := s.ListDeletedMeetings(ctx, ana, 0, 30)
	if err != nil || gone.Total != 1 || len(gone.Deleted) != 1 || gone.Deleted[0].UUID != m.UUID || gone.Deleted[0].Version != 3 {
		t.Fatalf("deletions: %+v %v", gone, err)
	}
	if other, err := s.ListDeletedMeetings(ctx, Actor{Team: "team-a", Subject: "person-b"}, 0, 30); err != nil || other.Total != 0 {
		t.Fatalf("nonowner deletions: %+v %v", other, err)
	}

	// Neither a delayed first upload nor an old edit brings it back.
	for _, version := range []int64{0, 1, 2} {
		if _, err := s.PutMeeting(ctx, ana, edited, version); !errors.Is(err, ErrConflict) {
			t.Fatalf("version %d after deletion: %v", version, err)
		}
	}
	restored, err := s.PutMeeting(ctx, ana, m, 3)
	if err != nil || restored.Version != 4 || restored.Meeting.Title != m.Title {
		t.Fatalf("restore: %+v %v", restored, err)
	}
	if gone, err := s.ListDeletedMeetings(ctx, ana, 0, 30); err != nil || gone.Total != 0 {
		t.Fatalf("restored meeting still counts as deleted: %+v %v", gone, err)
	}
	// A repeat of the old request can't undo the restore.
	if err := s.DeleteMeeting(ctx, ana, m.UUID, 2); !errors.Is(err, ErrConflict) {
		t.Fatalf("delayed delete: %v", err)
	}
}
