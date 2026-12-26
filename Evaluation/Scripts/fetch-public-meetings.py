#!/usr/bin/env python3
"""Downloads public meetings and turns them into cases for cheerio-eval.

    python3 Evaluation/Scripts/fetch-public-meetings.py ~/Cheerio-Evaluation/public [--split report] [--limit 1]

The meetings come from the AMI Meeting Corpus (CC BY 4.0, University of Edinburgh,
https://groups.inf.ed.ac.uk/ami/corpus/). Nothing downloaded belongs in this repository.

Each meeting becomes two cases: "room", from a microphone in the middle of the table,
and "call", from everyone's headsets mixed together. Voice samples come from a
different meeting of the same group, recorded on headsets. The last participant gets
no voice sample, so they are the guest nobody should name. Uses only the standard library.
"""

import argparse
import json
import pathlib
import re
import struct
import subprocess
import sys
import wave
import xml.etree.ElementTree as ET
import zipfile

MIRROR = "https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus"
ANNOTATIONS = "https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip"
# (meeting, a different meeting of the same group to take voice samples from).
# No group appears in both splits, so settings can't be fitted to a voice that is
# later reported on.
MEETINGS = {
    "report": [("ES2004a", "ES2004d"), ("IS1009a", "IS1009d"), ("TS3003a", "TS3003d"), ("EN2002a", "EN2002d"),
               ("ES2014a", "ES2014d")],
    "tune": [("ES2011a", "ES2011d"), ("IS1008a", "IS1008d"), ("TS3004a", "TS3004d")],
}
SAMPLE_SECONDS = 30
# Voice samples come from the first ten minutes, so only that much is downloaded.
SAMPLE_SOURCE_SECONDS = 600
RATE = 16000


def outside_repository(path):
    """Checked before every write, since a link can lead back into a repository."""
    real = path.resolve()
    if any((parent / ".git").exists() for parent in (real, *real.parents)):
        sys.exit(f"{real} is inside a git repository. Choose a folder outside one.")
    return path


def download(url, path, last_byte=None):
    outside_repository(path)
    if path.exists():
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    print(f"  {url.rsplit('/', 1)[1]}", flush=True)
    part = outside_repository(path.with_suffix(path.suffix + ".part"))
    # The university's server answers 503 when it's busy. curl waits longer each
    # time, about four minutes in all, which is also kinder to them.
    command = ["curl", "-sSfL", "--retry", "8", "-o", str(part), url]
    if last_byte:
        command += ["-r", f"0-{last_byte}"]
    subprocess.run(command, check=True)
    part.rename(path)


def number(value):
    """AMI leaves some times out. Those words and turns are skipped where a time is needed."""
    return float(value) if value else None


def local(tag):
    return tag.rsplit("}", 1)[-1]


class Annotations:
    def __init__(self, path):
        self.archive = zipfile.ZipFile(path)
        self.names = self.archive.namelist()

    def root(self, suffix):
        name = next((n for n in self.names if n.endswith(suffix)), None)
        return ET.fromstring(self.archive.read(name)) if name else None

    def speakers(self, meeting):
        """{agent letter: (person, headset number)}"""
        for item in self.root("corpusResources/meetings.xml").iter():
            if local(item.tag) == "meeting" and item.get("observation") == meeting:
                return {
                    s.get("nxt_agent"): (s.get("global_name"), int(s.get("channel")))
                    for s in item if local(s.tag) == "speaker"
                }
        sys.exit(f"{meeting} isn't in the AMI annotations")

    def words(self, meeting, agent):
        """[(start, end, text)]. Punctuation is joined to the word before it."""
        found = []
        for item in self.root(f"words/{meeting}.{agent}.words.xml"):
            if local(item.tag) != "w" or not item.text:
                continue
            if item.get("punc") == "true":
                if found:
                    start, end, text = found[-1]
                    found[-1] = (start, end, text + item.text)
                continue
            start, end = number(item.get("starttime")), number(item.get("endtime"))
            if start is None:
                start = found[-1][1] if found else 0.0
            found.append((start, end if end is not None else start, item.text))
        return found

    def turns(self, meeting, agent):
        """Stretches of speech, from word times so that pauses aren't counted as talking."""
        merged = []
        for start, end, text in self.words(meeting, agent):
            if merged and start - merged[-1][1] < 0.5:
                merged[-1][1] = max(end, merged[-1][1])
                merged[-1][2].append(text)
            else:
                merged.append([start, end, [text]])
        return [(s, e, " ".join(t)) for s, e, t in merged]

    def summary(self, meeting):
        root = self.root(f"abstractive/{meeting}.abssumm.xml")
        if root is None:
            return None
        sentences = {"decisions": [], "actions": []}
        for part in root.iter():
            if local(part.tag) in sentences:
                for sentence in part.iter():
                    text = re.sub(r"\s+", " ", sentence.text or "").strip()
                    if local(sentence.tag) == "sentence" and text and text.upper() not in ("NA", "N/A", "*NA*"):
                        sentences[local(part.tag)].append(text)
        if not any(sentences.values()):
            return None
        return {"decisions": sentences["decisions"], "actions": [{"text": t} for t in sentences["actions"]]}


def pcm(path):
    """16-bit mono samples from a WAV that may have been cut short by a partial download."""
    data = path.read_bytes()
    if data[:4] != b"RIFF":
        sys.exit(f"{path} isn't a WAV file")
    offset = 12
    while offset + 8 <= len(data):
        kind, size = data[offset:offset + 4], struct.unpack("<I", data[offset + 4:offset + 8])[0]
        body = offset + 8
        if kind == b"fmt ":
            _, channels, rate, _, _, bits = struct.unpack("<HHIIHH", data[body:body + 16])
            if (channels, rate, bits) != (1, RATE, 16):
                sys.exit(f"{path} is {channels} channel, {rate} Hz, {bits} bit. Expected 1, {RATE}, 16.")
        if kind == b"data":
            samples = data[body:body + size]
            return samples[:len(samples) // 2 * 2]
        offset = body + size + size % 2
    sys.exit(f"{path} has no audio")


def write_sample(annotations, meeting, agent, source, path):
    """Joins the person's longest stretches until there is about half a minute."""
    audio = pcm(source)
    available = len(audio) / 2 / RATE
    clips, total = [], 0.0
    longest_first = sorted(annotations.turns(meeting, agent), key=lambda t: t[0] - t[1])
    for start, end, _ in longest_first:
        if end > available or end - start < 1:
            continue
        end = min(end, start + SAMPLE_SECONDS - total)
        clips.append(audio[int(start * RATE) * 2:int(end * RATE) * 2])
        total += end - start
        if total >= SAMPLE_SECONDS:
            break
    if total < 5:
        return False
    with wave.open(str(outside_repository(path)), "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        out.writeframes(b"".join(clips))
    return True


def build(annotations, root, split, meeting, sampled):
    print(meeting, flush=True)
    downloads = root / "downloads"
    people = annotations.speakers(meeting)
    guest = sorted(people)[-1]
    known = {person: agent for agent, (person, _) in annotations.speakers(sampled).items()}

    samples = root / "voices" / sampled
    samples.mkdir(parents=True, exist_ok=True)
    voices = []
    for agent, (person, _) in sorted(people.items()):
        if agent == guest or person not in known:
            continue
        sample = samples / f"{person}.wav"
        if not sample.exists():
            channel = annotations.speakers(sampled)[known[person]][1]
            name = f"{sampled}.Headset-{channel}.wav"
            download(f"{MIRROR}/{sampled}/audio/{name}", downloads / f"start-{name}", SAMPLE_SOURCE_SECONDS * RATE * 2)
            if not write_sample(annotations, sampled, known[person], downloads / f"start-{name}", sample):
                print(f"  {person} barely speaks at the start of {sampled}, so they have no voice sample")
                continue
        voices.append({"name": person, "sample": f"../voices/{sampled}/{person}.wav"})

    turns = sorted((s, e, people[agent][0], text) for agent in people for s, e, text in annotations.turns(meeting, agent))
    # In the order they were said, so a "yeah" in the middle of someone's turn stays there.
    words = sorted((s, text) for agent in people for s, _, text in annotations.words(meeting, agent))
    for source, microphone in (("room", "Array1-01"), ("call", "Mix-Headset")):
        name = f"{meeting}.{microphone}.wav"
        download(f"{MIRROR}/{meeting}/audio/{name}", downloads / name)
        case = {
            "id": f"{meeting}-{source}", "meeting": meeting, "split": split, "source": source, "audio": f"../downloads/{name}",
            "voices": voices,
            "turns": [{"speaker": p, "start": s, "end": e} for s, e, p, _ in turns if e > s],
            "words": " ".join(text for _, text in words),
        }
        summary = annotations.summary(meeting)
        # Summaries start from the checked transcript, which is the same for both microphones.
        if summary and source == "call":
            case["summary"] = summary
            case["transcript"] = "\n".join(f"[{p}] {text}" for _, _, p, text in turns)
        folder = outside_repository(root / case["id"])
        folder.mkdir(exist_ok=True)
        outside_repository(folder / "case.json").write_text(json.dumps(case, indent=1))


def main():
    parser = argparse.ArgumentParser(description="Download public meetings for cheerio-eval.")
    parser.add_argument("folder", type=pathlib.Path)
    parser.add_argument("--split", choices=sorted(MEETINGS))
    parser.add_argument("--limit", type=int, help="only this many meetings from each split")
    options = parser.parse_args()
    root = outside_repository(options.folder.expanduser().resolve())

    archive = root / "downloads" / "annotations.zip"
    download(ANNOTATIONS, archive)
    annotations = Annotations(archive)
    for split in [options.split] if options.split else sorted(MEETINGS):
        for meeting, sampled in MEETINGS[split][:options.limit]:
            build(annotations, root, split, meeting, sampled)


if __name__ == "__main__":
    main()
