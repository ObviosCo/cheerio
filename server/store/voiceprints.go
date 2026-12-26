package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
)

const voiceprintColumns = `upper(id::text), ` + voiceName + `, consented_at, owner_subject=$2, voiceprint_model, voiceprint`

// ListVoiceprints returns the voices of the actor's team that are stored as
// voiceprints. ListVoices returns the ones that are still recordings.
func (s *Postgres) ListVoiceprints(ctx context.Context, who Actor) ([]SharedVoiceprint, error) {
	rows, err := s.pool.Query(ctx, `SELECT * FROM (SELECT `+voiceprintColumns+` FROM cheerio_voices
			WHERE team=$1 AND voiceprint IS NOT NULL
		UNION ALL
		SELECT upper(voice_id::text), display_name, voice_confirmed_at, false, voiceprint_model, voiceprint
		FROM cheerio_guests WHERE team=$1 AND voiceprint IS NOT NULL) AS roster (id, name, shared, mine, model, vector)
		ORDER BY lower(name), id`, who.Team, who.Subject)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (SharedVoiceprint, error) { return readVoiceprint(row) })
}

// PutVoiceprint shares the actor's voiceprint and deletes any recording of
// theirs. The actor must already share an identity, and an upload that arrives
// after a withdrawal fails.
func (s *Postgres) PutVoiceprint(ctx context.Context, who Actor, print Voiceprint, personVersion int64) (SharedVoiceprint, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return SharedVoiceprint{}, err
	}
	defer tx.Rollback(ctx)
	person, err := lockPerson(ctx, tx, who)
	if err != nil {
		return SharedVoiceprint{}, err
	}
	if person.Name == "" || person.Version != personVersion {
		return SharedVoiceprint{}, ErrPersonConflict
	}
	shared, err := readVoiceprint(tx.QueryRow(ctx, `INSERT INTO cheerio_voices (team, owner_subject, display_name, voiceprint_model, voiceprint)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (team, owner_subject) DO UPDATE
		SET id=EXCLUDED.id, display_name=EXCLUDED.display_name, pcm=NULL,
		    voiceprint_model=EXCLUDED.voiceprint_model, voiceprint=EXCLUDED.voiceprint,
		    consented_at=date_trunc('second', clock_timestamp())
		RETURNING `+voiceprintColumns, who.Team, who.Subject, person.Name, print.Model, print.Vector))
	if err != nil {
		return SharedVoiceprint{}, err
	}
	return shared, tx.Commit(ctx)
}

// ReplaceVoice swaps what is stored for a voice the actor already shares,
// either a recording or an earlier voiceprint. Its ID, name and time of consent
// stay. A withdrawn or replaced voice no longer has that ID, so this fails.
func (s *Postgres) ReplaceVoice(ctx context.Context, who Actor, voiceID string, print Voiceprint) (SharedVoiceprint, error) {
	shared, err := readVoiceprint(s.pool.QueryRow(ctx, `UPDATE cheerio_voices
		SET pcm=NULL, voiceprint_model=$4, voiceprint=$5
		WHERE team=$1 AND owner_subject=$2 AND id=$3::uuid
		RETURNING `+voiceprintColumns, who.Team, who.Subject, voiceID, print.Model, print.Vector))
	if errors.Is(err, pgx.ErrNoRows) {
		err = ErrPersonConflict
	}
	return shared, err
}

// PutGuestVoiceprint stores a voiceprint that the actor confirmed the guest
// agreed to share, and deletes any recording of that guest.
func (s *Postgres) PutGuestVoiceprint(ctx context.Context, who Actor, id string, version int64, print Voiceprint, agreedIn *string) (Guest, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Guest{}, err
	}
	defer tx.Rollback(ctx)
	current, err := lockGuest(ctx, tx, who, id)
	if err != nil {
		return Guest{}, err
	}
	if current.Version != version {
		return Guest{}, ErrPersonConflict
	}
	return finishGuest(ctx, tx, `UPDATE cheerio_guests g SET voice_id=gen_random_uuid(), pcm=NULL, voiceprint_model=$3, voiceprint=$4,
		voice_confirmed_by=$5, voice_confirmed_at=date_trunc('second', clock_timestamp()), voice_agreed_in=$6::uuid, `+
		nextVersion+activeGuest, who.Team, id, print.Model, print.Vector, who.Subject, agreedIn)
}

// ConvertGuestVoice replaces a guest's recording with a voiceprint made from
// it. The voice ID and the record of who confirmed the guest's agreement stay
// as they were, because the actor is not confirming anything new. Repeating
// the same conversion succeeds. A voiceprint can't be swapped for another one
// this way: it has no recording left to make the new one from.
func (s *Postgres) ConvertGuestVoice(ctx context.Context, who Actor, id, voiceID string, print Voiceprint) (Guest, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Guest{}, err
	}
	defer tx.Rollback(ctx)
	current, err := lockGuest(ctx, tx, who, id)
	if err != nil {
		return Guest{}, err
	}
	var recording, same bool
	if err := tx.QueryRow(ctx, `SELECT pcm IS NOT NULL, coalesce(voiceprint_model=$4 AND voiceprint=$5, false)
		FROM cheerio_guests WHERE team=$1 AND id=$2::uuid AND voice_id=$3::uuid`,
		who.Team, id, voiceID, print.Model, print.Vector).Scan(&recording, &same); errors.Is(err, pgx.ErrNoRows) {
		return Guest{}, ErrPersonConflict
	} else if err != nil {
		return Guest{}, err
	}
	if same {
		return current, tx.Commit(ctx)
	}
	if !recording {
		return Guest{}, ErrPersonConflict
	}
	return finishGuest(ctx, tx, `UPDATE cheerio_guests g SET pcm=NULL, voiceprint_model=$3, voiceprint=$4, `+
		nextVersion+activeGuest, who.Team, id, print.Model, print.Vector)
}

func readVoiceprint(row pgx.Row) (SharedVoiceprint, error) {
	var v SharedVoiceprint
	var at time.Time
	err := row.Scan(&v.ID, &v.Name, &at, &v.Mine, &v.Model, &v.Vector)
	v.SharedAt = date(at)
	return v, err
}
