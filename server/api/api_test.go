package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
)

func TestPropertyNamesAreASCIIAndValuesSupportUnicode(t *testing.T) {
	for data, want := range map[string]bool{
		`{"meeting":{"title":"Café ☕"}}`: true,
		`{"meeting":{"café":"Title"}}`:   false,
	} {
		if uniqueKeys(json.NewDecoder(strings.NewReader(data))) != want {
			t.Errorf("unexpected property validation for %s", data)
		}
	}
}

const meetingJSON = `{"version":0,"meeting":{
	"uuid":"01234567-89ab-cdef-0123-456789abcdef","title":"Test meeting","kind":"meeting",
	"startedAt":"2026-01-02T03:04:05Z","endedAt":"2026-01-02T03:09:05Z",
	"roughNotes":"Example notes","actionItems":[{"text":"Call back","isOwner":true,"disposition":"actionable"}],
	"segments":[{"displayLabel":"Speaker","channel":"me","startTime":0,"endTime":2.5,"text":"Example transcript","isOwner":true}]
}}`

const meetingPath = "meetings/" + testUUID

var (
	owner     = store.Actor{Subject: "user+one", Team: "test/group"}
	teammate  = store.Actor{Subject: "user-two", Team: owner.Team}
	otherTeam = store.Actor{Subject: owner.Subject, Team: "another-group"}
)

type actorKey struct{}

func testIdentity(ctx context.Context) (store.Actor, string, error) {
	who, _ := ctx.Value(actorKey{}).(store.Actor)
	return who, "Example", nil
}

func testRoutes(repo Repository, identity Identity) http.Handler {
	mux := http.NewServeMux()
	New(repo, identity, slog.New(slog.DiscardHandler)).Routes(mux, "/", func(h http.Handler) http.Handler { return h })
	return mux
}

func request(t *testing.T, server http.Handler, actor store.Actor, method, path, body string, code int, headers ...http.Header) *httptest.ResponseRecorder {
	t.Helper()
	ctx := context.WithValue(t.Context(), actorKey{}, actor)
	r := httptest.NewRequestWithContext(ctx, method, "/api/"+path, strings.NewReader(body))
	if len(headers) > 0 {
		r.Header = headers[0]
	}
	w := httptest.NewRecorder()
	server.ServeHTTP(w, r)
	if w.Code != code || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("%s %s: got status %d with cache policy %q, want %d and no-store", method, path, w.Code, w.Header().Get("Cache-Control"), code)
	}
	return w
}

func TestAllRoutesRequireVerifiedIdentity(t *testing.T) {
	for _, identity := range []Identity{nil, testIdentity, func(context.Context) (store.Actor, string, error) {
		return owner, "", errors.New("expired")
	}} {
		server := testRoutes(nil, identity)
		for _, who := range []store.Actor{{}, {Subject: owner.Subject}, {Team: owner.Team}} {
			for _, route := range []struct{ method, path string }{
				{"GET", "me"}, {"GET", "meetings"}, {"GET", meetingPath}, {"PUT", meetingPath},
				{"DELETE", meetingPath + "?version=1"}, {"GET", "meetings/deleted"},
				{"GET", "voices"}, {"GET", "voices/" + testUUID}, {"PUT", "voices/me"}, {"DELETE", "voices/me"},
				{"GET", "voiceprints"}, {"PUT", "voiceprints/me"}, {"PUT", "guests/" + testUUID + "/voiceprint"},
				{"GET", "people"}, {"GET", "people/me"}, {"PUT", "people/me"}, {"DELETE", "people/me"},
				{"GET", "guests"}, {"PUT", "guests/" + testUUID}, {"DELETE", "guests/" + testUUID},
				{"PUT", "guests/" + testUUID + "/voice"}, {"DELETE", "guests/" + testUUID + "/voice"}, {"POST", "guests/" + testUUID + "/claim"},
			} {
				request(t, server, who, route.method, route.path, "", 403)
			}
		}
	}
}

func TestAccountPreconditionsOnlyRestrictAccess(t *testing.T) {
	server := testRoutes(&fakeRepository{}, testIdentity)
	header := http.Header{"X-Cheerio-Subject": {"user%2Bone"}, "X-Cheerio-Team": {"test%2Fgroup"}}
	request(t, server, owner, "GET", "me", "", 200, header)
	request(t, server, teammate, "GET", "meetings", "", 403, header)
	request(t, server, otherTeam, "DELETE", "voices/me", "", 403, header)
	request(t, server, store.Actor{}, "GET", "me", "", 403, header)
	for _, h := range []http.Header{
		{"X-Cheerio-Subject": {"user%2Bone"}},
		{"X-Cheerio-Team": {"test%2Fgroup"}},
		{"X-Cheerio-Subject": {"user+one", "user+one"}, "X-Cheerio-Team": {"test/group"}},
		{"X-Cheerio-Subject": {"%"}, "X-Cheerio-Team": {"test/group"}},
	} {
		request(t, server, owner, "PUT", "voices/me", "", 403, h)
	}
}

func TestMeetingRetriesVersionsAndPrivacy(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	for range 2 {
		w := request(t, server, owner, "PUT", meetingPath, meetingJSON, 200)
		var saved store.MeetingRecord
		if err := json.Unmarshal(w.Body.Bytes(), &saved); err != nil || saved.Version != 1 || saved.Meeting.UUID != testUUID {
			t.Fatalf("unexpected result on retry: %+v, %v", saved, err)
		}
	}
	request(t, server, owner, "GET", strings.ToLower(meetingPath), "", 200)
	edited := strings.Replace(meetingJSON, "Test meeting", "Edited", 1)
	request(t, server, owner, "PUT", meetingPath, edited, 409)
	edited = strings.Replace(edited, `"version":0`, `"version":1`, 1)
	for _, who := range []store.Actor{teammate, otherTeam} {
		request(t, server, who, "GET", meetingPath, "", 404)
		request(t, server, who, "PUT", meetingPath, edited, 404)
		w := request(t, server, who, "GET", "meetings?q=test", "", 200)
		if strings.TrimSpace(w.Body.String()) != `{"meetings":[],"total":0}` {
			t.Error("private summary escaped its owner")
		}
	}
	w := request(t, server, owner, "GET", "meetings?q=TEST&limit=1&offset=0", "", 200)
	if !strings.Contains(w.Body.String(), "Test meeting") || strings.Contains(w.Body.String(), "Example transcript") {
		t.Error("list should contain only summaries")
	}
	request(t, server, owner, "PUT", meetingPath, edited, 200)
	if repo.meeting.Version != 2 || repo.meeting.Meeting.Title != "Edited" {
		t.Error("edit not stored")
	}
	for _, q := range []string{"limit=101", "limit=0", "offset=-1", "limit=a", "offset=a", "q=%00"} {
		request(t, server, owner, "GET", "meetings?"+q, "", 400)
	}
}

func TestMeetingValidation(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	title := strings.Repeat("é", 2048)
	for _, tc := range []struct{ from, to string }{
		{"Test meeting", title + "x"}, {"Test meeting", "   "}, {"Test meeting", `bad\u0000text`},
		{"01234567", "11234567"}, {`"version":0,`, ""}, {`"version":0`, `"version":0,"Version":1`},
		{`"version":0`, `"version":-1`}, {`"kind":"meeting"`, `"kind":"note"`},
		{`"kind":"meeting"`, `"kind":"directive"`},
		{`"endedAt"`, `"audio"`}, {"03:09:05Z", "03:03:05Z"}, {"03:09:05Z", "03:09:05.000Z"},
		{`"roughNotes"`, `"rawAudio"`}, {`"isOwner":true`, `"isOwner":false`},
		{`"channel":"me"`, `"channel":"unknown"`}, {`"startTime":0`, `"startTime":3`},
		{`"endTime":2.5`, `"endTime":null`},
	} {
		request(t, server, owner, "PUT", meetingPath, strings.Replace(meetingJSON, tc.from, tc.to, 1), 400)
	}
	request(t, server, owner, "PUT", meetingPath, meetingJSON+"{}", 400)
	request(t, server, owner, "PUT", meetingPath, strings.Repeat(" ", (8<<20)+1), 413)
	if repo.meeting.Version != 0 {
		t.Fatal("invalid meeting reached storage")
	}
	request(t, server, owner, "PUT", meetingPath, strings.Replace(meetingJSON, "Test meeting", title, 1), 200)
}

func voiceBody(name string, consent bool, size int) string {
	return fmt.Sprintf(`{"name":%q,"consent":%t,"pcm":"%s"}`, name, consent, base64.StdEncoding.EncodeToString(make([]byte, size)))
}

func TestConsentAndVoiceValidation(t *testing.T) {
	const minSize, maxSize = 5 * store.PCMBytesPerSecond, 60 * store.PCMBytesPerSecond
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	name := strings.Repeat("é", 256)
	valid := voiceBody(name, true, minSize)
	for _, body := range []string{
		voiceBody(name+"x", true, minSize), voiceBody(" ", true, minSize), voiceBody(name, false, minSize),
		strings.Replace(valid, `"consent":true,`, "", 1),
		strings.Replace(valid, `"consent":true`, `"CONSENT":false,"consent":true`, 1),
		voiceBody(name, true, minSize-2), voiceBody(name, true, minSize+1), voiceBody(name, true, maxSize+2),
		`{"consent":true,"name":"Test","pcm":"!!"}`,
	} {
		request(t, server, owner, "PUT", "voices/me", body, 400)
	}
	request(t, server, owner, "PUT", "voices/me", strings.Repeat(" ", (3<<20)+1), 413)
	if len(repo.pcm) > 0 {
		t.Fatal("invalid sample reached storage")
	}
	request(t, server, owner, "PUT", "voices/me", valid, 200)
	request(t, server, owner, "PUT", "voices/me", voiceBody(name, true, maxSize), 200)
	request(t, server, owner, "PUT", "voices/me", strings.Replace(valid, "{", `{"personVersion":3,`, 1), 409)
}

func TestVoiceTeamVisibilityAndWithdrawal(t *testing.T) {
	server := testRoutes(&fakeRepository{}, testIdentity)
	const size = 5 * store.PCMBytesPerSecond
	request(t, server, owner, "PUT", "voices/me", voiceBody("Example", true, size), 200)
	for _, who := range []store.Actor{owner, teammate, otherTeam} {
		w := request(t, server, who, "GET", "voices", "", 200)
		var roster struct{ Voices []store.Voice }
		if err := json.Unmarshal(w.Body.Bytes(), &roster); err != nil || roster.Voices == nil || strings.Contains(w.Body.String(), "pcm") {
			t.Fatal("invalid roster")
		}
		if who == otherTeam {
			if len(roster.Voices) != 0 {
				t.Error("voice metadata crossed teams")
			}
			request(t, server, who, "GET", "voices/"+testUUID, "", 404)
		} else if len(roster.Voices) != 1 || roster.Voices[0].Mine != (who == owner) {
			t.Error("incorrect enrollment ownership")
		}
	}
	request(t, server, teammate, "DELETE", "voices/me", "", 204)
	w := request(t, server, teammate, "GET", "voices/"+testUUID, "", 200)
	if w.Header().Get("Content-Type") != "application/octet-stream" || !bytes.Equal(w.Body.Bytes(), make([]byte, size)) {
		t.Fatal("unexpected sample download")
	}
	request(t, server, owner, "DELETE", "voices/me", "", 204)
	request(t, server, teammate, "GET", "voices/"+testUUID, "", 404)
}
