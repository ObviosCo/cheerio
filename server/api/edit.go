package api

import (
	"context"
	"encoding/json"
	"regexp"
	"slices"

	"github.com/ObviosCo/cheerio/server/store"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// EditInstructions replaces Instructions for callers who may also edit.
const EditInstructions = Instructions + `
Use update_cheerio_meeting to correct a title, notes, summary, participants, action items or speaker names when the user asks. Read the meeting first and send its version. Transcript text, times and recordings cannot be changed.
An edit changes the server copy. The user's Mac or iPhone app may keep its own copy without the edit. If that app uploads its older copy, it reports a conflict instead of overwriting the edit.`

type actionItemInput struct {
	Text        string  `json:"text" jsonschema:"What needs to happen."`
	Owner       *string `json:"owner,omitempty" jsonschema:"Name of the person responsible, if known."`
	IsOwner     bool    `json:"isOwner,omitempty" jsonschema:"True if the signed-in user is responsible."`
	Disposition string  `json:"disposition,omitempty" jsonschema:"Keep the value from get_cheerio_meeting. Default followUp for a new item."`
}

type renameInput struct {
	From    string `json:"from" jsonschema:"The displayLabel in the transcript now."`
	Channel string `json:"channel,omitempty" jsonschema:"Only rename lines on this channel, me or them. Required when a numbered label such as Speaker 2 is on both, because those are different people."`
	To      string `json:"to" jsonschema:"The name to show instead."`
	IsOwner *bool  `json:"isOwner,omitempty" jsonschema:"True if this person is the signed-in user, false if not. Required when the lines are marked isOwner now."`
}

// Omitted fields keep their value. An empty list or text clears the field.
type updateInput struct {
	UUID             string             `json:"uuid" jsonschema:"The meeting UUID from list_cheerio_meetings."`
	Version          int64              `json:"version" jsonschema:"The version from get_cheerio_meeting. The edit fails if the meeting has changed since."`
	Title            *string            `json:"title,omitempty" jsonschema:"New title."`
	RoughNotes       *string            `json:"roughNotes,omitempty" jsonschema:"The user's own notes. Replaces all of them, so include the text to keep."`
	EnhancedNotes    *string            `json:"enhancedNotes,omitempty" jsonschema:"The Markdown summary. Replaces all of it."`
	ParticipantNames *[]string          `json:"participantNames,omitempty" jsonschema:"Everyone who took part. Replaces the list."`
	ActionItems      *[]actionItemInput `json:"actionItems,omitempty" jsonschema:"Replaces the list, so include the items to keep."`
	SpeakerNames     []renameInput      `json:"speakerNames,omitempty" jsonschema:"Speakers to rename on every transcript line they have."`
}

// MCPEditTools adds the tools that change the caller's own meetings. Offer it
// only to callers whose authorization includes editing, next to MCPTools.
func (a *API) MCPEditTools(s *mcp.Server, views View) {
	no := false
	addTool(a, s, views, "update-cheerio-meeting", &mcp.Tool{
		Name: "update_cheerio_meeting", Title: "Edit your synced meeting",
		Description: "Change the title, notes, summary, participants, action items or speaker names of one of your meetings. " +
			"Only the fields you send change. Read the meeting first and send its version. Returns the new version.",
		Annotations: &mcp.ToolAnnotations{IdempotentHint: true, OpenWorldHint: &no},
	}, a.update)
}

func (a *API) update(ctx context.Context, who store.Actor, in updateInput) (store.MeetingSummary, error) {
	if in.Version < 1 {
		return store.MeetingSummary{}, invalid("include the version from get_cheerio_meeting")
	}
	if in.Title == nil && in.RoughNotes == nil && in.EnhancedNotes == nil && in.ParticipantNames == nil &&
		in.ActionItems == nil && len(in.SpeakerNames) == 0 {
		return store.MeetingSummary{}, invalid("include at least one field to change")
	}
	current, err := a.get(ctx, who, in.UUID)
	if err != nil {
		return store.MeetingSummary{}, err
	}
	m := current.Meeting
	if in.Title != nil {
		m.Title = *in.Title
	}
	if in.RoughNotes != nil {
		m.RoughNotes = in.RoughNotes
	}
	if in.EnhancedNotes != nil {
		m.EnhancedNotes = in.EnhancedNotes
	}
	if in.ParticipantNames != nil {
		m.ParticipantNames = in.ParticipantNames
	}
	if in.ActionItems != nil {
		m.ActionItems = make([]store.ActionItem, len(*in.ActionItems))
		for i, item := range *in.ActionItems {
			if item.Disposition == "" {
				item.Disposition = "followUp"
			}
			m.ActionItems[i] = store.ActionItem{Text: item.Text, Owner: item.Owner, IsOwner: &item.IsOwner, Disposition: item.Disposition}
		}
	}
	var disowned bool
	m.Segments, disowned, err = rename(m.Segments, in.SpeakerNames)
	if err == nil && disowned && in.ActionItems == nil &&
		slices.ContainsFunc(m.ActionItems, func(item store.ActionItem) bool { return *item.IsOwner }) {
		// Some of the user's tasks may be this other person's.
		err = invalid("those lines are no longer the user's, so also send actionItems with the right owners")
	}
	if err != nil {
		if in.Version != current.Version {
			err = store.ErrConflict // the names may have changed since
		}
		return store.MeetingSummary{}, err
	}
	if err := validateMeeting(&m); err != nil {
		return store.MeetingSummary{}, err
	}
	// Apps send and receive exports of up to 8 MiB.
	if payload, err := json.Marshal(m); err != nil || len(payload) > maxExport-1024 {
		return store.MeetingSummary{}, errTooLarge
	}
	// The store compares versions under a lock. An identical retry succeeds.
	saved, err := a.store.PutMeeting(ctx, who, m, in.Version)
	if err != nil {
		return store.MeetingSummary{}, err
	}
	return store.MeetingSummary{
		UUID: saved.Meeting.UUID, Title: saved.Meeting.Title, StartedAt: saved.Meeting.StartedAt,
		EndedAt: saved.Meeting.EndedAt, Version: saved.Version, UpdatedAt: saved.UpdatedAt,
	}, nil
}

// rename applies every change to the original labels at once, so two
// speakers can swap names. It reports whether any line stopped being the
// user's own.
func rename(segments []store.Segment, changes []renameInput) (out []store.Segment, disowned bool, err error) {
	if len(changes) == 0 {
		return segments, false, nil
	}
	type speaker struct{ label, channel string }
	names := map[speaker]*renameInput{}
	for i := range changes {
		c := &changes[i]
		if (c.Channel != "" && c.Channel != "me" && c.Channel != "them") || !nonblankText(c.To) {
			return nil, false, invalid("give each speaker a new name, and a channel of me or them if you send one")
		}
		channels := []string{c.Channel}
		if c.Channel == "" {
			channels = []string{"me", "them"}
		}
		for _, channel := range channels {
			key := speaker{c.From, channel}
			if names[key] != nil {
				return nil, false, invalid("name each speaker once")
			}
			names[key] = c
		}
	}
	out = slices.Clone(segments)
	found := map[*renameInput]string{}
	added := 0
	for i, segment := range segments {
		c := names[speaker{*segment.DisplayLabel, segment.Channel}]
		if c == nil {
			continue
		}
		// The apps number unknown speakers separately on each channel. Any
		// other label is the same person on both.
		if channel, seen := found[c]; seen && channel != segment.Channel && numberedSpeaker.MatchString(c.From) {
			return nil, false, invalid("two different people have this label, send the channel to rename")
		}
		found[c] = segment.Channel
		// One long name can repeat on thousands of lines. Stop before
		// encoding a meeting that could never be saved.
		if added += len(c.To); added > maxExport {
			return nil, false, errTooLarge
		}
		out[i].DisplayLabel = &c.To
		if c.IsOwner != nil {
			out[i].IsOwner = c.IsOwner
			disowned = disowned || *segment.IsOwner && !*c.IsOwner
		} else if *segment.IsOwner {
			return nil, false, invalid("these lines are marked as the user's own, send isOwner to say if the new name is the user")
		}
	}
	if len(found) != len(changes) {
		return nil, false, invalid("a speaker to rename is not in this transcript")
	}
	return out, disowned, nil
}

var numberedSpeaker = regexp.MustCompile(`^Speaker [0-9]+$`)
