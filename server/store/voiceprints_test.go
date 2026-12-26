package store

import (
	"bytes"
	"errors"
	"reflect"
	"testing"
	"time"
)

func testPrint(model string, seed byte) Voiceprint {
	return Voiceprint{Model: model, Vector: bytes.Repeat([]byte{seed, 0, 0, 63}, 256)}
}

func recordings(t *testing.T, s *Postgres) (count int) {
	t.Helper()
	if err := s.pool.QueryRow(t.Context(), `SELECT (SELECT count(pcm) FROM cheerio_voices) + (SELECT count(pcm) FROM cheerio_guests)`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	return count
}

func TestPostgresOwnVoiceprint(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	first, second := testPrint("model-1", 1), testPrint("model-2", 2)

	if _, err := s.PutVoiceprint(ctx, ana, first, 1); !errors.Is(err, ErrNotFound) {
		t.Fatalf("voiceprint for an identity that was never shared: %v", err)
	}
	person, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil {
		t.Fatal(err)
	}
	recording, err := s.PutVoice(ctx, ana, "Ana", pcm, &person.Version)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := s.PutVoiceprint(ctx, ana, first, person.Version)
	if err != nil || shared.Name != "Ana" || !shared.Mine || shared.ID == recording.ID || !reflect.DeepEqual(shared.Voiceprint, first) {
		t.Fatalf("share: %+v %v", shared, err)
	}
	if n := recordings(t, s); n != 0 {
		t.Fatal("the recording outlived the voiceprint")
	}

	// Apps without voiceprints see a withdrawn recording and can't bring it back.
	if voices, err := s.ListVoices(ctx, teammate); err != nil || len(voices) != 0 {
		t.Fatalf("recordings: %+v %v", voices, err)
	}
	for _, id := range []string{recording.ID, shared.ID} {
		if _, err := s.GetVoice(ctx, teammate, id); !errors.Is(err, ErrNotFound) {
			t.Fatalf("download: %v", err)
		}
	}
	for _, version := range []*int64{nil, &person.Version} {
		if _, err := s.PutVoice(ctx, ana, "Ana", pcm, version); !errors.Is(err, ErrVoiceprintShared) {
			t.Fatalf("recording replaced a voiceprint: %v", err)
		}
	}

	prints, err := s.ListVoiceprints(ctx, teammate)
	if err != nil || len(prints) != 1 || prints[0].Mine || prints[0].ID != shared.ID || !reflect.DeepEqual(prints[0].Voiceprint, first) {
		t.Fatalf("team list: %+v %v", prints, err)
	}
	if people, err := s.ListPeople(ctx, teammate); err != nil || people[0].VoiceID == nil || *people[0].VoiceID != shared.ID {
		t.Fatalf("person lost their voice: %+v %v", people, err)
	}
	if prints, err := s.ListVoiceprints(ctx, otherTeam); err != nil || len(prints) != 0 {
		t.Fatalf("cross-team list: %+v %v", prints, err)
	}
	for _, who := range []Actor{teammate, otherTeam} {
		if _, err := s.ReplaceVoice(ctx, who, shared.ID, second); !errors.Is(err, ErrPersonConflict) {
			t.Fatalf("replaced someone else's voice: %v", err)
		}
	}
	// A better model later replaces the voiceprint under the same consent.
	updated, err := s.ReplaceVoice(ctx, ana, shared.ID, second)
	if err != nil || updated.ID != shared.ID || updated.SharedAt != shared.SharedAt || !reflect.DeepEqual(updated.Voiceprint, second) {
		t.Fatalf("new model: %+v %v", updated, err)
	}

	for _, withdraw := range []func() error{
		func() error { return s.DeleteVoice(ctx, ana) },
		func() error { return s.DeletePerson(ctx, ana) },
	} {
		if err := withdraw(); err != nil {
			t.Fatal(err)
		}
		if prints, err := s.ListVoiceprints(ctx, ana); err != nil || len(prints) != 0 {
			t.Fatalf("withdrawn voiceprint still listed: %+v %v", prints, err)
		}
		if _, err := s.PutVoiceprint(ctx, ana, first, person.Version); !errors.Is(err, ErrPersonConflict) {
			t.Fatalf("pending upload survived withdrawal: %v", err)
		}
		if _, err := s.ReplaceVoice(ctx, ana, shared.ID, first); !errors.Is(err, ErrPersonConflict) {
			t.Fatalf("pending conversion survived withdrawal: %v", err)
		}
		if person, err = s.GetPerson(ctx, ana); err != nil {
			t.Fatal(err)
		}
		if person.Name != "" {
			if shared, err = s.PutVoiceprint(ctx, ana, first, person.Version); err != nil {
				t.Fatal(err)
			}
		}
	}
	if _, err := s.PutVoiceprint(ctx, ana, first, person.Version); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("voiceprint without a shared identity: %v", err)
	}
}

// Older apps can share a voice without an identity, so converting must not need one.
func TestPostgresConvertsOwnRecording(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	voice, err := s.PutVoice(ctx, ana, "Typed name", bytes.Repeat([]byte{0, 1}, 5*16000), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.pool.Exec(ctx, "UPDATE cheerio_voices SET consented_at='2026-01-02T03:04:05Z'"); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		shared, err := s.ReplaceVoice(ctx, ana, voice.ID, testPrint("model-1", 1))
		if err != nil || shared.ID != voice.ID || shared.Name != "Typed name" || shared.SharedAt != "2026-01-02T03:04:05Z" {
			t.Fatalf("convert: %+v %v", shared, err)
		}
	}
	if n := recordings(t, s); n != 0 {
		t.Fatal("the recording outlived the voiceprint")
	}
}

func TestPostgresGuestVoiceprint(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	first, second := testPrint("model-1", 1), testPrint("model-1", 2)
	agreement := func(by, at, meeting string) {
		t.Helper()
		var gotBy, gotMeeting string
		var same bool
		if err := s.pool.QueryRow(ctx, `SELECT voice_confirmed_by, coalesce(upper(voice_agreed_in::text), ''),
			voice_confirmed_at=$1::timestamptz FROM cheerio_guests WHERE team='team-a'`, at).Scan(&gotBy, &gotMeeting, &same); err != nil {
			t.Fatal(err)
		}
		if gotBy != by || gotMeeting != meeting || same != (at == "2026-01-02T03:04:05Z") {
			t.Fatalf("agreement: by %q in %q, same time %t", gotBy, gotMeeting, same)
		}
	}

	if _, err := s.PutGuest(ctx, ana, guestID, "Client", 0); err != nil {
		t.Fatal(err)
	}
	guest, err := s.PutGuestVoice(ctx, ana, guestID, 1, pcm, new(guestID))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.pool.Exec(ctx, "UPDATE cheerio_guests SET voice_confirmed_at='2026-01-02T03:04:05Z'"); err != nil {
		t.Fatal(err)
	}

	if _, err := s.ConvertGuestVoice(ctx, otherTeam, guestID, *guest.VoiceID, first); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross-team conversion: %v", err)
	}
	if _, err := s.ConvertGuestVoice(ctx, teammate, guestID, guestID, first); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("converted an old recording: %v", err)
	}
	if recordings(t, s) != 1 {
		t.Fatal("a refused conversion deleted the recording")
	}
	converted, err := s.ConvertGuestVoice(ctx, teammate, guestID, *guest.VoiceID, first)
	if err != nil || *converted.VoiceID != *guest.VoiceID || converted.Version != guest.Version+1 || recordings(t, s) != 0 {
		t.Fatalf("convert: %+v %v", converted, err)
	}
	agreement(ana.Subject, "2026-01-02T03:04:05Z", guestID)
	if retry, err := s.ConvertGuestVoice(ctx, teammate, guestID, *guest.VoiceID, first); err != nil || retry.Version != converted.Version {
		t.Fatalf("identical retry: %+v %v", retry, err)
	}
	if _, err := s.ConvertGuestVoice(ctx, ana, guestID, *guest.VoiceID, second); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("second device converted again: %v", err)
	}
	if voices, err := s.ListVoices(ctx, ana); err != nil || len(voices) != 0 {
		t.Fatalf("recordings: %+v %v", voices, err)
	}
	if _, err := s.GetVoice(ctx, ana, *guest.VoiceID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("download: %v", err)
	}
	if _, err := s.PutGuestVoice(ctx, ana, guestID, converted.Version, pcm, nil); !errors.Is(err, ErrVoiceprintShared) {
		t.Fatalf("recording replaced a voiceprint: %v", err)
	}
	prints, err := s.ListVoiceprints(ctx, ana)
	if err != nil || len(prints) != 1 || prints[0].Name != "Client" || prints[0].Mine || !reflect.DeepEqual(prints[0].Voiceprint, first) {
		t.Fatalf("list: %+v %v", prints, err)
	}

	// A new voiceprint needs, and records, a new confirmation.
	if _, err := s.PutGuestVoiceprint(ctx, teammate, guestID, guest.Version, second, nil); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("stale voiceprint: %v", err)
	}
	replaced, err := s.PutGuestVoiceprint(ctx, teammate, guestID, converted.Version, second, nil)
	if err != nil || *replaced.VoiceID == *guest.VoiceID {
		t.Fatalf("replace: %+v %v", replaced, err)
	}
	agreement(teammate.Subject, "2026-01-03T00:00:00Z", "")

	if err := s.DeleteGuestVoice(ctx, ana, guestID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ConvertGuestVoice(ctx, ana, guestID, *replaced.VoiceID, second); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("conversion after removal: %v", err)
	}
	client := Actor{Team: "team-a", Subject: "client"}
	if _, err := s.PutPerson(ctx, client, "Chosen name", 0); err != nil {
		t.Fatal(err)
	}
	latest, err := s.PutGuestVoiceprint(ctx, ana, guestID, replaced.Version+1, first, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ClaimGuest(ctx, client, guestID, latest.Version); err != nil {
		t.Fatal(err)
	}
	var left int
	if err := s.pool.QueryRow(ctx, "SELECT num_nonnulls(voiceprint, voiceprint_model, voice_id) FROM cheerio_guests").Scan(&left); err != nil || left != 0 {
		t.Fatalf("claiming kept the voiceprint: %d %v", left, err)
	}
}

func TestPostgresVoiceprintMigrationKeepsRecordings(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)
	ana := Actor{Team: "team-a", Subject: "person-a"}
	if _, err := s.pool.Exec(ctx, "DROP TABLE cheerio_voices, cheerio_guests, cheerio_people, cheerio_meetings, cheerio_identity"); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"0001_cheerio", "0002_people", "0003_guests"} {
		sql, err := Migrations.ReadFile("migrations/" + name + ".sql")
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.pool.Exec(ctx, string(sql)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.pool.Exec(ctx, `INSERT INTO cheerio_voices (team, owner_subject, display_name, pcm) VALUES ('team-a', 'person-a', 'Ana', $1)`, pcm); err != nil {
		t.Fatal(err)
	}
	if _, err := s.pool.Exec(ctx, `INSERT INTO cheerio_guests (team, id, display_name, voice_id, pcm, voice_confirmed_by, voice_confirmed_at)
		VALUES ('team-a', $1, 'Client', gen_random_uuid(), $2, 'person-a', now())`, guestID, pcm); err != nil {
		t.Fatal(err)
	}
	if _, err := s.pool.Exec(ctx, "DELETE FROM cheerio_schema_migrations WHERE filename LIKE '%/0004_%'"); err != nil {
		t.Fatal(err)
	}
	if err := Migrate(ctx, s.pool); err != nil {
		t.Fatal(err)
	}
	voices, err := s.ListVoices(ctx, ana)
	if err != nil || len(voices) != 2 {
		t.Fatalf("existing recordings: %+v %v", voices, err)
	}
	for _, voice := range voices {
		if got, err := s.GetVoice(ctx, ana, voice.ID); err != nil || !bytes.Equal(got, pcm) {
			t.Fatalf("download: length=%d %v", len(got), err)
		}
	}
}

// An upload can already be waiting on the database when a withdrawal commits.
func TestPostgresWithdrawalStopsWaitingVoiceprint(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	print := testPrint("model-1", 1)
	person, err := s.PutPerson(ctx, ana, "Ana", 0)
	if err != nil {
		t.Fatal(err)
	}
	for name, upload := range map[string]func(string) error{
		"share": func(string) error {
			_, err := s.PutVoiceprint(ctx, ana, print, person.Version)
			return err
		},
		"convert": func(id string) error {
			_, err := s.ReplaceVoice(ctx, ana, id, print)
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			voice, err := s.PutVoice(ctx, ana, "Ana", bytes.Repeat([]byte{0, 1}, 5*16000), nil)
			if err != nil {
				t.Fatal(err)
			}
			if person, err = s.GetPerson(ctx, ana); err != nil {
				t.Fatal(err)
			}
			// Hold the withdrawal open after its writes, before it commits.
			withdrawal, err := s.pool.Begin(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer withdrawal.Rollback(ctx)
			if err := withdrawVoice(ctx, withdrawal, ana); err != nil {
				t.Fatal(err)
			}
			result := make(chan error, 1)
			go func() { result <- upload(voice.ID) }()
			holder := withdrawal.Conn().PgConn().PID()
			for waiting := false; !waiting; time.Sleep(5 * time.Millisecond) {
				select {
				case err := <-result:
					t.Fatalf("upload did not wait for the withdrawal: %v", err)
				default:
				}
				if err := s.pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pg_stat_activity
					WHERE $1::int = ANY (pg_blocking_pids(pid)))`, int32(holder)).Scan(&waiting); err != nil {
					t.Fatal(err)
				}
			}
			if err := withdrawal.Commit(ctx); err != nil {
				t.Fatal(err)
			}
			if err := <-result; !errors.Is(err, ErrPersonConflict) {
				t.Fatalf("waiting upload survived withdrawal: %v", err)
			}
			var stored int
			if err := s.pool.QueryRow(ctx, "SELECT count(*) FROM cheerio_voices").Scan(&stored); err != nil || stored != 0 {
				t.Fatalf("a voice is still stored: %d %v", stored, err)
			}
		})
	}
}
