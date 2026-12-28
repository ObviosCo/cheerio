package api

import (
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
)

func TestMeetingDeletion(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	request(t, server, owner, "PUT", meetingPath, meetingJSON, 200)
	for _, query := range []string{"", "?version=", "?version=0", "?version=-1", "?version=9223372036854775807", "?version=a"} {
		request(t, server, owner, "DELETE", meetingPath+query, "", 400)
	}
	for _, who := range []store.Actor{teammate, otherTeam} {
		request(t, server, who, "DELETE", meetingPath+"?version=1", "", 404)
	}
	request(t, server, owner, "DELETE", "meetings/deleted?version=1", "", 404)
	request(t, server, owner, "DELETE", meetingPath+"?version=2", "", 409)
	request(t, server, owner, "GET", meetingPath, "", 200)

	if got := request(t, server, owner, "GET", "meetings/deleted", "", 200).Body.String(); strings.TrimSpace(got) != `{"deleted":[],"total":0}` {
		t.Fatalf("unexpected deletions: %s", got)
	}
	request(t, server, owner, "DELETE", strings.ToLower(meetingPath)+"?version=1", "", 204)
	request(t, server, owner, "GET", meetingPath, "", 404)
	got := request(t, server, owner, "GET", "meetings/deleted?offset=0&limit=100", "", 200).Body.String()
	if !strings.Contains(got, `"uuid":"`+testUUID+`","version":2`) || strings.Contains(got, "Test meeting") {
		t.Fatalf("unexpected deletions: %s", got)
	}
	if got := request(t, server, teammate, "GET", "meetings/deleted", "", 200).Body.String(); strings.Contains(got, testUUID) {
		t.Fatal("a deletion escaped its owner")
	}
	for _, query := range []string{"limit=101", "limit=0", "offset=-1", "limit=a", "offset=a"} {
		request(t, server, owner, "GET", "meetings/deleted?"+query, "", 400)
	}
}
