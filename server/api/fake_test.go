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

func (f *fakeRepository) PutVoice(_ context.Context, who store.Actor, name string, pcm []byte) (store.Voice, error) {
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
