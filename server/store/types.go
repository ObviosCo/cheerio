package store

import "errors"

var (
	ErrNotFound = errors.New("not found")
	ErrConflict = errors.New("meeting version conflict")
	// ErrPersonConflict means another device changed this person or guest first.
	ErrPersonConflict = errors.New("person version conflict")
	// ErrVoiceprintShared stops an app without voiceprints from putting a
	// recording back in place of one.
	ErrVoiceprintShared = errors.New("this voice is already shared as a voiceprint; update Cheerio to change it")
)

// Actor comes from the host's verified identity.
type Actor struct {
	Team, Subject string
}

// Meeting is the portable CheerioKit MeetingExport. Pointers distinguish
// omitted Swift optional fields and zero values in required input fields.
type Meeting struct {
	UUID             string       `json:"uuid"`
	Title            string       `json:"title"`
	Kind             string       `json:"kind"`
	StartedAt        string       `json:"startedAt"`
	EndedAt          string       `json:"endedAt"`
	ParticipantNames *[]string    `json:"participantNames,omitempty"`
	RoughNotes       *string      `json:"roughNotes"`
	EnhancedNotes    *string      `json:"enhancedNotes,omitempty"`
	ActionItems      []ActionItem `json:"actionItems"`
	Segments         []Segment    `json:"segments"`
}

type ActionItem struct {
	Text        string  `json:"text"`
	Owner       *string `json:"owner,omitempty"`
	IsOwner     *bool   `json:"isOwner"`
	Disposition string  `json:"disposition"`
}

type Segment struct {
	DisplayLabel *string  `json:"displayLabel"`
	Channel      string   `json:"channel"`
	StartTime    *float64 `json:"startTime"`
	EndTime      *float64 `json:"endTime"`
	Text         *string  `json:"text"`
	IsOwner      *bool    `json:"isOwner"`
}

type MeetingRecord struct {
	Meeting   Meeting `json:"meeting"`
	Version   int64   `json:"version"`
	UpdatedAt string  `json:"updatedAt"`
}

type MeetingSummary struct {
	UUID      string `json:"uuid"`
	Title     string `json:"title"`
	StartedAt string `json:"startedAt"`
	EndedAt   string `json:"endedAt,omitempty"`
	Version   int64  `json:"version"`
	UpdatedAt string `json:"updatedAt"`
}

type MeetingList struct {
	Meetings []MeetingSummary `json:"meetings"`
	Total    int64            `json:"total"`
}

// Deletion says that the owner deleted a meeting. Nothing else about it remains.
// Sending the meeting again with this version restores it.
type Deletion struct {
	UUID      string `json:"uuid"`
	Version   int64  `json:"version"`
	DeletedAt string `json:"deletedAt"`
}

type DeletionList struct {
	Deleted []Deletion `json:"deleted"`
	Total   int64      `json:"total"`
}

// Person is how an account identifies itself to its team. VoiceID is set only
// while that account also shares a voice, as a recording or a voiceprint.
type Person struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Version   int64   `json:"version"`
	UpdatedAt string  `json:"updatedAt"`
	Mine      bool    `json:"mine"`
	VoiceID   *string `json:"voiceId,omitempty"`
}

// Guest is someone the team meets who has no account. PersonID is set once
// they have signed in and taken over their own identity.
type Guest struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Version   int64   `json:"version"`
	UpdatedAt string  `json:"updatedAt"`
	VoiceID   *string `json:"voiceId,omitempty"`
	PersonID  *string `json:"personId,omitempty"`
}

type Voice struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	UpdatedAt string  `json:"updatedAt"`
	Duration  float64 `json:"duration"`
	Mine      bool    `json:"mine"`
}

// Voiceprint is a list of numbers that a named model made from a recording.
// It can be compared with others from the same model, but not played back.
// Vector holds little-endian float32 values.
type Voiceprint struct {
	Model  string `json:"model"`
	Vector []byte `json:"vector"`
}

type SharedVoiceprint struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	SharedAt string `json:"sharedAt"`
	Mine     bool   `json:"mine"`
	Voiceprint
}

const PCMBytesPerSecond = 16000 * 2
