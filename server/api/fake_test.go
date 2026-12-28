package api

import (
	"context"
	"reflect"
	"strings"

	"github.com/ObviosCo/cheerio/server/store"
)

const (
	testUUID = "01234567-89AB-CDEF-0123-456789ABCDEF"
	testTime = "2026-01-02T03:04:05Z"
)

type fakeRepository struct {
	meeting store.MeetingRecord
	owner   store.Actor
	voice   store.Voice
	speaker store.Actor
	pcm     []byte
	person  store.Person
	named   store.Actor
	guest   store.Guest
	calls   []string
	agreed  *string
	print   store.Voiceprint
	fail    error
	deleted []store.Deletion
}

func (f *fakeRepository) ListMeetings(_ context.Context, who store.Actor, q string, offset, _ int64) (store.MeetingList, error) {
	found := store.MeetingList{Meetings: []store.MeetingSummary{}}
	if who != f.owner || !strings.Contains(strings.ToLower(f.meeting.Meeting.Title), strings.ToLower(q)) {
		return found, nil
	}
	found.Total = 1
	if offset == 0 {
		m := f.meeting
		found.Meetings = append(found.Meetings, store.MeetingSummary{
			UUID: m.Meeting.UUID, Title: m.Meeting.Title, StartedAt: m.Meeting.StartedAt,
			EndedAt: m.Meeting.EndedAt, Version: m.Version, UpdatedAt: m.UpdatedAt,
		})
	}
	return found, nil
}

func (f *fakeRepository) GetMeeting(_ context.Context, who store.Actor, id string) (store.MeetingRecord, error) {
	if who != f.owner || id != f.meeting.Meeting.UUID {
		return store.MeetingRecord{}, store.ErrNotFound
	}
	return f.meeting, nil
}

func (f *fakeRepository) PutMeeting(_ context.Context, who store.Actor, m store.Meeting, version int64) (store.MeetingRecord, error) {
	if who != f.owner && version != 0 {
		return store.MeetingRecord{}, store.ErrNotFound
	}
	if who == f.owner && reflect.DeepEqual(m, f.meeting.Meeting) {
		return f.meeting, nil
	}
	if f.meeting.Version != version {
		return store.MeetingRecord{}, store.ErrConflict
	}
	f.owner = who
	f.meeting = store.MeetingRecord{Meeting: m, Version: version + 1, UpdatedAt: testTime}
	return f.meeting, nil
}

func (f *fakeRepository) DeleteMeeting(_ context.Context, who store.Actor, id string, version int64) error {
	if who != f.owner || id != f.meeting.Meeting.UUID {
		return store.ErrNotFound
	}
	if version != f.meeting.Version {
		return store.ErrConflict
	}
	f.meeting = store.MeetingRecord{}
	f.deleted = append(f.deleted, store.Deletion{UUID: id, Version: version + 1, DeletedAt: testTime})
	return nil
}

func (f *fakeRepository) ListDeletedMeetings(_ context.Context, who store.Actor, _, _ int64) (store.DeletionList, error) {
	if who != f.owner {
		return store.DeletionList{}, nil
	}
	return store.DeletionList{Deleted: f.deleted, Total: int64(len(f.deleted))}, nil
}

func (f *fakeRepository) ListVoices(_ context.Context, who store.Actor) ([]store.Voice, error) {
	if len(f.pcm) == 0 || who.Team != f.speaker.Team {
		return nil, nil
	}
	v := f.voice
	v.Mine = f.speaker == who
	return []store.Voice{v}, nil
}

func (f *fakeRepository) GetVoice(_ context.Context, who store.Actor, id string) ([]byte, error) {
	if len(f.pcm) == 0 || who.Team != f.speaker.Team || id != f.voice.ID {
		return nil, store.ErrNotFound
	}
	return f.pcm, nil
}

func (f *fakeRepository) PutVoice(_ context.Context, who store.Actor, name string, pcm []byte, personVersion *int64) (store.Voice, error) {
	if f.fail != nil {
		return store.Voice{}, f.fail
	}
	if personVersion != nil && *personVersion != f.person.Version {
		return store.Voice{}, store.ErrPersonConflict
	}
	f.voice = store.Voice{ID: testUUID, Name: name, UpdatedAt: testTime, Duration: float64(len(pcm)) / store.PCMBytesPerSecond, Mine: true}
	f.speaker, f.pcm = who, pcm
	return f.voice, nil
}

func (f *fakeRepository) DeleteVoice(_ context.Context, who store.Actor) error {
	if who == f.speaker {
		f.pcm = nil
	}
	return nil
}

func (f *fakeRepository) ListPeople(_ context.Context, who store.Actor) ([]store.Person, error) {
	if f.person.Name == "" || who.Team != f.named.Team {
		return nil, nil
	}
	p := f.person
	p.Mine = f.named == who
	return []store.Person{p}, nil
}

func (f *fakeRepository) GetPerson(_ context.Context, who store.Actor) (store.Person, error) {
	if who != f.named {
		return store.Person{}, store.ErrNotFound
	}
	return f.person, nil
}

func (f *fakeRepository) PutPerson(_ context.Context, who store.Actor, name string, version int64) (store.Person, error) {
	if f.person.Version != version {
		return store.Person{}, store.ErrPersonConflict
	}
	f.named = who
	f.person = store.Person{ID: testUUID, Name: name, Version: version + 1, UpdatedAt: testTime, Mine: true}
	return f.person, nil
}

func (f *fakeRepository) DeletePerson(_ context.Context, who store.Actor) error {
	if who == f.named {
		f.person = store.Person{}
	}
	return nil
}

func (f *fakeRepository) ListGuests(context.Context, store.Actor) ([]store.Guest, error) {
	if f.guest.ID == "" {
		return nil, nil
	}
	return []store.Guest{f.guest}, nil
}

func (f *fakeRepository) PutGuest(_ context.Context, _ store.Actor, id, name string, version int64) (store.Guest, error) {
	f.guest = store.Guest{ID: id, Name: name, Version: version + 1, UpdatedAt: testTime}
	return f.guest, nil
}

func (f *fakeRepository) PutGuestVoice(_ context.Context, _ store.Actor, id string, version int64, _ []byte, agreedIn *string) (store.Guest, error) {
	f.guest.Version, f.guest.VoiceID, f.agreed = version+1, &id, agreedIn
	return f.guest, nil
}

func (f *fakeRepository) DeleteGuestVoice(_ context.Context, _ store.Actor, id string) error {
	f.calls = append(f.calls, "voice "+id)
	return nil
}

func (f *fakeRepository) DeleteGuest(_ context.Context, _ store.Actor, id string) error {
	f.calls = append(f.calls, "guest "+id)
	return nil
}

func (f *fakeRepository) ClaimGuest(_ context.Context, _ store.Actor, id string, _ int64) error {
	f.calls = append(f.calls, "claim "+id)
	return nil
}

func (f *fakeRepository) ListVoiceprints(context.Context, store.Actor) ([]store.SharedVoiceprint, error) {
	if f.print.Model == "" {
		return nil, nil
	}
	return []store.SharedVoiceprint{{ID: testUUID, Name: "Example", SharedAt: testTime, Mine: true, Voiceprint: f.print}}, nil
}

func (f *fakeRepository) PutVoiceprint(_ context.Context, _ store.Actor, print store.Voiceprint, _ int64) (store.SharedVoiceprint, error) {
	f.calls, f.print = append(f.calls, "print"), print
	return store.SharedVoiceprint{ID: testUUID, Voiceprint: print}, nil
}

func (f *fakeRepository) ReplaceVoice(_ context.Context, _ store.Actor, id string, print store.Voiceprint) (store.SharedVoiceprint, error) {
	f.calls, f.print = append(f.calls, "replace "+id), print
	return store.SharedVoiceprint{ID: id, Voiceprint: print}, nil
}

func (f *fakeRepository) PutGuestVoiceprint(_ context.Context, _ store.Actor, id string, _ int64, _ store.Voiceprint, agreedIn *string) (store.Guest, error) {
	f.calls, f.agreed = append(f.calls, "guest print "+id), agreedIn
	return f.guest, nil
}

func (f *fakeRepository) ConvertGuestVoice(_ context.Context, _ store.Actor, _, voice string, _ store.Voiceprint) (store.Guest, error) {
	f.calls = append(f.calls, "convert "+voice)
	return f.guest, nil
}
