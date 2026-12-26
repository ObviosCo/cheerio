package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
)

const guestColumns = `upper(g.id::text), g.display_name, g.version, g.updated_at, upper(g.voice_id::text)`

// An active guest has neither been removed nor taken over by an account.
const activeGuest = ` WHERE g.team=$1 AND g.id=$2::uuid AND g.display_name IS NOT NULL`

const clearVoice = `voice_id=NULL, pcm=NULL, voiceprint_model=NULL, voiceprint=NULL, voice_confirmed_by=NULL, voice_confirmed_at=NULL, voice_agreed_in=NULL`

const nextVersion = `version=g.version+1, updated_at=date_trunc('second', clock_timestamp())`

// ListGuests includes guests who took over their own identity, so that a
// device can move its link to that person. They disappear if the person
// stops sharing.
func (s *Postgres) ListGuests(ctx context.Context, who Actor) ([]Guest, error) {
	rows, err := s.pool.Query(ctx, `SELECT upper(g.id::text), coalesce(g.display_name, p.display_name),
			g.version, g.updated_at, upper(g.voice_id::text), upper(p.id::text)
		FROM cheerio_guests g
		LEFT JOIN cheerio_people p ON p.team=g.team AND p.owner_subject=g.claimed_subject AND p.display_name IS NOT NULL
		WHERE g.team=$1 AND (g.display_name IS NOT NULL OR p.id IS NOT NULL)
		ORDER BY lower(coalesce(g.display_name, p.display_name)), g.id`, who.Team)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Guest, error) {
		var g Guest
		var updated time.Time
		err := row.Scan(&g.ID, &g.Name, &g.Version, &updated, &g.VoiceID, &g.PersonID)
		g.UpdatedAt = date(updated)
		return g, err
	})
}

// PutGuest adds a guest at version zero or renames the confirmed version.
func (s *Postgres) PutGuest(ctx context.Context, who Actor, id, name string, version int64) (Guest, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Guest{}, err
	}
	defer tx.Rollback(ctx)
	if version == 0 {
		created, err := readGuest(tx.QueryRow(ctx, `INSERT INTO cheerio_guests AS g (team, id, display_name)
			VALUES ($1, $2::uuid, $3) ON CONFLICT (team, id) DO NOTHING RETURNING `+guestColumns, who.Team, id, name))
		if err == nil {
			return created, tx.Commit(ctx)
		}
		if !errors.Is(err, ErrNotFound) {
			return Guest{}, err
		}
	}
	current, err := lockGuest(ctx, tx, who, id)
	if err != nil {
		return Guest{}, err
	}
	if current.Name == name {
		return current, tx.Commit(ctx)
	}
	if current.Version != version {
		return Guest{}, ErrPersonConflict
	}
	return finishGuest(ctx, tx, `UPDATE cheerio_guests g SET display_name=$3, `+nextVersion+activeGuest, who.Team, id, name)
}

// PutGuestVoice stores a recording that the actor confirmed the guest agreed
// to share, optionally naming the meeting where they agreed. Every replacement
// gets a new voice ID. It never takes the place of a voiceprint.
func (s *Postgres) PutGuestVoice(ctx context.Context, who Actor, id string, version int64, pcm []byte, agreedIn *string) (Guest, error) {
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
	guest, err := finishGuest(ctx, tx, `UPDATE cheerio_guests g SET voice_id=gen_random_uuid(), pcm=$3, voice_confirmed_by=$4,
		voice_confirmed_at=date_trunc('second', clock_timestamp()), voice_agreed_in=$5::uuid, `+nextVersion+activeGuest+` AND g.voiceprint IS NULL`, who.Team, id, pcm, who.Subject, agreedIn)
	if errors.Is(err, ErrNotFound) {
		// The guest is locked and active, so only a voiceprint is in the way.
		err = ErrVoiceprintShared
	}
	return guest, err
}

// DeleteGuestVoice needs no version. Removing a voice always wins, and
// advances the version even without one so that a pending upload fails.
func (s *Postgres) DeleteGuestVoice(ctx context.Context, who Actor, id string) error {
	_, err := s.pool.Exec(ctx, `UPDATE cheerio_guests g SET `+clearVoice+`, `+nextVersion+activeGuest, who.Team, id)
	return err
}

// DeleteGuest removes the name and voice for the whole team. It records
// the removal even for an unknown ID, so a delayed first request fails too.
func (s *Postgres) DeleteGuest(ctx context.Context, who Actor, id string) error {
	_, err := s.pool.Exec(ctx, `INSERT INTO cheerio_guests AS g (team, id) VALUES ($1, $2::uuid)
		ON CONFLICT (team, id) DO UPDATE SET display_name=NULL, `+clearVoice+`, `+nextVersion+`
		WHERE g.display_name IS NOT NULL`, who.Team, id)
	return err
}

// ClaimGuest replaces a guest with the actor's own shared identity. The
// voice someone else shared for them is deleted.
func (s *Postgres) ClaimGuest(ctx context.Context, who Actor, id string, version int64) error {
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		// Lock the identity so it cannot be withdrawn during the handover.
		var shared bool
		err := tx.QueryRow(ctx, `SELECT true FROM cheerio_people WHERE team=$1 AND owner_subject=$2
			AND display_name IS NOT NULL FOR SHARE`, who.Team, who.Subject).Scan(&shared)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrNotFound
		}
		if err != nil {
			return err
		}
		current, err := lockGuest(ctx, tx, who, id)
		if errors.Is(err, ErrNotFound) {
			// Two of this account's devices can ask at once. Look again after
			// waiting for the lock, so the second one succeeds too.
			var done bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM cheerio_guests
				WHERE team=$1 AND id=$2::uuid AND claimed_subject=$3)`, who.Team, id, who.Subject).Scan(&done); err != nil {
				return err
			}
			if done {
				return nil
			}
		}
		if err != nil {
			return err
		}
		if current.Version != version {
			return ErrPersonConflict
		}
		_, err = tx.Exec(ctx, `UPDATE cheerio_guests g SET display_name=NULL, claimed_subject=$3, `+
			clearVoice+`, `+nextVersion+activeGuest, who.Team, id, who.Subject)
		return err
	})
}

func lockGuest(ctx context.Context, tx pgx.Tx, who Actor, id string) (Guest, error) {
	return readGuest(tx.QueryRow(ctx, "SELECT "+guestColumns+" FROM cheerio_guests g"+activeGuest+" FOR UPDATE", who.Team, id))
}

func finishGuest(ctx context.Context, tx pgx.Tx, update string, args ...any) (Guest, error) {
	updated, err := readGuest(tx.QueryRow(ctx, update+" RETURNING "+guestColumns, args...))
	if err != nil {
		return Guest{}, err
	}
	return updated, tx.Commit(ctx)
}

func readGuest(row pgx.Row) (Guest, error) {
	var g Guest
	var updated time.Time
	err := row.Scan(&g.ID, &g.Name, &g.Version, &updated, &g.VoiceID)
	if errors.Is(err, pgx.ErrNoRows) {
		err = ErrNotFound
	}
	g.UpdatedAt = date(updated)
	return g, err
}
