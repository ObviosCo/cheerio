-- One record per account. A withdrawn record keeps its ID and version but no
-- name, so a device with an old version can never overwrite a later one.
CREATE TABLE cheerio_people (
    team text NOT NULL CHECK (team <> ''),
    owner_subject text NOT NULL CHECK (owner_subject <> ''),
    id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    display_name text CHECK (display_name <> ''),
    version bigint NOT NULL DEFAULT 1 CHECK (version > 0),
    updated_at timestamptz NOT NULL DEFAULT date_trunc('second', now()),
    PRIMARY KEY (team, owner_subject)
);
