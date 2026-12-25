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
		"speakerNames": []map[string]any{{"from": label, "to": "Ana", "isOwner": true}},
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

func line(label, channel string, mine bool) store.Segment {
	return store.Segment{DisplayLabel: &label, Channel: channel, IsOwner: &mine}
}

func TestRename(t *testing.T) {
	in := []store.Segment{line("Speaker 2", "me", false), line("Speaker 2", "them", false),
		line("Ana", "me", false), line("Ana", "them", false), line("Me", "me", true)}
	yes, no := true, false
	for _, tc := range []struct {
		name     string
		changes  []renameInput
		want     string // empty if refused
		disowned bool
	}{
		{"one channel", []renameInput{{From: "Speaker 2", Channel: "them", To: "Cy"}}, "Speaker 2,Cy,Ana,Ana,Me*", false},
		{"each channel", []renameInput{{From: "Speaker 2", Channel: "me", To: "Ben"}, {From: "Speaker 2", Channel: "them", To: "Cy"}}, "Ben,Cy,Ana,Ana,Me*", false},
		{"both channels", []renameInput{{From: "Ana", To: "Anna"}}, "Speaker 2,Speaker 2,Anna,Anna,Me*", false},
		{"swap", []renameInput{{From: "Ana", To: "Me", IsOwner: &yes}, {From: "Me", To: "Ana", IsOwner: &no}}, "Speaker 2,Speaker 2,Me*,Me*,Ana", true},
		{"own name", []renameInput{{From: "Me", To: "Dee", IsOwner: &yes}}, "Speaker 2,Speaker 2,Ana,Ana,Dee*", false},
		{"own lines unclear", []renameInput{{From: "Me", To: "Dee"}}, "", false},
		{"numbered on both", []renameInput{{From: "Speaker 2", To: "Cy"}}, "", false},
		{"bad channel", []renameInput{{From: "Ana", Channel: "other", To: "Cy"}}, "", false},
		{"overlap", []renameInput{{From: "Ana", To: "Cy"}, {From: "Ana", Channel: "me", To: "Di"}}, "", false},
		{"missing", []renameInput{{From: "Me", Channel: "them", To: "Cy"}}, "", false},
	} {
		out, disowned, err := rename(in, tc.changes)
		var got []string
		for _, s := range out {
			mark := ""
			if *s.IsOwner {
				mark = "*"
			}
			got = append(got, *s.DisplayLabel+mark)
		}
		if strings.Join(got, ",") != tc.want || disowned != tc.disowned || (err != nil) != (tc.want == "") {
			t.Errorf("%s: %v %v %v", tc.name, got, disowned, err)
		}
	}
	if *in[2].DisplayLabel != "Ana" || *in[4].DisplayLabel != "Me" || !*in[4].IsOwner {
		t.Error("changed the original")
	}
}

// A guest's words filed under the user must not leave the user their tasks.
func TestDisownedLinesNeedActionItems(t *testing.T) {
	repo := &fakeRepository{}
	request(t, testRoutes(repo, testIdentity), owner, "PUT", meetingPath, meetingJSON, 200)
	mine := line("Me", "me", true)
	mine.Text, mine.StartTime, mine.EndTime = new("I will send it"), new(0.0), new(1.0)
	repo.meeting.Meeting.Segments = []store.Segment{mine}
	repo.meeting.Meeting.ActionItems = []store.ActionItem{{Text: "Send it", IsOwner: new(true), Disposition: "actionable"}}
	c := connectEditor(t, repo, owner)
	args := map[string]any{"uuid": testUUID, "version": 1, "speakerNames": []map[string]any{{"from": "Me", "to": "Cy", "isOwner": false}}}
	if got := callMCP(t, c, "update_cheerio_meeting", args, true); !strings.Contains(got, "actionItems") || repo.meeting.Version != 1 {
		t.Fatal(got)
	}
	args["actionItems"] = []map[string]any{{"text": "Send it", "owner": "Cy"}}
	callMCP(t, c, "update_cheerio_meeting", args, false)
	if m := repo.meeting.Meeting; *m.Segments[0].IsOwner || *m.ActionItems[0].IsOwner {
		t.Fatal("still the user's")
	}
}

func TestRenameLimitsTotalSize(t *testing.T) {
	in := make([]store.Segment, 100)
	for i := range in {
		in[i] = line("Ana", "me", false)
	}
	for size, want := range map[int]error{maxExport / 100: nil, maxExport/100 + 1: errTooLarge} {
		if _, _, err := rename(in, []renameInput{{From: "Ana", To: strings.Repeat("x", size)}}); err != want {
			t.Errorf("%d bytes: %v", size, err)
		}
	}
}
