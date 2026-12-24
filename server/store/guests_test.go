package store

import (
	"bytes"
	"errors"
	"testing"
)

const guestID = "21234567-89AB-CDEF-0123-456789ABCDEF"

func TestPostgresGuestSharingAndRemoval(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	teammate := Actor{Team: "team-a", Subject: "person-b"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	pcm := bytes.Repeat([]byte{0, 1}, 5*16000)

	guest, err := s.PutGuest(ctx, ana, guestID, "Client", 0)
	if err != nil || guest.ID != guestID || guest.Version != 1 || guest.VoiceID != nil {
		t.Fatalf("share: %+v %v", guest, err)
	}
	if retry, err := s.PutGuest(ctx, ana, guestID, "Client", 0); err != nil || retry != guest {
		t.Fatalf("identical retry: %+v %v", retry, err)
	}
	renamed, err := s.PutGuest(ctx, teammate, guestID, "Client Name", 1)
	if err != nil || renamed.Version != 2 {
		t.Fatalf("teammate rename: %+v %v", renamed, err)
	}
	if _, err := s.PutGuest(ctx, ana, guestID, "Old edit", 1); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("stale rename: %v", err)
	}
	if voices, err := s.ListVoices(ctx, teammate); err != nil || len(voices) != 0 {
		t.Fatalf("sharing a name listed a voice: %+v %v", voices, err)
	}
	if _, err := s.PutGuestVoice(ctx, ana, guestID, 1, pcm, nil); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("stale voice: %v", err)
	}
	if _, err := s.PutGuestVoice(ctx, otherTeam, guestID, 2, pcm, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross-team voice: %v", err)
	}
	voiced, err := s.PutGuestVoice(ctx, ana, guestID, 2, pcm, new(guestID))
	if err != nil || voiced.VoiceID == nil {
		t.Fatalf("voice: %+v %v", voiced, err)
	}

	var by, meeting string
	if err := s.pool.QueryRow(ctx, `SELECT voice_confirmed_by, upper(voice_agreed_in::text) FROM cheerio_guests
		WHERE voice_confirmed_at IS NOT NULL`).Scan(&by, &meeting); err != nil || by != ana.Subject || meeting != guestID {
		t.Fatalf("agreement record: %q %q %v", by, meeting, err)
	}

	// Existing apps see the guest as an ordinary team voice.
	voices, err := s.ListVoices(ctx, ana)
	if err != nil || len(voices) != 1 || voices[0].ID != *voiced.VoiceID || voices[0].Name != "Client Name" || voices[0].Mine || voices[0].Duration != 5 {
		t.Fatalf("voice list: %+v %v", voices, err)
	}
	if got, err := s.GetVoice(ctx, teammate, *voiced.VoiceID); err != nil || !bytes.Equal(got, pcm) {
		t.Fatalf("download: length=%d %v", len(got), err)
	}
	if _, err := s.GetVoice(ctx, otherTeam, *voiced.VoiceID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross-team download: %v", err)
	}
	if guests, err := s.ListGuests(ctx, otherTeam); err != nil || len(guests) != 0 {
		t.Fatalf("cross-team list: %+v %v", guests, err)
	}
	for _, remove := range []func() error{
		func() error { return s.DeleteGuestVoice(ctx, otherTeam, guestID) },
		func() error { return s.DeleteGuest(ctx, otherTeam, guestID) },
		func() error { return s.DeleteVoice(ctx, ana) },
	} {
		if err := remove(); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.GetVoice(ctx, teammate, *voiced.VoiceID); err != nil {
		t.Fatalf("wrong request removed the voice: %v", err)
	}

	// Any teammate can remove the voice and keep the name.
	if err := s.DeleteGuestVoice(ctx, teammate, guestID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.GetVoice(ctx, ana, *voiced.VoiceID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("removed voice still accessible: %v", err)
	}
	guests, err := s.ListGuests(ctx, ana)
	if err != nil || len(guests) != 1 || guests[0].VoiceID != nil || guests[0].Version != 4 {
		t.Fatalf("after voice removal: %+v %v", guests, err)
	}
	// Removing again must also stop an upload that was already on its way.
	if err := s.DeleteGuestVoice(ctx, teammate, guestID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.PutGuestVoice(ctx, ana, guestID, 4, pcm, nil); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("pending upload survived removal: %v", err)
	}
	if voiced, err = s.PutGuestVoice(ctx, ana, guestID, 5, pcm, nil); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := s.DeleteGuest(ctx, teammate, guestID); err != nil {
			t.Fatal(err)
		}
	}
	var name *string
	var audio []byte
	if err := s.pool.QueryRow(ctx, "SELECT display_name, pcm FROM cheerio_guests").Scan(&name, &audio); err != nil || name != nil || audio != nil {
		t.Fatalf("removal kept personal data: %v", err)
	}
	if guests, err := s.ListGuests(ctx, ana); err != nil || len(guests) != 0 {
		t.Fatalf("removed guest still listed: %+v %v", guests, err)
	}
	for _, version := range []int64{0, voiced.Version} {
		if _, err := s.PutGuest(ctx, ana, guestID, "Client", version); !errors.Is(err, ErrNotFound) {
			t.Fatalf("old device restored a removed guest: %v", err)
		}
	}
}

func TestPostgresGuestRemovedBeforeTheyArrive(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	otherTeam := Actor{Team: "team-b", Subject: "person-a"}
	if err := s.DeleteGuest(ctx, ana, guestID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.PutGuest(ctx, ana, guestID, "Client", 0); !errors.Is(err, ErrNotFound) {
		t.Fatalf("delayed first share undid the removal: %v", err)
	}
	if _, err := s.PutGuest(ctx, otherTeam, guestID, "Client", 0); err != nil {
		t.Fatalf("removal reached another team: %v", err)
	}
}

func TestPostgresGuestTakesOverTheirIdentity(t *testing.T) {
	s := testStore(t)
	ctx := t.Context()
	ana := Actor{Team: "team-a", Subject: "person-a"}
	client := Actor{Team: "team-a", Subject: "client"}
	if _, err := s.PutGuest(ctx, ana, guestID, "Client", 0); err != nil {
		t.Fatal(err)
	}
	guest, err := s.PutGuestVoice(ctx, ana, guestID, 1, bytes.Repeat([]byte{0, 1}, 5*16000), nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ClaimGuest(ctx, client, guestID, guest.Version); !errors.Is(err, ErrNotFound) {
		t.Fatalf("claim before sharing an identity: %v", err)
	}
	me, err := s.PutPerson(ctx, client, "Chosen name", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ClaimGuest(ctx, client, guestID, 1); !errors.Is(err, ErrPersonConflict) {
		t.Fatalf("stale claim: %v", err)
	}
	// Two of the client's devices can ask at the same moment.
	claims := make(chan error, 8)
	for range cap(claims) {
		go func() { claims <- s.ClaimGuest(ctx, client, guestID, guest.Version) }()
	}
	for range cap(claims) {
		if err := <-claims; err != nil {
			t.Error(err)
		}
	}
	if _, err := s.GetVoice(ctx, ana, *guest.VoiceID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("voice shared by someone else survived: %v", err)
	}
	guests, err := s.ListGuests(ctx, ana)
	if err != nil || len(guests) != 1 || guests[0].Name != "Chosen name" || guests[0].PersonID == nil || *guests[0].PersonID != me.ID {
		t.Fatalf("handover: %+v %v", guests, err)
	}
	// Nobody else can change or claim them now.
	if _, err := s.PutGuest(ctx, ana, guestID, "Client", guests[0].Version); !errors.Is(err, ErrNotFound) {
		t.Fatalf("teammate renamed a signed-in person: %v", err)
	}
	if _, err := s.PutPerson(ctx, ana, "Ana", 0); err != nil {
		t.Fatal(err)
	}
	if err := s.ClaimGuest(ctx, ana, guestID, guests[0].Version); !errors.Is(err, ErrNotFound) {
		t.Fatalf("second claim: %v", err)
	}
	if err := s.DeletePerson(ctx, client); err != nil {
		t.Fatal(err)
	}
	if guests, err := s.ListGuests(ctx, ana); err != nil || len(guests) != 0 {
		t.Fatalf("withdrawn person still listed as a guest: %+v %v", guests, err)
	}
}
