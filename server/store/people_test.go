package store

import (
	"bytes"
	"errors"
	"testing"
)

func TestPostgresPeopleOwnershipAndVersions(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}

	if _, err := s.PutPerson(ctx, ana, "Ana", 1); !errors.Is(err, ErrNotFound) {
		t.Fatalf("rename before sharing: %v", err)
	}
	first, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil || first.Version != 1 || !first.Mine || first.ID == "" || first.VoiceID != nil {
		t.Fatalf("share: %+v %v", first, err)
	}
	if retry, err := s.PutPerson(ctx, ana, "Ana", 0); err != nil || retry != first {
		t.Fatalf("identical retry: %+v %v", retry, err)
	}
	if _, err := s.PutPerson(ctx, ana, "Second device", 0); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("second device replaced the name without its version: %v", err)
	}

	// The same name on another account is another person.
	same, err := s.PutPerson(ctx, teammate, "Ana", 0)
	if err != nil || same.ID == first.ID {
		t.Fatalf("matching names merged: %+v %v", same, err)
	}
	if err := s.DeletePerson(ctx, teammate); err != nil {
		t.Fatal(err)
	}
	people, err := s.ListPeople(ctx, teammate)
	if err != nil || len(people) != 1 || people[0].ID != first.ID || people[0].Mine {
		t.Fatalf("team list: %+v %v", people, err)
	}
	if people, err = s.ListPeople(ctx, otherTeam); err != nil || len(people) != 0 {
		t.Fatalf("cross-team list: %+v %v", people, err)
	}

	// Two devices edit version 1. Only one can win.
	outcomes := make(chan error, 2)
	for _, name := range []string{"Ana from Mac", "Ana from iPhone"} {
		go func() {
			_, err := s.PutPerson(ctx, ana, name, 1)
			outcomes <- err
		}()
	}
	a, b := <-outcomes, <-outcomes
	if (a == nil) == (b == nil) || !errors.Is(errors.Join(a, b), ErrPersonConflict) {
		t.Fatalf("competing renames: %v, %v", a, b)
	}
}

func TestPostgresWithdrawnPersonRejectsOldDevices(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	first, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.PutVoice(ctx, ana, "Typed name", bytes.Repeat([]byte{0, 1}, 5*16000), nil); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := s.DeletePerson(ctx, ana); err != nil {
			t.Fatal(err)
		}
	}
	var kept *string
	if err := s.pool.QueryRow(ctx, "SELECT display_name FROM cheerio_people").Scan(&kept); err != nil || kept != nil {
		t.Fatalf("withdrawal kept the name: %v", err)
	}
	if voices, err := s.ListVoices(ctx, ana); err != nil || len(voices) != 0 {
		t.Fatalf("withdrawal kept the voice: %+v %v", voices, err)
	}
	// A lost response makes the first device retry its original request.
	for _, version := range []int64{0, first.Version} {
		if _, err := s.PutPerson(ctx, ana, "Ana", version); !errors.Is(err, ErrPersonConflict) {
			t.Fatalf("version %d restored a withdrawn identity: %v", version, err)
		}
	}
	withdrawn, err := s.GetPerson(ctx, ana)
	if err != nil || withdrawn.Name != "" || withdrawn.Version <= first.Version {
		t.Fatalf("own withdrawn record: %+v %v", withdrawn, err)
	}
	again, err := s.PutPerson(ctx, ana, "Ana", withdrawn.Version)
	if err != nil || again.ID != first.ID || again.Name != "Ana" {
		t.Fatalf("sharing again: %+v %v", again, err)
	}

	// Withdrawing before the first request arrives stops that request too.
	late := Actor{Team: "team-a", Subject: "late"}
	if _, err := s.GetPerson(ctx, late); !errors.Is(err, ErrNotFound) {
		t.Fatalf("never shared: %v", err)
	}
	if err := s.DeletePerson(ctx, late); err != nil {
		t.Fatal(err)
	}
	if _, err := s.PutPerson(ctx, late, "Late", 0); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("delayed first share: %v", err)
	}
}

func TestPostgresPersonNamesTheirVoice(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	// Existing apps share a voice alone and keep their typed name.
	voice, err := s.PutVoice(ctx, ana, "Typed name", pcm, nil)
	if err != nil || voice.Name != "Typed name" {
		t.Fatalf("voice alone: %+v %v", voice, err)
	}
	person, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil || person.VoiceID == nil || *person.VoiceID != voice.ID {
		t.Fatalf("person with voice: %+v %v", person, err)
	}
	voices, err := s.ListVoices(ctx, teammate)
	if err != nil || len(voices) != 1 || voices[0].Name != "Ana" {
		t.Fatalf("existing apps must see the shared name: %+v %v", voices, err)
	}
	if voice, err = s.PutVoice(ctx, ana, "Typed again", pcm, nil); err != nil || voice.Name != "Ana" {
		t.Fatalf("a new sample changed the shared name: %+v %v", voice, err)
	}
	if err := s.DeleteVoice(ctx, ana); err != nil {
		t.Fatal(err)
	}
	people, err := s.ListPeople(ctx, teammate)
	if err != nil || len(people) != 1 || people[0].Name != "Ana" || people[0].VoiceID != nil {
		t.Fatalf("withdrawing a voice must keep the name: %+v %v", people, err)
	}
}

func TestPostgresWithdrawalStopsPendingVoice(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	if _, err := s.PutVoice(ctx, ana, "Ana", pcm, new(int64(1))); !errors.Is(err, ErrNotFound) {
		t.Fatalf("voice for an identity that was never shared: %v", err)
	}
	person, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, withdraw := range []func() error{
		func() error { return s.DeleteVoice(ctx, ana) },
		func() error { return s.DeletePerson(ctx, ana) },
	} {
		if _, err := s.PutVoice(ctx, ana, "Ana", pcm, &person.Version); err != nil {
			t.Fatal(err)
		}
		if err := withdraw(); err != nil {
			t.Fatal(err)
		}
		if _, err := s.PutVoice(ctx, ana, "Ana", pcm, &person.Version); !errors.Is(err, ErrPersonConflict) {
			t.Fatalf("pending upload survived withdrawal: %v", err)
		}
		if voices, err := s.ListVoices(ctx, ana); err != nil || len(voices) != 0 {
			t.Fatalf("withdrawn voice is listed: %+v %v", voices, err)
		}
		if person, err = s.GetPerson(ctx, ana); err != nil {
			t.Fatal(err)
		}
	}
	// Even the current version cannot attach a voice to a withdrawn identity.
	if _, err := s.PutVoice(ctx, ana, "Ana", pcm, &person.Version); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("voice without a shared identity: %v", err)
	}
}
