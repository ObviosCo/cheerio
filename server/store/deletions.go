package store

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"
)

// DeleteMeeting erases the actor's meeting and leaves a record of the deletion
// with the next version. It needs the current version, so it can never discard
// an edit that the deleting device hasn't seen. Deleting again succeeds.
//
// A meeting that isn't here also gets a record. Its first upload may still be on
// the way, and must not arrive after the deletion.
func (s *Postgres) DeleteMeeting(ctx context.Context, who Actor, uuid string, version int64) error {
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		// This waits for an upload in progress, so the row below is always there.
		if _, err := tx.Exec(ctx, `INSERT INTO cheerio_meetings (team, owner_subject, uuid, version)
			VALUES ($1, $2, $3::uuid, $4::bigint + 1) ON CONFLICT (team, owner_subject, uuid) DO NOTHING`,
			who.Team, who.Subject, uuid, version); err != nil {
			return err
		}
		var current int64
		var deleted bool
		err := tx.QueryRow(ctx, "SELECT version, content IS NULL FROM cheerio_meetings"+ownerMeeting+" FOR UPDATE",
			who.Team, who.Subject, uuid).Scan(&current, &deleted)
		switch {
		case err != nil:
			return err
		case deleted:
			return nil
		case version != current:
			return ErrConflict
		}
		_, err = tx.Exec(ctx, `UPDATE cheerio_meetings
			SET title=NULL, started_at=NULL, ended_at=NULL, content=NULL, search_text=NULL,
			    version=version+1, updated_at=date_trunc('second', clock_timestamp())`+ownerMeeting,
			who.Team, who.Subject, uuid)
		return err
	})
}

// ListDeletedMeetings returns the actor's deletions, newest first.
func (s *Postgres) ListDeletedMeetings(ctx context.Context, who Actor, offset, limit int64) (DeletionList, error) {
	// Count and page share a snapshot even if a deletion arrives concurrently.
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return DeletionList{}, err
	}
	defer tx.Rollback(ctx)
	const deleted = " FROM cheerio_meetings WHERE team=$1 AND owner_subject=$2 AND content IS NULL"
	var result DeletionList
	if err := tx.QueryRow(ctx, "SELECT count(*)"+deleted, who.Team, who.Subject).Scan(&result.Total); err != nil {
		return DeletionList{}, err
	}
	rows, err := tx.Query(ctx, "SELECT upper(uuid::text), version, updated_at"+deleted+
		" ORDER BY updated_at DESC, uuid OFFSET $3 LIMIT $4", who.Team, who.Subject, offset, limit)
	if err != nil {
		return DeletionList{}, err
	}
	result.Deleted, err = pgx.CollectRows(rows, func(row pgx.CollectableRow) (Deletion, error) {
		var d Deletion
		var at time.Time
		err := row.Scan(&d.UUID, &d.Version, &at)
		d.DeletedAt = date(at)
		return d, err
	})
	return result, err
}
