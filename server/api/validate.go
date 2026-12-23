package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ObviosCo/cheerio/server/store"
)

var uuidPattern = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func canonicalUUID(id string) string {
	if uuidPattern.MatchString(id) {
		return strings.ToUpper(id)
	}
	return ""
}

func validText(s string) bool { return utf8.ValidString(s) && !strings.ContainsRune(s, 0) }

func nonblankText(s string) bool { return strings.TrimSpace(s) != "" && validText(s) }

func decodeBody(w http.ResponseWriter, r *http.Request, dst any, limit int64) error {
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		return errTooLarge
	}
	if err != nil || !utf8.Valid(data) {
		return invalid("invalid JSON body")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(dst); err != nil || !errors.Is(decoder.Decode(new(json.RawMessage)), io.EOF) {
		return invalid("invalid JSON body")
	}
	keys := json.NewDecoder(bytes.NewReader(data))
	keys.UseNumber()
	if !uniqueKeys(keys) {
		return invalid("invalid JSON body")
	}
	return nil
}

// The standard decoder accepts duplicate fields and matches field names
// case-insensitively. Reject ambiguous inputs before reading consent or versions.
func uniqueKeys(decoder *json.Decoder) bool {
	token, err := decoder.Token()
	if err != nil {
		return false
	}
	switch token {
	case json.Delim('{'):
		seen := make(map[string]bool)
		for decoder.More() {
			field, err := decoder.Token()
			key, ok := field.(string)
			// The schema has ASCII property names. Limit case folding to
			// that alphabet, independent of the decoder's Unicode rules.
			if err != nil || !ok || key == "" || !asciiField(key) {
				return false
			}
			key = strings.ToLower(key)
			if seen[key] || !uniqueKeys(decoder) {
				return false
			}
			seen[key] = true
		}
	case json.Delim('['):
		for decoder.More() {
			if !uniqueKeys(decoder) {
				return false
			}
		}
	default:
		return true
	}
	_, err = decoder.Token()
	return err == nil
}

func asciiField(key string) bool {
	for i := range len(key) {
		if key[i] >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

func validateMeeting(m *store.Meeting) error {
	if m.Kind != "meeting" {
		return invalid("only finished meetings can be uploaded")
	}
	started, startErr := time.Parse(store.DateLayout, m.StartedAt)
	ended, endErr := time.Parse(store.DateLayout, m.EndedAt)
	if startErr != nil || endErr != nil || started.Format(store.DateLayout) != m.StartedAt ||
		ended.Format(store.DateLayout) != m.EndedAt || ended.Before(started) {
		return invalid("meeting dates must be UTC whole seconds and endedAt must be on or after startedAt")
	}
	if !nonblankText(m.Title) || len(m.Title) > 4096 || m.RoughNotes == nil || !validText(*m.RoughNotes) ||
		(m.EnhancedNotes != nil && !validText(*m.EnhancedNotes)) {
		return invalid("include a title and matching Cheerio notes fields")
	}
	if m.ParticipantNames != nil {
		for _, name := range *m.ParticipantNames {
			if !nonblankText(name) {
				return invalid("invalid participant name")
			}
		}
	}
	if m.Segments == nil || m.ActionItems == nil {
		return invalid("include the segments and actionItems arrays")
	}
	for _, segment := range m.Segments {
		if segment.DisplayLabel == nil || !validText(*segment.DisplayLabel) ||
			segment.Text == nil || !validText(*segment.Text) || segment.IsOwner == nil ||
			(segment.Channel != "me" && segment.Channel != "them") || !validSegmentTime(segment) {
			return invalid("invalid transcript segment")
		}
	}
	for _, item := range m.ActionItems {
		if !nonblankText(item.Text) || item.IsOwner == nil ||
			(item.Owner != nil && !validText(*item.Owner)) ||
			(item.Disposition != "followUp" && (item.Disposition != "actionable" || !*item.IsOwner)) {
			return invalid("invalid action item")
		}
	}
	return nil
}

func validSegmentTime(s store.Segment) bool {
	return s.StartTime != nil && s.EndTime != nil && *s.StartTime >= 0 && *s.EndTime >= *s.StartTime &&
		!math.IsInf(*s.EndTime, 0)
}
