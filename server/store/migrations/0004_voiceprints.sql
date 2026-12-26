-- A voice is now either a recording or a voiceprint, never both. Saving a
-- voiceprint clears the recording in the same statement. The size limit fits
-- 2048 float32 values and is far too small to hold recognizable speech.
ALTER TABLE cheerio_voices
    ALTER COLUMN pcm DROP NOT NULL,
    ADD COLUMN voiceprint_model text CHECK (voiceprint_model <> ''),
    ADD COLUMN voiceprint bytea CHECK (octet_length(voiceprint) BETWEEN 128 AND 8192 AND octet_length(voiceprint) % 4 = 0),
    ADD CHECK (num_nonnulls(pcm, voiceprint) = 1),
    ADD CHECK (num_nulls(voiceprint_model, voiceprint) IN (0, 2));

ALTER TABLE cheerio_guests
    ADD COLUMN voiceprint_model text CHECK (voiceprint_model <> ''),
    ADD COLUMN voiceprint bytea CHECK (octet_length(voiceprint) BETWEEN 128 AND 8192 AND octet_length(voiceprint) % 4 = 0),
    -- Migration 0003 required a recording whenever there is a voice.
    DROP CONSTRAINT cheerio_guests_check,
    ADD CHECK (num_nulls(voice_id, voice_confirmed_by, voice_confirmed_at) IN (0, 3)),
    ADD CHECK (num_nonnulls(pcm, voiceprint) = num_nonnulls(voice_id)),
    ADD CHECK (num_nulls(voiceprint_model, voiceprint) IN (0, 2));
