package api

import (
	"net/http"

	"github.com/ObviosCo/cheerio/server/store"
)

func (a *API) listGuests(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	guests, err := a.store.ListGuests(r.Context(), who)
	if err == nil {
		if guests == nil {
			guests = []store.Guest{}
		}
		reply(w, http.StatusOK, map[string][]store.Guest{"guests": guests})
	}
	return err
}

func (a *API) putGuest(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	name, version, err := decodeName(w, r)
	if err != nil {
		return err
	}
	guest, err := a.store.PutGuest(r.Context(), who, id, name, version)
	if err == nil {
		reply(w, http.StatusOK, guest)
	}
	return err
}

func (a *API) putGuestVoice(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	var input struct {
		GuestAgreed bool    `json:"guestAgreed"`
		AgreedIn    *string `json:"agreedInMeeting"`
		Version     *int64  `json:"version"`
		PCM         string  `json:"pcm"`
	}
	if err := decodeBody(w, r, &input, 3<<20); err != nil {
		return err
	}
	if err := checkAgreement(input.GuestAgreed, input.Version, input.AgreedIn); err != nil {
		return err
	}
	pcm, err := decodePCM(input.PCM)
	if err != nil {
		return err
	}
	guest, err := a.store.PutGuestVoice(r.Context(), who, id, *input.Version, pcm, input.AgreedIn)
	if err == nil {
		reply(w, http.StatusOK, guest)
	}
	return err
}

// checkAgreement also puts the optional meeting's UUID in its stored form.
func checkAgreement(agreed bool, version *int64, meeting *string) error {
	if !agreed {
		return invalid("confirm that this person agreed to share their voice")
	}
	if version == nil || *version < 1 {
		return invalid("include the confirmed version")
	}
	if meeting != nil {
		if *meeting = canonicalUUID(*meeting); *meeting == "" {
			return invalid("agreedInMeeting must be a meeting uuid")
		}
	}
	return nil
}

func (a *API) deleteGuest(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	if err := a.store.DeleteGuest(r.Context(), who, id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) deleteGuestVoice(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	if err := a.store.DeleteGuestVoice(r.Context(), who, id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// Only the signed-in account can say that a guest is them.
func (a *API) claimGuest(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	var input struct {
		Version *int64 `json:"version"`
	}
	if err := decodeBody(w, r, &input, 8<<10); err != nil {
		return err
	}
	if input.Version == nil || *input.Version < 1 {
		return invalid("include the confirmed version")
	}
	if err := a.store.ClaimGuest(r.Context(), who, id, *input.Version); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
