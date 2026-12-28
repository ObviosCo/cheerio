// Package api exposes the owner's meetings and the team's voice references.
package api

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"strconv"

	"github.com/ObviosCo/cheerio/server/store"
)

type Repository interface {
	ListMeetings(context.Context, store.Actor, string, int64, int64) (store.MeetingList, error)
	GetMeeting(context.Context, store.Actor, string) (store.MeetingRecord, error)
	PutMeeting(context.Context, store.Actor, store.Meeting, int64) (store.MeetingRecord, error)
	DeleteMeeting(context.Context, store.Actor, string, int64) error
	ListDeletedMeetings(context.Context, store.Actor, int64, int64) (store.DeletionList, error)
	ListVoices(context.Context, store.Actor) ([]store.Voice, error)
	GetVoice(context.Context, store.Actor, string) ([]byte, error)
	PutVoice(context.Context, store.Actor, string, []byte, *int64) (store.Voice, error)
	DeleteVoice(context.Context, store.Actor) error
	ListVoiceprints(context.Context, store.Actor) ([]store.SharedVoiceprint, error)
	PutVoiceprint(context.Context, store.Actor, store.Voiceprint, int64) (store.SharedVoiceprint, error)
	ReplaceVoice(context.Context, store.Actor, string, store.Voiceprint) (store.SharedVoiceprint, error)
	ListPeople(context.Context, store.Actor) ([]store.Person, error)
	GetPerson(context.Context, store.Actor) (store.Person, error)
	PutPerson(context.Context, store.Actor, string, int64) (store.Person, error)
	DeletePerson(context.Context, store.Actor) error
	ListGuests(context.Context, store.Actor) ([]store.Guest, error)
	PutGuest(context.Context, store.Actor, string, string, int64) (store.Guest, error)
	PutGuestVoice(context.Context, store.Actor, string, int64, []byte, *string) (store.Guest, error)
	PutGuestVoiceprint(context.Context, store.Actor, string, int64, store.Voiceprint, *string) (store.Guest, error)
	ConvertGuestVoice(context.Context, store.Actor, string, string, store.Voiceprint) (store.Guest, error)
	DeleteGuestVoice(context.Context, store.Actor, string) error
	DeleteGuest(context.Context, store.Actor, string) error
	ClaimGuest(context.Context, store.Actor, string, int64) error
}

type API struct {
	store           Repository
	identity        Identity
	log             *slog.Logger
	wrapToolFailure func(error) error
}

func New(repo Repository, identity Identity, log *slog.Logger) *API {
	return &API{store: repo, identity: identity, log: log}
}

var (
	errIdentity = errors.New("a signed-in team is required")
	errTooLarge = errors.New("request body is too large")
)

const maxExport = 8 << 20

type invalid string

func (e invalid) Error() string { return string(e) }

// Identity must derive the subject and team from a verified session or
// access token. Reject non-members, empty identities and unauthenticated requests.
type Identity func(context.Context) (actor store.Actor, name string, err error)

func (a *API) actor(ctx context.Context) (store.Actor, error) {
	if a.identity != nil {
		who, _, err := a.identity(ctx)
		if err == nil && who.Subject != "" && who.Team != "" {
			return who, nil
		}
	}
	return store.Actor{}, errIdentity
}

func reply(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

// A tab may outlive its original session. Optional identity preconditions
// only restrict the authenticated actor and can never select another one.
func matchesTab(h http.Header, who store.Actor) bool {
	subject, team := h.Values("X-Cheerio-Subject"), h.Values("X-Cheerio-Team")
	if len(subject) == 0 && len(team) == 0 {
		return true
	}
	if len(subject) != 1 || len(team) != 1 {
		return false
	}
	sub, e1 := url.PathUnescape(subject[0])
	org, e2 := url.PathUnescape(team[0])
	return e1 == nil && e2 == nil && sub == who.Subject && org == who.Team
}

func (a *API) Routes(mux *http.ServeMux, base string, protect func(http.Handler) http.Handler) {
	route := func(method, path string, f func(http.ResponseWriter, *http.Request, store.Actor) error) {
		mux.Handle(method+" "+base+"api/"+path, protect(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			who, err := a.actor(r.Context())
			if err == nil && !matchesTab(r.Header, who) {
				err = errIdentity
			}
			if err == nil {
				err = f(w, r, who)
			}
			if err != nil {
				status, public := a.public(r.Context(), err)
				reply(w, status, map[string]string{"error": public.Error()})
			}
		})))
	}
	route("GET", "me", func(w http.ResponseWriter, r *http.Request, who store.Actor) error {
		_, name, _ := a.identity(r.Context())
		reply(w, http.StatusOK, map[string]string{
			"subject": who.Subject, "team": who.Team, "name": name,
		})
		return nil
	})
	route("GET", "meetings", a.listHTTP)
	route("GET", "meetings/{uuid}", func(w http.ResponseWriter, r *http.Request, who store.Actor) error {
		meeting, err := a.get(r.Context(), who, r.PathValue("uuid"))
		if err == nil {
			reply(w, http.StatusOK, meeting)
		}
		return err
	})
	route("PUT", "meetings/{uuid}", a.putMeeting)
	route("DELETE", "meetings/{uuid}", a.deleteMeeting)
	route("GET", "meetings/deleted", a.listDeletedMeetings)
	route("GET", "people", a.listPeople)
	route("GET", "people/me", a.getPerson)
	route("PUT", "people/me", a.putPerson)
	route("DELETE", "people/me", a.deletePerson)
	route("GET", "guests", a.listGuests)
	route("PUT", "guests/{id}", a.putGuest)
	route("DELETE", "guests/{id}", a.deleteGuest)
	route("PUT", "guests/{id}/voice", a.putGuestVoice)
	route("DELETE", "guests/{id}/voice", a.deleteGuestVoice)
	route("PUT", "guests/{id}/voiceprint", a.putGuestVoiceprint)
	route("POST", "guests/{id}/claim", a.claimGuest)
	route("GET", "voices", func(w http.ResponseWriter, r *http.Request, who store.Actor) error {
		voices, err := a.store.ListVoices(r.Context(), who)
		if err == nil {
			if voices == nil {
				voices = []store.Voice{}
			}
			reply(w, http.StatusOK, map[string][]store.Voice{"voices": voices})
		}
		return err
	})
	route("GET", "voiceprints", a.listVoiceprints)
	route("PUT", "voiceprints/me", a.putVoiceprint)
	route("GET", "voices/{id}", a.getVoice)
	route("PUT", "voices/me", a.putVoice)
	route("DELETE", "voices/me", func(w http.ResponseWriter, r *http.Request, who store.Actor) error {
		if err := a.store.DeleteVoice(r.Context(), who); err != nil {
			return err
		}
		w.WriteHeader(http.StatusNoContent)
		return nil
	})
}

type listInput struct {
	Q      string `json:"q,omitempty" jsonschema:"Case-insensitive search across title, names, notes and transcript."`
	Offset int64  `json:"offset,omitempty" jsonschema:"Number of results to skip, default 0."`
	Limit  *int64 `json:"limit,omitempty" jsonschema:"Page size from 1 to 100, default 30."`
}

// size checks the page and returns its limit.
func (in listInput) size() (int64, error) {
	limit := int64(30)
	if in.Limit != nil {
		limit = *in.Limit
	}
	if limit < 1 || limit > 100 || in.Offset < 0 {
		return 0, invalid("offset must be nonnegative and limit must be between 1 and 100")
	}
	return limit, nil
}

func (a *API) list(ctx context.Context, who store.Actor, in listInput) (store.MeetingList, error) {
	limit, err := in.size()
	if err != nil {
		return store.MeetingList{}, err
	}
	if !validText(in.Q) {
		return store.MeetingList{}, invalid("invalid search text")
	}
	result, err := a.store.ListMeetings(ctx, who, in.Q, in.Offset, limit)
	if result.Meetings == nil {
		result.Meetings = []store.MeetingSummary{}
	}
	return result, err
}

func pageInput(q url.Values) (listInput, error) {
	in := listInput{Q: q.Get("q")}
	if q.Has("offset") {
		offset, err := strconv.ParseInt(q.Get("offset"), 10, 64)
		if err != nil {
			return in, invalid("offset must be an integer")
		}
		in.Offset = offset
	}
	if q.Has("limit") {
		limit, err := strconv.ParseInt(q.Get("limit"), 10, 64)
		if err != nil {
			return in, invalid("limit must be an integer")
		}
		in.Limit = &limit
	}
	return in, nil
}

func (a *API) listHTTP(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	in, err := pageInput(r.URL.Query())
	if err != nil {
		return err
	}
	result, err := a.list(r.Context(), who, in)
	if err == nil {
		reply(w, http.StatusOK, result)
	}
	return err
}

func (a *API) get(ctx context.Context, who store.Actor, id string) (store.MeetingRecord, error) {
	id = canonicalUUID(id)
	if id == "" {
		return store.MeetingRecord{}, store.ErrNotFound
	}
	return a.store.GetMeeting(ctx, who, id)
}

func (a *API) putMeeting(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("uuid"))
	if id == "" {
		return store.ErrNotFound
	}
	var input struct {
		Meeting *store.Meeting `json:"meeting"`
		Version *int64         `json:"version"`
	}
	if err := decodeBody(w, r, &input, maxExport); err != nil {
		return err
	}
	if input.Version == nil || *input.Version < 0 || input.Meeting == nil {
		return invalid("include a meeting and a nonnegative version")
	}
	input.Meeting.UUID = canonicalUUID(input.Meeting.UUID)
	if input.Meeting.UUID != id {
		return invalid("meeting uuid must match the requested uuid")
	}
	if err := validateMeeting(input.Meeting); err != nil {
		return err
	}
	result, err := a.store.PutMeeting(r.Context(), who, *input.Meeting, *input.Version)
	if err == nil {
		reply(w, http.StatusOK, result)
	}
	return err
}

func (a *API) getVoice(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	pcm, err := a.store.GetVoice(r.Context(), who, id)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Length", strconv.Itoa(len(pcm)))
	_, _ = w.Write(pcm)
	return nil
}

func (a *API) putVoice(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	var input struct {
		Name          string `json:"name"`
		Consent       bool   `json:"consent"`
		PCM           string `json:"pcm"`
		PersonVersion *int64 `json:"personVersion"`
	}
	if err := decodeBody(w, r, &input, 3<<20); err != nil {
		return err
	}
	if !input.Consent {
		return invalid("sharing a voice reference requires explicit consent")
	}
	if !nonblankText(input.Name) || len(input.Name) > 512 {
		return invalid("include an enrollment name")
	}
	pcm, err := decodePCM(input.PCM)
	if err != nil {
		return err
	}
	voice, err := a.store.PutVoice(r.Context(), who, input.Name, pcm, input.PersonVersion)
	if err == nil {
		reply(w, http.StatusOK, voice)
	}
	return err
}

func decodePCM(encoded string) ([]byte, error) {
	pcm, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if size := len(pcm); err != nil || size%2 != 0 || size < 5*store.PCMBytesPerSecond || size > 60*store.PCMBytesPerSecond {
		return nil, invalid("provide 5 to 60 seconds of 16 kHz signed 16-bit little-endian mono PCM")
	}
	return pcm, nil
}

func (a *API) public(ctx context.Context, err error) (int, error) {
	var bad invalid
	switch {
	case errors.As(err, &bad):
		return http.StatusBadRequest, bad
	case errors.Is(err, errTooLarge):
		return http.StatusRequestEntityTooLarge, errTooLarge
	case errors.Is(err, errIdentity):
		return http.StatusForbidden, errIdentity
	case errors.Is(err, store.ErrNotFound):
		return http.StatusNotFound, store.ErrNotFound
	case errors.Is(err, store.ErrConflict):
		return http.StatusConflict, store.ErrConflict
	case errors.Is(err, store.ErrPersonConflict):
		return http.StatusConflict, store.ErrPersonConflict
	case errors.Is(err, store.ErrVoiceprintShared):
		return http.StatusConflict, store.ErrVoiceprintShared
	default:
		// PostgreSQL error detail can contain values from the user's export.
		a.log.ErrorContext(ctx, "cheerio storage operation failed")
		return http.StatusInternalServerError, errors.New("Cheerio is temporarily unavailable")
	}
}
