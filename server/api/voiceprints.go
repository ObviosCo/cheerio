package api

import (
	"encoding/base64"
	"encoding/binary"
	"math"
	"net/http"
	"regexp"

	"github.com/ObviosCo/cheerio/server/store"
)

// Voiceprints from different models can't be compared, so each one names the
// exact model and version that made it.
var modelPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,99}$`)

func (a *API) listVoiceprints(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	prints, err := a.store.ListVoiceprints(r.Context(), who)
	if err == nil {
		if prints == nil {
			prints = []store.SharedVoiceprint{}
		}
		reply(w, http.StatusOK, map[string][]store.SharedVoiceprint{"voiceprints": prints})
	}
	return err
}

// Sharing a voice for the first time needs consent. Replacing what is stored
// for a voice that is already shared names that voice instead, so an app can
// convert recordings without asking again or claiming a consent nobody gave.
func (a *API) putVoiceprint(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	var input struct {
		Model         string  `json:"model"`
		Vector        string  `json:"vector"`
		Consent       *bool   `json:"consent"`
		PersonVersion *int64  `json:"personVersion"`
		Replaces      *string `json:"replaces"`
	}
	if err := decodeBody(w, r, &input, 32<<10); err != nil {
		return err
	}
	print, err := decodeVoiceprint(input.Model, input.Vector)
	if err != nil {
		return err
	}
	var shared store.SharedVoiceprint
	if input.Replaces != nil {
		voice := canonicalUUID(*input.Replaces)
		if voice == "" || input.Consent != nil || input.PersonVersion != nil {
			return invalid("replaces must be a voice id, sent without consent or personVersion")
		}
		shared, err = a.store.ReplaceVoice(r.Context(), who, voice, print)
	} else {
		if input.Consent == nil || !*input.Consent {
			return invalid("sharing a voiceprint requires explicit consent")
		}
		if input.PersonVersion == nil || *input.PersonVersion < 1 {
			return invalid("include the confirmed personVersion")
		}
		shared, err = a.store.PutVoiceprint(r.Context(), who, print, *input.PersonVersion)
	}
	if err == nil {
		reply(w, http.StatusOK, shared)
	}
	return err
}

func (a *API) putGuestVoiceprint(w http.ResponseWriter, r *http.Request, who store.Actor) error {
	id := canonicalUUID(r.PathValue("id"))
	if id == "" {
		return store.ErrNotFound
	}
	var input struct {
		Model       string  `json:"model"`
		Vector      string  `json:"vector"`
		GuestAgreed *bool   `json:"guestAgreed"`
		AgreedIn    *string `json:"agreedInMeeting"`
		Version     *int64  `json:"version"`
		Replaces    *string `json:"replaces"`
	}
	if err := decodeBody(w, r, &input, 32<<10); err != nil {
		return err
	}
	print, err := decodeVoiceprint(input.Model, input.Vector)
	if err != nil {
		return err
	}
	var guest store.Guest
	if input.Replaces != nil {
		voice := canonicalUUID(*input.Replaces)
		if voice == "" || input.GuestAgreed != nil || input.AgreedIn != nil || input.Version != nil {
			return invalid("replaces must be a voice id, sent without guestAgreed, agreedInMeeting or version")
		}
		guest, err = a.store.ConvertGuestVoice(r.Context(), who, id, voice, print)
	} else {
		if err := checkAgreement(input.GuestAgreed != nil && *input.GuestAgreed, input.Version, input.AgreedIn); err != nil {
			return err
		}
		guest, err = a.store.PutGuestVoiceprint(r.Context(), who, id, *input.Version, print, input.AgreedIn)
	}
	if err == nil {
		reply(w, http.StatusOK, guest)
	}
	return err
}

func decodeVoiceprint(model, encoded string) (store.Voiceprint, error) {
	if !modelPattern.MatchString(model) {
		return store.Voiceprint{}, invalid("name the model and version that made this voiceprint")
	}
	vector, err := base64.StdEncoding.Strict().DecodeString(encoded)
	usable := err == nil && len(vector)%4 == 0 && len(vector) >= 4*32 && len(vector) <= 4*2048
	zero := true
	for i := 0; usable && i < len(vector); i += 4 {
		value := float64(math.Float32frombits(binary.LittleEndian.Uint32(vector[i:])))
		usable = !math.IsNaN(value) && !math.IsInf(value, 0)
		zero = zero && value == 0
	}
	if !usable || zero {
		return store.Voiceprint{}, invalid("provide 32 to 2048 finite little-endian float32 values that are not all zero")
	}
	return store.Voiceprint{Model: model, Vector: vector}, nil
}
