# Cheerio — Spec

An open-source, single-user meeting-transcript app for macOS (and later iOS), built around the idea that a transcript is something an AI agent can act on, not just something you reread. Local models are how it gets there without a subscription or a third-party service: Apple's local models for speech and summarization, plus a bundled Sortformer model for telling speakers apart. Local use requires no account and has no telemetry.

## Problem

Meeting transcripts are already used as instructions for AI agents — record a call, or a session of thinking out loud, then paste the transcript into an agent and let it act on what was said. That workflow is manual today, and a chat box is the wrong container for it: prompt boxes are size-limited, whereas a transcript's whole value is being long-form. Granola-style AI notes handle the note-taking half of this well, but require sending your meetings to someone else's servers and paying a subscription for it. Apple now ships everything needed to do the note-taking locally — SpeechAnalyzer/SpeechTranscriber for transcription (macOS 26+) and the Foundation Models framework for summarization — which removes the subscription and the third party, and leaves room to build the second half: making the transcript something an agent can pick up directly instead of something you copy and paste.

## Goals (v1)

1. **Capture** — Record both sides of a meeting: microphone (you) and system audio (everyone else on Zoom/Meet/Teams), via Core Audio process taps. Works with any meeting app — no bots joining calls. When the call ends, recording stops after a warning the user can call off; an in-person recording never stops by itself.
2. **Transcribe** — Live, on-device transcription of both streams via SpeechTranscriber, labeled "Me" / "Them", with timestamps.
3. **Notes** — A Markdown scratchpad during the meeting: entered and rendered as Markdown, since rough notes want structure and that's what people expect a text box to accept now. Rough notes are first-class input. (Plain text is what's built today.)
4. **Enhance** — After the meeting, the on-device Foundation Model merges your rough notes with the transcript into structured enhanced notes: summary, key points, decisions, action items.
5. **Calendar** — Read today's events via EventKit; suggest recording when a meeting starts; attach notes to the event.
6. **Library** — Browse, search, and export past meetings (Markdown export).
7. **Speakers** — Tell people apart *within* a channel, not just Me vs Them: Sortformer diarization as a post-pass over the recorded audio, voices enrolled by name and recognized by voiceprint, and a per-meeting roster of who was there. Hand corrections outrank the model. Originally a v1 non-goal; it turned out to be the difference between a usable in-person transcript and one where three people are all "Me".
8. **Menu-bar first** — The `MenuBarExtra` is the primary surface, not a mirror of the sidebar: start, stop, and tell at a glance whether it's recording, without finding a window first. The window becomes the library — where you read, search, and correct. The reasoning is that the moment you need to start recording is the moment you have the least attention to spare, and it should cost one click from wherever you already are.
9. **Local review** — correct names and notes, export Markdown, or capture a directive for personal use.
10. **Optional server** — Sign in to a compatible Cheerio server to upload new meetings privately, which you can turn off before or after signing in. Sharing people with your team is a separate choice. Keep new meetings, edits and deletions the same on every device of one account while automatic sync is on. Upload existing meetings only when asked. Download without replacing local work. Ask when both sides changed the same part, or when a deletion would lose unsent edits. Treat remote action items as follow-ups. Never send whole meeting recordings or directive sessions. Each account controls its own shared name and voice. Teammates can share the name of someone without an account, and their voice once that person agrees. Withdrawal stops future downloads. See [Server sync](SERVER-SYNC.md).

## Optional server

The [open-source server](../server/README.md) provides private, versioned
meeting exports across devices and an assistant connection that is read-only
unless the operator allows edits. The
operator supplies PostgreSQL, a trusted identity provider and team membership.
Sharing names and short voice references is voluntary and separate from meeting sync.
Local recording and processing work without any server.

## Non-goals (v1)

- Requiring a hosted service for local recording or transcription
- Real-time speaker naming *during* a recording — diarization is a post-pass over the CAF files, so the live transcript shows Me/Them and names appear once the meeting stops
- More than four distinct speakers resolved per channel (Sortformer's hard limit)
- Meeting bots or calendar-service integrations beyond local EventKit
- Windows/Linux
- Public meeting links, whole-meeting audio uploads, sharing another person’s voice without their agreement or automatic backfill
- Local command execution, a bundled MCP helper or built-in remote automation
- iPad support

## iPhone development

The [iPhone app](IPHONE.md) targets Apple Intelligence-capable iPhones with iOS 27.
It records the room microphone and supports private Cheerio Server history. The
requirements below describe the released Mac app. Android and Windows are a
single deferred platform decision.

## Requirements

- macOS 27+, Apple Silicon
- Permissions: microphone, system audio capture (TCC), calendar (optional)
- Transcription model downloaded on first run via `AssetInventory` (one-time, per-locale)
- Speaker models (~108 MB, CC BY 4.0 — attribution in `THIRD-PARTY-NOTICES.md`) fetched at build time by `Scripts/fetch-models.sh` and bundled — never downloaded at runtime
- Distributed outside the Mac App Store. App Sandbox has to be off for process taps to capture anything at all, which makes the App Store unavailable; see [ARCHITECTURE.md](ARCHITECTURE.md#permissions--entitlements)

## Success criteria

- Zero-config record button that captures a Zoom call with no bot
- Starting a recording takes one click from the menu bar, without surfacing the window
- Whether a recording is running is answerable at a glance, with the app in the background
- Live transcript visible during the meeting with < 2s lag
- Enhanced notes generated in < 30s for a 60-minute meeting
- Audio optionally discarded after transcription (privacy default: keep 3 days)

## v2 candidates

- Pluggable summarization models via the `LanguageModel` protocol (WWDC26) — Claude, local MLX models
- Semantic search across meetings
- Real-time speaker naming during capture (streaming Sortformer alongside the engines, rather than a post-pass)
- Obsidian/Markdown folder auto-export
