CREATE TABLE cheerio_identity (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    issuer text NOT NULL CHECK (issuer <> ''),
    team_claim text NOT NULL CHECK (team_claim <> ''),
    team text NOT NULL CHECK (team <> '')
);

CREATE TABLE cheerio_meetings (
    team text NOT NULL CHECK (team <> ''),
    owner_subject text NOT NULL CHECK (owner_subject <> ''),
    uuid uuid NOT NULL,
    title text NOT NULL,
    started_at timestamptz NOT NULL,
    ended_at timestamptz NOT NULL CHECK (ended_at >= started_at),
    content jsonb NOT NULL,
    search_text text NOT NULL,
    version bigint NOT NULL DEFAULT 1 CHECK (version > 0),
    updated_at timestamptz NOT NULL DEFAULT date_trunc('second', now()),
    PRIMARY KEY (team, owner_subject, uuid)
);

CREATE INDEX cheerio_meetings_history ON cheerio_meetings (team, owner_subject, started_at DESC, uuid);

CREATE TABLE cheerio_voices (
    team text NOT NULL CHECK (team <> ''),
    owner_subject text NOT NULL CHECK (owner_subject <> ''),
    id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    display_name text NOT NULL CHECK (display_name <> ''),
    pcm bytea NOT NULL CHECK (octet_length(pcm) BETWEEN 160000 AND 1920000 AND octet_length(pcm) % 2 = 0),
    consented_at timestamptz NOT NULL DEFAULT date_trunc('second', now()),
    PRIMARY KEY (team, owner_subject)
);
