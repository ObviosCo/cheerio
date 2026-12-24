package api

import (
	"net/http"
	"strings"
	"unicode"

	"github.com/ObviosCo/cheerio/server/store"
)

func (a *API) listPeople(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	people, err := a.store.ListPeople(r.Context(), who)
	if err == nil {
		if people == nil {
			people = []store.Person{}
		}
		reply(w, http.StatusOK, map[string][]store.Person{"people": people})
	}
	return err
}

func (a *API) getPerson(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	person, err := a.store.GetPerson(r.Context(), who)
	if err == nil {
		reply(w, http.StatusOK, person)
	}
	return err
}

// The path has no ID on purpose. An account can only ever name itself.
func (a *API) putPerson(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	name, version, err := decodeName(w, r)
	if err != nil {
		return err
	}
	person, err := a.store.PutPerson(r.Context(), who, name, version)
	if err == nil {
		reply(w, http.StatusOK, person)
	}
	return err
}

func (a *API) deletePerson(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	if err := a.store.DeletePerson(r.Context(), who); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func decodeName(w http.ResponseWriter, r *http.Request) (string, int64, error) {
	var input struct {
		Name    string `json:"name"`
		Version *int64 `json:"version"`
	}
	if err := decodeBody(w, r, &input, 8<<10); err != nil {
		return "", 0, err
	}
	if input.Version == nil || *input.Version < 0 {
		return "", 0, invalid("include a nonnegative version")
	}
	name := strings.TrimSpace(input.Name)
	// Teammates' apps show this name on one line next to their own labels.
	if !nonblankText(name) || len(name) > 512 || strings.ContainsFunc(name, breaksLine) {
		return "", 0, invalid("include a display name on one line")
	}
	return name, *input.Version, nil
}

// Unicode has separators that break a line without being control characters.
func breaksLine(r rune) bool {
	return unicode.In(r, unicode.Cc, unicode.Zl, unicode.Zp)
}
