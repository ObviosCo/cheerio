package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ObviosCo/cheerio/server/store"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// Exercise discovery, schemas, calls and middleware through the SDK's wire
// protocol without a listening socket or any external identity provider.
func connectMCP(t *testing.T, repo Repository, identity Identity) *mcp.ClientSession {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	t.Cleanup(cancel)
	server := mcp.NewServer(&mcp.Implementation{Name: "cheerio", Version: "test"}, &mcp.ServerOptions{Instructions: Instructions})
	app := New(repo, identity, slog.New(slog.DiscardHandler))
	app.WithToolFailureWrapper(func(err error) error {
		if strings.Contains(err.Error(), "private database detail") {
			t.Error("database detail reached host error wrapper")
		}
		return errors.New("host service unavailable")
	}).MCPTools(server, nil)
	serverSide, clientSide := mcp.NewInMemoryTransports()
	s, err := server.Connect(ctx, serverSide, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	client := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "test"}, nil)
	c, err := client.Connect(ctx, clientSide, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

func callMCP(t *testing.T, c *mcp.ClientSession, name string, args map[string]any, wantError bool) string {
	t.Helper()
	r, err := c.CallTool(t.Context(), &mcp.CallToolParams{Name: name, Arguments: args})
	if err != nil || r.IsError != wantError {
		t.Fatalf("%s: result %+v, error %v", name, r, err)
	}
	content := r.StructuredContent
	if wantError {
		content = r.Content
	}
	b, err := json.Marshal(content)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

type unavailableMeetings struct{ Repository }

func (unavailableMeetings) ListMeetings(context.Context, store.Actor, string, int64, int64) (store.MeetingList, error) {
	return store.MeetingList{}, errors.New("private database detail")
}
func (unavailableMeetings) GetMeeting(context.Context, store.Actor, string) (store.MeetingRecord, error) {
	return store.MeetingRecord{}, errors.New("private database detail")
}

func TestToolFailureWrapper(t *testing.T) {
	c := connectMCP(t, unavailableMeetings{}, func(context.Context) (store.Actor, string, error) { return owner, "", nil })
	for name, input := range map[string]map[string]any{
		"list_cheerio_meetings": {},
		"get_cheerio_meeting":   {"uuid": testUUID},
	} {
		if !strings.Contains(callMCP(t, c, name, input, true), "host service unavailable") {
			t.Errorf("%s: missing host error", name)
		}
	}
	if strings.Contains(callMCP(t, c, "list_cheerio_meetings", map[string]any{"limit": 101}, true), "host service unavailable") {
		t.Error("validation counted as storage failure")
	}
}

func TestMCPReadOnlyOwnerIsolation(t *testing.T) {
	repo := &fakeRepository{}
	request(t, testRoutes(repo, testIdentity), owner, "PUT", meetingPath, meetingJSON, 200)
	for _, who := range []store.Actor{owner, teammate, otherTeam} {
		c := connectMCP(t, repo, func(context.Context) (store.Actor, string, error) { return who, "", nil })
		list, err := c.ListTools(t.Context(), nil)
		if err != nil || len(list.Tools) != 2 {
			t.Fatalf("tool list: %+v, %v", list, err)
		}
		expected := map[string]bool{"list_cheerio_meetings": true, "get_cheerio_meeting": true}
		for _, tool := range list.Tools {
			if !expected[tool.Name] || tool.Annotations == nil || !tool.Annotations.ReadOnlyHint {
				t.Fatalf("unexpected tool: %+v", tool)
			}
			delete(expected, tool.Name)
		}
		summary := callMCP(t, c, "list_cheerio_meetings", map[string]any{"q": "Test"}, false)
		detail := callMCP(t, c, "get_cheerio_meeting", map[string]any{"uuid": testUUID}, who != owner)
		if who == owner {
			if !strings.Contains(summary, testUUID) || strings.Contains(summary, "Example transcript") || !strings.Contains(detail, "Example transcript") {
				t.Fatal("owner did not receive separate summary and transcript")
			}
		} else if !strings.Contains(summary, `"total":0`) || !strings.Contains(detail, "not found") || strings.Contains(summary+detail, "Test meeting") || strings.Contains(summary+detail, "Example transcript") {
			t.Fatal("private meeting visible to a different team or subject")
		}
		callMCP(t, c, "list_cheerio_meetings", map[string]any{"limit": 101}, true)
	}
}

func TestMCPChecksIdentityOnEveryRequest(t *testing.T) {
	var revoked atomic.Bool
	c := connectMCP(t, &fakeRepository{}, func(context.Context) (store.Actor, string, error) {
		if revoked.Load() {
			return owner, "", errors.New("expired")
		}
		return owner, "", nil
	})
	if _, err := c.ListTools(t.Context(), nil); err != nil {
		t.Fatal(err)
	}
	revoked.Store(true)
	if _, err := c.ListTools(t.Context(), nil); err == nil {
		t.Error("tool discovery continued after revocation")
	}
	r, err := c.CallTool(t.Context(), &mcp.CallToolParams{Name: "list_cheerio_meetings", Arguments: map[string]any{}})
	if err == nil && !r.IsError {
		t.Error("tool call continued after revocation")
	}
}
