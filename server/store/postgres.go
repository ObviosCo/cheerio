// Package store persists private meeting exports and team voice enrollments.
package store

import (
	"context"
	"embed"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed migrations/*.sql
var Migrations embed.FS

type Postgres struct {
	pool *pgxpool.Pool
}

func NewPostgres(pool *pgxpool.Pool) *Postgres { return &Postgres{pool: pool} }

const DateLayout = "2006-01-02T15:04:05Z"

func date(t time.Time) string { return t.UTC().Format(DateLayout) }

const meetingSearch = ` WHERE team=$1 AND owner_subject=$2 AND content IS NOT NULL AND ($3='' OR strpos(lower(search_text), lower($3)) > 0)`

func (s *Postgres) ListMeetings(ctx context.Context, who Actor, q string, offset, limit int64) (MeetingList, error) {
	// Count and page share a snapshot even if a meeting syncs concurrently.
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return MeetingList{}, err
	}
	defer tx.Rollback(ctx)
	result := MeetingList{Meetings: []MeetingSummary{}}
	err = tx.QueryRow(ctx, "SELECT count(*) FROM cheerio_meetings"+meetingSearch, who.Team, who.Subject, q).Scan(&result.Total)
	if err != nil {
		return MeetingList{}, err
	}
	rows, err := tx.Query(ctx, `SELECT upper(uuid::text), title, started_at, ended_at, version, updated_at
		FROM cheerio_meetings`+meetingSearch+` ORDER BY started_at DESC, uuid OFFSET $4 LIMIT $5`,
		who.Team, who.Subject, q, offset, limit)
	if err != nil {
		return MeetingList{}, err
	}
	result.Meetings, err = pgx.CollectRows(rows, func(row pgx.CollectableRow) (MeetingSummary, error) {
		var m MeetingSummary
		var started, ended, updated time.Time
		err := row.Scan(&m.UUID, &m.Title, &started, &ended, &m.Version, &updated)
		m.StartedAt, m.EndedAt, m.UpdatedAt = date(started), date(ended), date(updated)
		return m, err
	})
	return result, err
}

const ownerMeeting = ` WHERE team=$1 AND owner_subject=$2 AND uuid=$3::uuid`

func (s *Postgres) GetMeeting(ctx context.Context, who Actor, uuid string) (MeetingRecord, error) {
	return readMeeting(s.pool.QueryRow(ctx, "SELECT content, version, updated_at FROM cheerio_meetings"+ownerMeeting+" AND content IS NOT NULL",
		who.Team, who.Subject, uuid), nil)
}

// PutMeeting creates a meeting at version zero. Any later change needs the
// current version. That includes restoring a deleted meeting, so an old device
// can never bring one back by accident.
func (s *Postgres) PutMeeting(ctx context.Context, who Actor, m Meeting, version int64) (MeetingRecord, error) {
	payload, err := json.Marshal(m)
	if err != nil {
		return MeetingRecord{}, err
	}
	started, err := time.Parse(DateLayout, m.StartedAt)
	if err != nil {
		return MeetingRecord{}, err
	}
	ended, err := time.Parse(DateLayout, m.EndedAt)
	if err != nil {
		return MeetingRecord{}, err
	}
	search := searchable(m)

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return MeetingRecord{}, err
	}
	defer tx.Rollback(ctx)
	if version == 0 {
		row := tx.QueryRow(ctx, `INSERT INTO cheerio_meetings
			(team, owner_subject, uuid, title, started_at, ended_at, content, search_text)
			VALUES ($1, $2, $3::uuid, $4, $5, $6, $7::jsonb, $8)
			ON CONFLICT (team, owner_subject, uuid) DO NOTHING
			RETURNING content, version, updated_at`, who.Team, who.Subject, m.UUID, m.Title, started, ended, payload, search)
		created, err := readMeeting(row, nil)
		if err == nil {
			return created, tx.Commit(ctx)
		}
		if !errors.Is(err, ErrNotFound) {
			return MeetingRecord{}, err
		}
	}

	// Lock before comparing versions. Retries of the stored content succeed
	// with its existing version and timestamp, including duplicate creates.
	var same bool
	current, err := readMeeting(tx.QueryRow(ctx, `SELECT content, version, updated_at, content IS NOT DISTINCT FROM $4::jsonb
		FROM cheerio_meetings`+ownerMeeting+` FOR UPDATE`, who.Team, who.Subject, m.UUID, payload), &same)
	if err != nil {
		return MeetingRecord{}, err
	}
	if same {
		return current, tx.Commit(ctx)
	}
	if version != current.Version {
		return MeetingRecord{}, ErrConflict
	}
	updated, err := readMeeting(tx.QueryRow(ctx, `UPDATE cheerio_meetings
		SET title=$4, started_at=$5, ended_at=$6, content=$7::jsonb, search_text=$8,
		    version=version+1, updated_at=date_trunc('second', clock_timestamp())`+ownerMeeting+
		` RETURNING content, version, updated_at`, who.Team, who.Subject, m.UUID, m.Title, started, ended, payload, search), nil)
	if err != nil {
		return MeetingRecord{}, err
	}
	return updated, tx.Commit(ctx)
}

func readMeeting(row pgx.Row, same *bool) (MeetingRecord, error) {
	var m MeetingRecord
	var payload []byte
	var updated time.Time
	fields := []any{&payload, &m.Version, &updated}
	if same != nil {
		fields = append(fields, same)
	}
	if err := row.Scan(fields...); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			err = ErrNotFound
		}
		return MeetingRecord{}, err
	}
	// Only PutMeeting reads a deleted meeting, for its version.
	if payload == nil {
		return m, nil
	}
	if err := json.Unmarshal(payload, &m.Meeting); err != nil {
		return MeetingRecord{}, err
	}
	m.UpdatedAt = date(updated)
	return m, nil
}

func searchable(m Meeting) string {
	var fields []string
	fields = append(fields, m.Title, *m.RoughNotes)
	if m.EnhancedNotes != nil {
		fields = append(fields, *m.EnhancedNotes)
	}
	if m.ParticipantNames != nil {
		fields = append(fields, (*m.ParticipantNames)...)
	}
	for _, seg := range m.Segments {
		fields = append(fields, *seg.DisplayLabel, *seg.Text)
	}
	for _, item := range m.ActionItems {
		fields = append(fields, item.Text)
		if item.Owner != nil {
			fields = append(fields, *item.Owner)
		}
	}
	return strings.Join(fields, "\n")
}

// A shared identity names its owner's voice too. The name typed with the sample
// applies only to accounts that have not shared one.
const voiceName = `coalesce((SELECT p.display_name FROM cheerio_people p
	WHERE p.team=cheerio_voices.team AND p.owner_subject=cheerio_voices.owner_subject), cheerio_voices.display_name)`

const voiceColumns = `upper(id::text), ` + voiceName + `, consented_at, octet_length(pcm), owner_subject=$2`

// ListVoices returns only recordings. Apps that don't know about voiceprints
// remove their downloaded copy of any recording that is no longer listed.
func (s *Postgres) ListVoices(ctx context.Context, who Actor) ([]Voice, error) {
	// Guests appear here too, so existing apps can use and withdraw them.
	rows, err := s.pool.Query(ctx, `SELECT * FROM (SELECT `+voiceColumns+` FROM cheerio_voices WHERE team=$1 AND pcm IS NOT NULL
		UNION ALL
		SELECT upper(voice_id::text), display_name, voice_confirmed_at, octet_length(pcm), false
		FROM cheerio_guests WHERE team=$1 AND pcm IS NOT NULL) AS roster (id, name, shared, bytes, mine)
		ORDER BY lower(name), id`, who.Team, who.Subject)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Voice, error) { return readVoice(row) })
}

func (s *Postgres) GetVoice(ctx context.Context, who Actor, id string) ([]byte, error) {
	var pcm []byte
	err := s.pool.QueryRow(ctx, `SELECT pcm FROM cheerio_voices WHERE team=$1 AND id=$2::uuid AND pcm IS NOT NULL
		UNION ALL SELECT pcm FROM cheerio_guests WHERE team=$1 AND voice_id=$2::uuid AND pcm IS NOT NULL`, who.Team, id).Scan(&pcm)
	if errors.Is(err, pgx.ErrNoRows) {
		err = ErrNotFound
	}
	return pcm, err
}

// PutVoice shares the actor's recording. Apps that share an identity send its
// version, so an upload that arrives after a withdrawal fails. Existing apps
// share a voice alone and send none. A recording never takes the place of a
// voiceprint. The person has to withdraw the voiceprint first.
func (s *Postgres) PutVoice(ctx context.Context, who Actor, name string, pcm []byte, personVersion *int64) (Voice, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Voice{}, err
	}
	defer tx.Rollback(ctx)
	if personVersion != nil {
		person, err := lockPerson(ctx, tx, who)
		if err != nil {
			return Voice{}, err
		}
		if person.Name == "" || person.Version != *personVersion {
			return Voice{}, ErrPersonConflict
		}
	}
	voice, err := readVoice(tx.QueryRow(ctx, `INSERT INTO cheerio_voices (team, owner_subject, display_name, pcm)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (team, owner_subject) DO UPDATE
		SET id=EXCLUDED.id, display_name=EXCLUDED.display_name, pcm=EXCLUDED.pcm,
		    consented_at=date_trunc('second', clock_timestamp())
		WHERE cheerio_voices.pcm IS NOT NULL
		RETURNING `+voiceColumns, who.Team, who.Subject, name, pcm))
	if errors.Is(err, pgx.ErrNoRows) {
		return Voice{}, ErrVoiceprintShared
	}
	if err != nil {
		return Voice{}, err
	}
	return voice, tx.Commit(ctx)
}

// DeleteVoice keeps the shared name but advances its version, so that a
// pending upload fails.
func (s *Postgres) DeleteVoice(ctx context.Context, who Actor) error {
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error { return withdrawVoice(ctx, tx, who) })
}

func withdrawVoice(ctx context.Context, tx pgx.Tx, who Actor) error {
	if _, err := tx.Exec(ctx, `UPDATE cheerio_people p
		SET version=p.version+1, updated_at=date_trunc('second', clock_timestamp())`+ownPerson, who.Team, who.Subject); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, "DELETE FROM cheerio_voices WHERE team=$1 AND owner_subject=$2", who.Team, who.Subject)
	return err
}

func readVoice(row pgx.Row) (Voice, error) {
	var v Voice
	var at time.Time
	var bytes int
	err := row.Scan(&v.ID, &v.Name, &at, &bytes, &v.Mine)
	v.UpdatedAt, v.Duration = date(at), float64(bytes)/PCMBytesPerSecond
	return v, err
}
