package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
)

const personColumns = `upper(p.id::text), p.display_name, p.version, p.updated_at, p.owner_subject=$2,
	(SELECT upper(v.id::text) FROM cheerio_voices v WHERE v.team=p.team AND v.owner_subject=p.owner_subject)`

const ownPerson = ` WHERE p.team=$1 AND p.owner_subject=$2`

// ListPeople returns the team members who currently share their identity.
func (s *Postgres) ListPeople(ctx context.Context, who Actor) ([]Person, error) {
	rows, err := s.pool.Query(ctx, "SELECT "+personColumns+` FROM cheerio_people p
		WHERE p.team=$1 AND p.display_name IS NOT NULL ORDER BY lower(p.display_name), p.id`, who.Team, who.Subject)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Person, error) { return readPerson(row) })
}

// PutPerson changes only the actor's own record. Use version zero to start
// sharing, or the last confirmed version to rename.
func (s *Postgres) PutPerson(ctx context.Context, who Actor, name string, version int64) (Person, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Person{}, err
	}
	defer tx.Rollback(ctx)
	if version == 0 {
		// A withdrawn record is free to share again under its original ID.
		created, err := readPerson(tx.QueryRow(ctx, `INSERT INTO cheerio_people AS p (team, owner_subject, display_name)
			VALUES ($1, $2, $3)
			ON CONFLICT (team, owner_subject) DO UPDATE
			SET display_name=EXCLUDED.display_name, version=p.version+1,
			    updated_at=date_trunc('second', clock_timestamp())
			WHERE p.display_name IS NULL
			RETURNING `+personColumns, who.Team, who.Subject, name))
		if err == nil {
			return created, tx.Commit(ctx)
		}
		if !errors.Is(err, ErrNotFound) {
			return Person{}, err
		}
	}

	// Lock before comparing versions. Retrying the stored name succeeds.
	current, err := readPerson(tx.QueryRow(ctx, "SELECT "+personColumns+` FROM cheerio_people p`+ownPerson+
		` AND p.display_name IS NOT NULL FOR UPDATE OF p`, who.Team, who.Subject))
	if err != nil {
		return Person{}, err
	}
	if current.Name == name {
		return current, tx.Commit(ctx)
	}
	if version != current.Version {
		return Person{}, ErrPersonConflict
	}
	updated, err := readPerson(tx.QueryRow(ctx, `UPDATE cheerio_people p
		SET display_name=$3, version=p.version+1, updated_at=date_trunc('second', clock_timestamp())`+ownPerson+
		` RETURNING `+personColumns, who.Team, who.Subject, name))
	if err != nil {
		return Person{}, err
	}
	return updated, tx.Commit(ctx)
}

// DeletePerson stops sharing the actor's name and voice together.
func (s *Postgres) DeletePerson(ctx context.Context, who Actor) error {
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE cheerio_people p
			SET display_name=NULL, version=p.version+1, updated_at=date_trunc('second', clock_timestamp())`+ownPerson+
			` AND p.display_name IS NOT NULL`, who.Team, who.Subject); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, "DELETE FROM cheerio_voices WHERE team=$1 AND owner_subject=$2", who.Team, who.Subject)
		return err
	})
}

func readPerson(row pgx.Row) (Person, error) {
	var p Person
	var updated time.Time
	err := row.Scan(&p.ID, &p.Name, &p.Version, &updated, &p.Mine, &p.VoiceID)
	if errors.Is(err, pgx.ErrNoRows) {
		err = ErrNotFound
	}
	p.UpdatedAt = date(updated)
	return p, err
}
