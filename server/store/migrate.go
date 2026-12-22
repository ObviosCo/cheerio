package store

import (
	"context"
	"fmt"
	"io/fs"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Migrate applies the embedded, numbered SQL files in lexical order. Each
// file and its ledger entry commit together, or the entire batch rolls back.
func Migrate(ctx context.Context, pool *pgxpool.Pool) error {
	files, err := fs.Glob(Migrations, "migrations/*.sql")
	if err != nil {
		return err
	}
	return pgx.BeginTxFunc(ctx, pool, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		// Serialize startup across replicas, including creation of the ledger.
		// READ COMMITTED gives a waiting replica a fresh snapshot after the lock.
		const lockID int64 = 0x4368656572696f // "Cheerio"
		if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock($1)", lockID); err != nil {
			return fmt.Errorf("lock migrations: %w", err)
		}
		if _, err := tx.Exec(ctx, `CREATE TABLE IF NOT EXISTS cheerio_schema_migrations (
			filename text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now()
		)`); err != nil {
			return fmt.Errorf("create migration ledger: %w", err)
		}
		for _, filename := range files {
			tag, err := tx.Exec(ctx, `INSERT INTO cheerio_schema_migrations (filename)
				VALUES ($1) ON CONFLICT DO NOTHING`, filename)
			if err != nil {
				return fmt.Errorf("record %s: %w", filename, err)
			}
			if tag.RowsAffected() == 0 {
				continue
			}
			sql, err := Migrations.ReadFile(filename)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, string(sql)); err != nil {
				return fmt.Errorf("apply %s: %w", filename, err)
			}
		}
		return nil
	})
}

// BindIdentity pins the meaning of subject and team IDs across restarts.
// Hosts must call this after migration and before accepting requests.
func BindIdentity(ctx context.Context, pool *pgxpool.Pool, issuer, claim, team string) error {
	return pgx.BeginTxFunc(ctx, pool, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO cheerio_identity (issuer,team_claim,team)
			VALUES ($1,$2,$3) ON CONFLICT DO NOTHING`, issuer, claim, team); err != nil {
			return err
		}
		var matches bool
		if err := tx.QueryRow(ctx, `SELECT issuer=$1 AND team_claim=$2 AND team=$3 FROM cheerio_identity WHERE singleton`, issuer, claim, team).Scan(&matches); err != nil {
			return err
		}
		if !matches {
			return fmt.Errorf("identity namespace changed")
		}
		return nil
	})
}
