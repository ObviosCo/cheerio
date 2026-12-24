package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
)

func TestPersonValidation(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	for _, body := range []string{
		"", `{}`, `{"name":"Example"}`, `{"version":0}`, `{"name":" ","version":0}`, `{"name":"Example","version":-1}`,
		`{"name":"Two\nlines","version":0}`, `{"name":"Two\u2028lines","version":0}`, `{"name":"Example","version":0,"subject":"someone else"}`,
		`{"name":"Example","NAME":"Other","version":0}`, `{"name":"` + strings.Repeat("a", 513) + `","version":0}`,
	} {
		request(t, server, owner, "PUT", "people/me", body, 400)
	}
	request(t, server, owner, "PUT", "people/me", strings.Repeat(" ", (8<<10)+1), 413)
	if repo.person.Name != "" {
		t.Fatal("invalid name reached storage")
	}
	w := request(t, server, owner, "PUT", "people/me", `{"name":" Example ","version":0}`, 200)
	var saved store.Person
	if err := json.Unmarshal(w.Body.Bytes(), &saved); err != nil || saved.Name != "Example" || saved.Version != 1 {
		t.Fatalf("unexpected record: %s", w.Body)
	}
	w = request(t, server, owner, "PUT", "people/me", `{"name":"Stale","version":0}`, 409)
	if !strings.Contains(w.Body.String(), store.ErrPersonConflict.Error()) {
		t.Fatalf("unexpected conflict: %s", w.Body)
	}
}

func TestPeopleStayWithinTeamAndOwner(t *testing.T) {
	server := testRoutes(&fakeRepository{}, testIdentity)
	request(t, server, owner, "PUT", "people/me", `{"name":"Example","version":0}`, 200)
	for _, who := range []store.Actor{owner, teammate, otherTeam} {
		w := request(t, server, who, "GET", "people", "", 200)
		var roster struct{ People []store.Person }
		if err := json.Unmarshal(w.Body.Bytes(), &roster); err != nil || roster.People == nil {
			t.Fatal("invalid roster")
		}
		// Account identifiers never leave the server, only the record ID.
		if strings.Contains(w.Body.String(), owner.Subject) {
			t.Error("roster exposed an account identifier")
		}
		if who == otherTeam {
			if len(roster.People) != 0 {
				t.Error("identity crossed teams")
			}
		} else if len(roster.People) != 1 || roster.People[0].Mine != (who == owner) {
			t.Error("incorrect identity ownership")
		}
	}
	request(t, server, teammate, "GET", "people/me", "", 404)
	if w := request(t, server, owner, "GET", "people/me", "", 200); !strings.Contains(w.Body.String(), `"version":1`) {
		t.Fatalf("own record: %s", w.Body)
	}
	// There is no route that names another person.
	for _, method := range []string{"PUT", "DELETE"} {
		w := statusOf(t, server, teammate, method, "people/"+testUUID)
		if w != 404 && w != 405 {
			t.Errorf("%s on a teammate returned %d", method, w)
		}
	}
	request(t, server, teammate, "DELETE", "people/me", "", 204)
	if w := request(t, server, teammate, "GET", "people", "", 200); !strings.Contains(w.Body.String(), "Example") {
		t.Fatal("teammate withdrew someone else")
	}
	request(t, server, owner, "DELETE", "people/me", "", 204)
	if w := request(t, server, teammate, "GET", "people", "", 200); strings.Contains(w.Body.String(), "Example") {
		t.Fatal("withdrawn identity is still listed")
	}
}

func statusOf(t *testing.T, server http.Handler, who store.Actor, method, path string) int {
	t.Helper()
	w := httptest.NewRecorder()
	ctx := context.WithValue(t.Context(), actorKey{}, who)
	server.ServeHTTP(w, httptest.NewRequestWithContext(ctx, method, "/api/"+path, strings.NewReader(`{"name":"Imposter","version":1}`)))
	return w.Code
}
