package api

import (
	"context"
	"log/slog"
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func connectEditor(t *testing.T, repo Repository, who store.Actor) *mcp.ClientSession {
	t.Helper()
	server := mcp.NewServer(&mcp.Implementation{Name: "cheerio", Version: "test"}, &mcp.ServerOptions{Instructions: EditInstructions})
	app := New(repo, func(context.Context) (store.Actor, string, error) { return who, "", nil }, slog.New(slog.DiscardHandler))
	app.MCPTools(server, nil)
	app.MCPEditTools(server, nil)
	serverSide, clientSide := mcp.NewInMemoryTransports()
	s, err := server.Connect(t.Context(), serverSide, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	c, err := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "test"}, nil).Connect(t.Context(), clientSide, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

func TestUpdateMeeting(t *testing.T) {
	repo := &fakeRepository{}
	request(t, testRoutes(repo, testIdentity), owner, "PUT", meetingPath, meetingJSON, 200)
	original := repo.meeting
	label := *original.Meeting.Segments[0].DisplayLabel
	edit := func(c *mcp.ClientSession, version int, wantError bool, fields map[string]any) string {
		t.Helper()
		args := map[string]any{"uuid": strings.ToLower(testUUID), "version": version}
		for k, v := range fields {
			args[k] = v
		}
		return callMCP(t, c, "update_cheerio_meeting", args, wantError)
	}
	notes := map[string]any{"roughNotes": "Changed"}
	for _, who := range []store.Actor{teammate, otherTeam} {
		if got := edit(connectEditor(t, repo, who), 1, true, notes); !strings.Contains(got, "not found") {
			t.Fatalf("another person's edit: %s", got)
		}
	}
	c := connectEditor(t, repo, owner)
	for name, fields := range map[string]map[string]any{
		"nothing":         {},
		"blank title":     {"title": " "},
		"blank name":      {"participantNames": []string{""}},
		"blank item":      {"actionItems": []map[string]any{{"text": ""}}},
		"someone's task":  {"actionItems": []map[string]any{{"text": "Go", "disposition": "actionable"}}},
		"unknown speaker": {"speakerNames": []map[string]any{{"from": "Nobody here", "to": "Ana"}}},
		"blank speaker":   {"speakerNames": []map[string]any{{"from": label, "to": ""}}},
		"twice":           {"speakerNames": []map[string]any{{"from": label, "to": "Ana"}, {"from": label, "to": "Ben"}}},
		"too large":       {"roughNotes": strings.Repeat("x", maxExport)},
	} {
		edit(c, 1, true, fields)
		if repo.meeting.Version != 1 {
			t.Fatalf("%s was saved", name)
		}
	}
	edit(c, 0, true, notes)
	if got := edit(c, 9, true, notes); !strings.Contains(got, "version conflict") {
		t.Fatalf("stale edit: %s", got)
	}

	got := edit(c, 1, false, notes)
	if !strings.Contains(got, `"version":2`) || strings.Contains(got, "segments") {
		t.Fatalf("unexpected answer: %s", got)
	}
	m := repo.meeting.Meeting
	if *m.RoughNotes != "Changed" || m.Title != original.Meeting.Title || len(m.Segments) != len(original.Meeting.Segments) ||
		len(m.ActionItems) != len(original.Meeting.ActionItems) {
		t.Fatalf("an omitted field changed: %+v", m)
	}
	if got := edit(c, 1, false, notes); !strings.Contains(got, `"version":2`) {
		t.Fatalf("identical retry: %s", got)
	}
	edit(c, 2, false, map[string]any{
		"title": "Renamed", "enhancedNotes": "# Summary", "participantNames": []string{"Ana", "Ben"},
		"actionItems":  []map[string]any{{"text": "Send the draft", "owner": "Ana"}},
		"speakerNames": []map[string]any{{"from": label, "to": "Ana"}},
	})
	if got := edit(c, 2, true, map[string]any{"speakerNames": []map[string]any{{"from": label, "to": "Ana"}}}); !strings.Contains(got, "version conflict") {
		t.Fatalf("repeated rename: %s", got)
	}
	m = repo.meeting.Meeting
	if m.Title != "Renamed" || *m.EnhancedNotes != "# Summary" || len(*m.ParticipantNames) != 2 ||
		m.ActionItems[0].Disposition != "followUp" || *m.ActionItems[0].IsOwner || *m.Segments[0].DisplayLabel != "Ana" ||
		*m.Segments[0].Text != *original.Meeting.Segments[0].Text {
		t.Fatalf("edit not saved: %+v", m)
	}
}

func TestRenameSwapsSpeakers(t *testing.T) {
	a, b := "Ana", "Ben"
	in := []store.Segment{{DisplayLabel: &a}, {DisplayLabel: &b}, {DisplayLabel: &a}}
	out, err := rename(in, []renameInput{{From: a, To: b}, {From: b, To: a}})
	if err != nil || *out[0].DisplayLabel != "Ben" || *out[1].DisplayLabel != "Ana" || *out[2].DisplayLabel != "Ben" || *in[0].DisplayLabel != "Ana" {
		t.Fatalf("%v %v", out, err)
	}
}

// The apps number unknown speakers separately for each audio channel.
func TestRenameKeepsChannelsApart(t *testing.T) {
	numbered, name := "Speaker 2", "Ana"
	in := []store.Segment{{DisplayLabel: &numbered, Channel: "me"}, {DisplayLabel: &numbered, Channel: "them"},
		{DisplayLabel: &name, Channel: "me"}, {DisplayLabel: &name, Channel: "them"}}
	labels := func(changes ...renameInput) string {
		out, err := rename(in, changes)
		if err != nil {
			return "refused"
		}
		var got []string
		for _, s := range out {
			got = append(got, *s.DisplayLabel)
		}
		return strings.Join(got, ",")
	}
	for want, changes := range map[string][]renameInput{
		"Speaker 2,Cy,Ana,Ana":          {{From: numbered, Channel: "them", To: "Cy"}},
		"Ben,Cy,Ana,Ana":                {{From: numbered, Channel: "me", To: "Ben"}, {From: numbered, Channel: "them", To: "Cy"}},
		"Speaker 2,Speaker 2,Anna,Anna": {{From: name, To: "Anna"}},
	} {
		if got := labels(changes...); got != want {
			t.Errorf("got %s, want %s", got, want)
		}
	}
	for _, changes := range [][]renameInput{
		{{From: numbered, To: "Cy"}},
		{{From: name, Channel: "other", To: "Cy"}},
		{{From: name, To: "Cy"}, {From: name, Channel: "me", To: "Di"}},
	} {
		if got := labels(changes...); got != "refused" {
			t.Errorf("accepted %v: %s", changes, got)
		}
	}
	if numbered != *in[0].DisplayLabel || numbered != *in[1].DisplayLabel {
		t.Error("changed the original")
	}
}
