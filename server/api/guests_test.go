package api

import (
	"encoding/base64"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
)

func TestGuestVoiceNeedsConfirmedAgreement(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	path := "guests/" + strings.ToLower(testUUID)
	if w := request(t, server, owner, "GET", "guests", "", 200); !strings.Contains(w.Body.String(), `"guests":[]`) {
		t.Fatalf("empty roster: %s", w.Body)
	}
	// A name never carries a voice with it.
	request(t, server, owner, "PUT", path, `{"name":"Client","version":0,"pcm":""}`, 400)
	request(t, server, owner, "PUT", "guests/me", `{"name":"Client","version":0}`, 404)
	request(t, server, owner, "PUT", path, `{"name":"Client","version":0}`, 200)
	if repo.guest.ID != testUUID || repo.guest.VoiceID != nil {
		t.Fatalf("unexpected guest: %+v", repo.guest)
	}
	pcm := func(size int) string { return base64.StdEncoding.EncodeToString(make([]byte, size)) }
	const size = 5 * store.PCMBytesPerSecond
	for _, body := range []string{
		fmt.Sprintf(`{"version":1,"pcm":%q}`, pcm(size)),
		fmt.Sprintf(`{"guestAgreed":false,"version":1,"pcm":%q}`, pcm(size)),
		fmt.Sprintf(`{"consent":true,"version":1,"pcm":%q}`, pcm(size)),
		fmt.Sprintf(`{"guestAgreed":true,"pcm":%q}`, pcm(size)),
		fmt.Sprintf(`{"guestAgreed":true,"agreedInMeeting":"first call","version":1,"pcm":%q}`, pcm(size)),
		fmt.Sprintf(`{"guestAgreed":true,"version":1,"pcm":%q}`, pcm(size-2)),
	} {
		request(t, server, owner, "PUT", path+"/voice", body, 400)
	}
	if repo.guest.VoiceID != nil {
		t.Fatal("unconfirmed voice reached storage")
	}
	request(t, server, owner, "PUT", path+"/voice", fmt.Sprintf(`{"guestAgreed":true,"version":1,"pcm":%q}`, pcm(size)), 200)
	if repo.agreed != nil {
		t.Fatal("the meeting is optional")
	}
	request(t, server, owner, "PUT", path+"/voice",
		fmt.Sprintf(`{"guestAgreed":true,"agreedInMeeting":%q,"version":2,"pcm":%q}`, strings.ToLower(testUUID), pcm(size)), 200)
	if repo.agreed == nil || *repo.agreed != testUUID {
		t.Fatal("lost the meeting where the guest agreed")
	}
	request(t, server, owner, "POST", path+"/claim", `{}`, 400)
	request(t, server, owner, "POST", path+"/claim", `{"version":2}`, 204)
	request(t, server, teammate, "DELETE", path+"/voice", "", 204)
	request(t, server, teammate, "DELETE", path, "", 204)
	if want := []string{"claim " + testUUID, "voice " + testUUID, "guest " + testUUID}; !slices.Equal(repo.calls, want) {
		t.Fatalf("got %v, want %v", repo.calls, want)
	}
}
