package api

import (
	"math"
	"net/http"
	"strconv"

	"github.com/ObviosCo/cheerio/server/store"
)

// deleteMeeting requires the version the person saw. Assistants have no tool
// for this. Only the owner's own apps can delete.
func (a *API) deleteMeeting(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("uuid"))
	if id == "" {
		return store.ErrNotFound
	}
	version, err := strconv.ParseInt(r.URL.Query().Get("version"), 10, 64)
	if err != nil || version < 1 || version == math.MaxInt64 {
		return invalid("include the version to delete")
	}
	if err := a.store.DeleteMeeting(r.Context(), who, id, version); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) listDeletedMeetings(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	in, err := pageInput(r.URL.Query())
	if err != nil {
		return err
	}
	limit, err := in.size()
	if err != nil {
		return err
	}
	result, err := a.store.ListDeletedMeetings(r.Context(), who, in.Offset, limit)
	if err == nil {
		if result.Deleted == nil {
			result.Deleted = []store.Deletion{}
		}
		reply(w, http.StatusOK, result)
	}
	return err
}
