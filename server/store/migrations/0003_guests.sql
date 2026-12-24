-- People the team meets who have no account here. The whole team maintains
-- them. A removed guest keeps its ID and version, with no name or recording,
-- so an old device cannot bring it back.
CREATE TABLE cheerio_guests (
    team text NOT NULL CHECK (team <> ''),
    id uuid NOT NULL,
    display_name text CHECK (display_name <> ''),
    version bigint NOT NULL DEFAULT 1 CHECK (version > 0),
    updated_at timestamptz NOT NULL DEFAULT date_trunc('second', now()),
    -- Set once the guest signs in and takes over their own identity.
    claimed_subject text CHECK (claimed_subject <> ''),
    voice_id uuid UNIQUE,
    pcm bytea CHECK (octet_length(pcm) BETWEEN 160000 AND 1920000 AND octet_length(pcm) % 2 = 0),
    -- The teammate who confirmed that the guest agreed to share this voice.
    voice_confirmed_by text CHECK (voice_confirmed_by <> ''),
    voice_confirmed_at timestamptz,
    -- Optionally, the meeting in which they agreed. It may never be uploaded.
    voice_agreed_in uuid,
    PRIMARY KEY (team, id),
    CHECK (num_nulls(voice_id, pcm, voice_confirmed_by, voice_confirmed_at) IN (0, 4)),
    CHECK (voice_agreed_in IS NULL OR voice_id IS NOT NULL),
    CHECK (voice_id IS NULL OR (display_name IS NOT NULL AND claimed_subject IS NULL)),
    CHECK (display_name IS NULL OR claimed_subject IS NULL)
);
