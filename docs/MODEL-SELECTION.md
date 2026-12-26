# Choosing local models

Cheerio gives three jobs to local models: transcription, speaker identification and
summaries. New models arrive every few months, and their published scores mostly come
from clean read speech, not meetings. This is how we decide whether one is better *for
Cheerio*. `Evaluation/` has the tool. Neither app depends on it, so a candidate can
be tried without shipping anything.

## What we use now

| Job | Model | In the app | Why |
|---|---|---|---|
| Transcription | Apple `SpeechTranscriber` | Part of the OS | Streams live, no download to bundle |
| Speakers | NVIDIA Sortformer v2.1, 6-bit, through FluidAudio 0.18.4 | 93 MB | Separates up to 4 voices on the Neural Engine |
| Summaries | Apple Foundation Models | Part of the OS | Structured output, no download to bundle |

These were chosen before this process existed. Their first scores are the baseline that
every candidate has to beat. When a model changes, update this table in the same pull request.

## The process

1. **Pick candidates.** Look when macOS or FluidAudio has a major release, when someone
   reports a kind of mistake we keep making, and otherwise every three months. Before
   spending time on a candidate, check that:
   - its license allows shipping it inside the app, and what attribution it needs
   - it runs offline on both the Mac and iPhone, or there is a reason to use it on one
   - it is published openly and can be pinned to exact files by checksum
   - its size is worth it. Everything we bundle is in every update people download.
2. **Add it to `Evaluation/Sources/cheerio-eval/Candidates.swift`.** One type and one line.
3. **Tune on `tune` meetings only.** Thresholds and prompts are chosen there.
4. **Run the current model and the candidate on the `report` meetings**, on the same Mac
   and OS version. Rerun the current one too: Apple's models change with the OS.
5. **Compare.** `cheerio-eval compare` applies the rule below.
6. **For summaries, read them blind.** `cheerio-eval review` shuffles both models' notes
   so the reader can't tell which is which. The reader's choice is final, because the
   automatic checks can't judge writing.
7. **Try it on an iPhone and in one real meeting**, then change the app in its own pull
   request, with the comparison table in the description.

## The rule

A candidate replaces the current model when all of these hold:

- It makes at least 10% fewer of the job's main mistake.
- It is better on more than half of the meetings, not just one long one, and both models
  finished at least four of the same ones.
- None of the job's costly mistakes got more common.
- It doesn't fail on more meetings.

| Job | Main mistake | Costly mistakes that may not increase |
|---|---|---|
| Transcription | Words wrong, missing or added | Names and terms missed |
| Speakers | Speech without the right name | Speech given a wrong name, guests given someone's name |
| Summaries | Decisions and actions missed | Actions given to the wrong person, numbers not in the transcript |

A wrong name is worse than no name: action items trust it, and nobody checks a name that
looks right. Speed, peak memory and size are in each report but have no fixed limit. A
one-hour meeting should still be fully processed in a few minutes on the oldest Mac we support.

## Measuring speakers

This is the only measure of speaker identification, for whole-meeting models and
voiceprint matching alike. It scores what a person sees, the names, weighted by seconds
of speech. Diarization error is reported next to it, to tell a model that confuses *when*
people spoke from one that confuses *who* they are.

### Changing a voiceprint model

A voiceprint only means something to the model that made it. So:

- Every stored or shared voiceprint carries the ID and version of its model, and prints
  from different models are never compared.
- Changing the model means making every voiceprint again from the original recording. A
  recording that was deleted, or that is on a lost device, means that person enrolls again.
- Until someone's new voiceprint exists, their speech is left unnamed. It is never matched
  with the old one.

Count that cost before switching: it falls on people, not on us. Changing the model that
decides who spoke *when* doesn't touch voiceprints, so prefer that when either would help.

## Test meetings

**Public.** `Evaluation/Scripts/fetch-public-meetings.py` downloads meetings from the
[AMI corpus](https://groups.inf.ed.ac.uk/ami/corpus/) (CC BY 4.0), so anyone can repeat a
result. It has four-person meetings, a table microphone and mixed headsets, voice samples
from another meeting, and one guest per meeting. Two gaps: samples were recorded the same
day in the same place, and many speakers aren't native English speakers.

**Private.** Public meetings don't sound like yours. Keep a few real ones, with everyone's
agreement, in a folder on your Mac outside any repository. **They never belong here or in
an issue, and neither do the reports, which contain what was said.** The tool refuses to
read or write inside a git repository. Aim for at least four `report` meetings that cover
what the public set lacks: a sample recorded on another device and day, 2 and 6 people,
similar voices, short turns, and your own names and jargon.

A meeting is a folder with a `case.json`. Leave out any answers you don't have, and it
won't be used for that job. If two folders are recordings of the same meeting, give both
the same `"meeting"` name, so it counts once:

```json
{
  "id": "weekly-1",
  "split": "report",
  "source": "call",
  "audio": "them.caf",
  "voices": [{ "name": "Ana", "sample": "ana.wav" }],
  "turns": [{ "speaker": "Ana", "start": 0.4, "end": 6.1 }],
  "words": "Every word, checked by ear.",
  "terms": ["Blue Harbor"],
  "transcript": "[Ana] Every word, checked by ear.",
  "owner": "Ana",
  "summary": {
    "decisions": ["Move the launch to March"],
    "actions": [{ "text": "Send the pricing sheet", "owner": "Ana" }]
  }
}
```

## Running it

From the repository root, on a Mac with Xcode 27, after `./Scripts/bootstrap.sh`:

```sh
python3 Evaluation/Scripts/fetch-public-meetings.py ~/Cheerio-Evaluation/public
eval="swift run -c release --package-path Evaluation cheerio-eval"
$eval list
$eval run --job transcription --cases ~/Cheerio-Evaluation/public --out ~/Cheerio-Evaluation/results
$eval run --job transcription --candidate parakeet-ultra --cases ~/Cheerio-Evaluation/public --out ~/Cheerio-Evaluation/results
$eval compare ~/Cheerio-Evaluation/results/transcription-apple-speech-report.json \
  ~/Cheerio-Evaluation/results/transcription-parakeet-ultra-report.json
```

Without Xcode, use the copy that the "Model evaluation" workflow builds. It is kept for 14
days. Fetch the speaker model with `./Scripts/fetch-models.sh`, then:

```sh
gh run download RUN_ID --repo ObviosCo/cheerio --name cheerio-eval --dir ~/cheerio-eval
tar -xzf ~/cheerio-eval/cheerio-eval.tar.gz -C ~/cheerio-eval
eval=~/cheerio-eval/cheerio-eval
```

`run` without `--candidate` measures the current model. Use `--split tune` while choosing
settings. Measure on a real Mac: CI's machines are virtual, so CI only checks that the
tool works.

## Worth trying first

As of December 2026. These are leads from other people's tests, not results.

- **Transcription:** Parakeet Ultra. FluidAudio measures
  [3.81% word errors](https://github.com/FluidInference/FluidAudio/blob/v0.18.4/Documentation/ASR/ParakeetUltra.md)
  on LibriSpeech's harder set, and
  [another test](https://get-inscribe.com/blog/apple-speech-api-benchmark.html) measured
  4.56% for Apple. Both are read speech, scored differently. It adds about 600 MB, so it
  needs a clear win. It would replace the pass after a meeting, not the live transcript.
- **Speakers:** Sortformer for turns with voiceprints for names. After that, NVIDIA's
  [Nemotron 3 Diarization](https://github.com/FluidInference/FluidAudio/blob/v0.18.4/Documentation/Diarization/Nemotron3.md)
  for turns. It separates 8 voices instead of 4, but the Core ML version needed
  requested access when FluidAudio 0.18.4 was released.
- **Summaries:** an open model exported for Core AI. macOS 27's
  [`LanguageModel` protocol](https://developer.apple.com/documentation/foundationmodels/running-a-core-ai-model-in-a-foundation-models-session)
  runs one through the session API Cheerio already uses. `SummarizationEngine` still
  accepts only Apple's model, so it has to be widened first.
