-- A deleted meeting keeps only its ID and version, so the owner's other devices
-- can delete their copies and a device with an old version cannot bring it back.
ALTER TABLE cheerio_meetings
    ALTER COLUMN title DROP NOT NULL,
    ALTER COLUMN started_at DROP NOT NULL,
    ALTER COLUMN ended_at DROP NOT NULL,
    ALTER COLUMN content DROP NOT NULL,
    ALTER COLUMN search_text DROP NOT NULL,
    ADD CHECK (num_nulls(title, started_at, ended_at, content, search_text) IN (0, 5));

CREATE INDEX cheerio_meetings_deleted ON cheerio_meetings (team, owner_subject, updated_at DESC, uuid)
    WHERE content IS NULL;
