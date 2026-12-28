package store

import (
	"errors"
	"testing"
	"time"
)

func TestPostgresMeetingDeletion(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	m := meetingFixture("01234567-89AB-CDEF-0123-456789ABCDEF")
	if _, err := s.PutMeeting(ctx, ana, m, 0); err != nil {
		t.Fatal(err)
	}
	edited := m
	edited.Title = "Edited elsewhere"
	if _, err := s.PutMeeting(ctx, ana, edited, 1); err != nil {
		t.Fatal(err)
	}
	// Someone else's deletion of the same ID is only their own record.
	if err := s.DeleteMeeting(ctx, Actor{Team: "team-b", Subject: "person-a"}, m.UUID, 2); err != nil {
		t.Fatalf("nonowner: %v", err)
	}
	if kept, err := s.GetMeeting(ctx, ana, m.UUID); err != nil || kept.Version != 2 {
		t.Fatalf("nonowner deletion: %+v %v", kept, err)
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
		FROM cheerio_meetings WHERE team='team-a'`).Scan(&erased); err != nil || !erased {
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

func TestPostgresDeletionBeatsLateFirstUpload(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}

	// The deletion arrives first.
	late := meetingFixture("01234567-89AB-CDEF-0123-456789ABCDEF")
	if err := s.DeleteMeeting(ctx, ana, late.UUID, 1); err != nil {
		t.Fatal(err)
	}
	if _, err := s.PutMeeting(ctx, ana, late, 0); !errors.Is(err, ErrConflict) {
		t.Fatalf("late first upload: %v", err)
	}

	// The upload is still in progress when the deletion arrives.
	racing := meetingFixture("11234567-89AB-CDEF-0123-456789ABCDEF")
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `INSERT INTO cheerio_meetings
		(team, owner_subject, uuid, title, started_at, ended_at, content, search_text)
		VALUES ($1, $2, $3::uuid, 'Synthetic', now(), now(), '{}', 'synthetic')`, ana.Team, ana.Subject, racing.UUID); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- s.DeleteMeeting(ctx, ana, racing.UUID, 1) }()
	select {
	case err := <-done:
		t.Fatalf("deletion didn't wait for the upload: %v", err)
	case <-time.After(200 * time.Millisecond):
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	if list, err := s.ListMeetings(ctx, ana, "", 0, 30); err != nil || list.Total != 0 {
		t.Fatalf("a deleted meeting returned: %+v %v", list, err)
	}
	if gone, err := s.ListDeletedMeetings(ctx, ana, 0, 30); err != nil || gone.Total != 2 {
		t.Fatalf("deletions: %+v %v", gone, err)
	}
}
