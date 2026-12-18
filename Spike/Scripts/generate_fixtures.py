#!/usr/bin/env python3
"""Generate synthetic audio fixtures for the DabPlayer Phase 0 spike.

All source audio is synthesized here; no external or copyrighted audio is used.
Outputs deterministic WAV, MP3, and M4A files into Spike/Fixtures and writes a
manifest describing the measurable properties of each fixture.
"""

from __future__ import annotations

import json
import math
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

SAMPLE_RATE = 44_100
CHANNELS = 1
SAMPLE_WIDTH = 2

REPO_SPIKE_DIR = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_SPIKE_DIR / "Fixtures"

PAIR_FRAMES = SAMPLE_RATE // 2  # 0.5 s = 22,050 frames
MARKER_SECONDS = 3
MARKER_FRAMES = SAMPLE_RATE * MARKER_SECONDS

LONG_SECONDS = 15
LONG_FRAMES = SAMPLE_RATE * LONG_SECONDS

LONG_MARKER_SECONDS = 15
LONG_MARKER_FRAMES = SAMPLE_RATE * LONG_MARKER_SECONDS


def require_tool(name: str) -> str:
    path = shutil.which(name)
    if path is None:
        sys.exit(f"error: required tool '{name}' was not found on PATH")
    return path


def write_wav(path: Path, sample_fn) -> None:
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(CHANNELS)
        handle.setsampwidth(SAMPLE_WIDTH)
        handle.setframerate(SAMPLE_RATE)
        frames = bytearray()
        for index in range(sample_fn.frame_count):
            value = sample_fn(index)
            clipped = max(-1.0, min(1.0, value))
            frames += struct.pack("<h", int(round(clipped * 32767)))
        handle.writeframes(frames)


class Tone:
    def __init__(self, frequency: float, duration_frames: int, amplitude: float = 0.5):
        self.frequency = frequency
        self.frame_count = duration_frames
        self.amplitude = amplitude

    def __call__(self, index: int) -> float:
        t = index / SAMPLE_RATE
        return self.amplitude * math.sin(2.0 * math.pi * self.frequency * t)


class MarkerTrack:
    """Silence punctuated by short 1 kHz bursts at every 0.5 s boundary."""

    burst_frames = int(0.020 * SAMPLE_RATE)  # 20 ms
    interval_frames = SAMPLE_RATE // 2      # 0.5 s

    def __init__(self, duration_frames: int):
        self.frame_count = duration_frames

    def __call__(self, index: int) -> float:
        position_in_interval = index % self.interval_frames
        if position_in_interval >= self.burst_frames:
            return 0.0
        # Bursts start at 0.5 s, 1.0 s, ... so seeking is tested away from t=0.
        if index < self.interval_frames:
            return 0.0
        t = position_in_interval / SAMPLE_RATE
        return 0.6 * math.sin(2.0 * math.pi * 1000.0 * t)


def run(command: list[str]) -> None:
    subprocess.run(command, check=True)


def encode_lame_mp3(lame: str, source: Path, destination: Path) -> None:
    run([
        lame,
        "--quiet",
        "--cbr",
        "-b", "128",
        "--noreplaygain",
        str(source),
        str(destination),
    ])


def encode_no_lame_header_mp3(ffmpeg: str, source: Path, destination: Path) -> None:
    run([
        ffmpeg,
        "-hide_banner",
        "-loglevel", "error",
        "-y",
        "-i", str(source),
        "-c:a", "libmp3lame",
        "-b:a", "128k",
        "-write_xing", "0",
        "-id3v2_version", "0",
        "-write_id3v1", "0",
        "-map_metadata", "-1",
        "-fflags", "+bitexact",
        str(destination),
    ])


def encode_aac_m4a(ffmpeg: str, source: Path, destination: Path, *, faststart: bool) -> None:
    command = [
        ffmpeg,
        "-hide_banner",
        "-loglevel", "error",
        "-y",
        "-i", str(source),
        "-c:a", "aac",
        "-b:a", "128k",
        "-map_metadata", "-1",
        "-fflags", "+bitexact",
    ]
    if faststart:
        command += ["-movflags", "+faststart"]
    command.append(str(destination))
    run(command)


def parse_mp3_header(path: Path) -> dict:
    data = path.read_bytes()[:4096]
    result: dict = {}
    for tag in (b"Xing", b"Info"):
        offset = data.find(tag)
        if offset < 0:
            continue
        result["xing_or_info_tag"] = tag.decode("ascii")
        result["tag_offset"] = offset
        flags = int.from_bytes(data[offset + 4:offset + 8], "big")
        result["tag_flags"] = flags
        if flags & 0x1:
            result["tag_frames"] = int.from_bytes(data[offset + 8:offset + 12], "big")
        if flags & 0x2:
            result["tag_bytes"] = int.from_bytes(data[offset + 12:offset + 16], "big")
        lame_offset = offset + 120
        if data[lame_offset:lame_offset + 4] == b"LAME":
            result["has_lame_tag"] = True
            raw = int.from_bytes(data[lame_offset + 21:lame_offset + 24], "big")
            result["encoder_delay_frames"] = raw >> 12
            result["encoder_padding_frames"] = raw & 0xFFF
        else:
            result["has_lame_tag"] = False
        return result
    result["xing_or_info_tag"] = None
    result["has_lame_tag"] = False
    return result


def parse_mp4_atoms(path: Path) -> dict:
    data = path.read_bytes()
    return {
        "moov_offset": data.find(b"moov"),
        "mdat_offset": data.find(b"mdat"),
        "moov_before_mdat": data.find(b"moov") < data.find(b"mdat"),
    }


def wav_info(path: Path) -> dict:
    with wave.open(str(path), "rb") as handle:
        return {
            "sample_rate": handle.getframerate(),
            "channels": handle.getnchannels(),
            "bits_per_sample": handle.getsampwidth() * 8,
            "frames": handle.getnframes(),
            "duration_seconds": handle.getnframes() / handle.getframerate(),
        }


def main() -> None:
    lame = require_tool("lame")
    ffmpeg = require_tool("ffmpeg")

    FIXTURE_DIR.mkdir(parents=True, exist_ok=True)

    sources = {
        "pair_a.wav": Tone(440.0, PAIR_FRAMES),
        "pair_b.wav": Tone(880.0, PAIR_FRAMES),
        "markers_3s.wav": MarkerTrack(MARKER_FRAMES),
    }
    for name, generator in sources.items():
        write_wav(FIXTURE_DIR / name, generator)

    encode_lame_mp3(lame, FIXTURE_DIR / "pair_a.wav", FIXTURE_DIR / "pair_a_lame.mp3")
    encode_lame_mp3(lame, FIXTURE_DIR / "pair_b.wav", FIXTURE_DIR / "pair_b_lame.mp3")
    encode_lame_mp3(lame, FIXTURE_DIR / "markers_3s.wav", FIXTURE_DIR / "markers_3s_lame.mp3")

    encode_no_lame_header_mp3(
        ffmpeg, FIXTURE_DIR / "pair_a.wav", FIXTURE_DIR / "pair_a_no_lame_header.mp3"
    )
    encode_no_lame_header_mp3(
        ffmpeg, FIXTURE_DIR / "pair_b.wav", FIXTURE_DIR / "pair_b_no_lame_header.mp3"
    )

    encode_aac_m4a(ffmpeg, FIXTURE_DIR / "pair_a.wav", FIXTURE_DIR / "pair_a.m4a", faststart=True)
    encode_aac_m4a(ffmpeg, FIXTURE_DIR / "pair_b.wav", FIXTURE_DIR / "pair_b.m4a", faststart=True)
    encode_aac_m4a(
        ffmpeg,
        FIXTURE_DIR / "markers_3s.wav",
        FIXTURE_DIR / "markers_3s_faststart.m4a",
        faststart=True,
    )
    encode_aac_m4a(
        ffmpeg,
        FIXTURE_DIR / "markers_3s.wav",
        FIXTURE_DIR / "markers_3s_end_moov.m4a",
        faststart=False,
    )

    # Long fixture so trailing-moov startup cost is measurable; the WAV source is
    # temporary and not kept in the repository.
    with tempfile.TemporaryDirectory() as temp_dir:
        long_wav = Path(temp_dir) / "long_15s.wav"
        write_wav(long_wav, Tone(440.0, LONG_FRAMES, amplitude=0.25))
        encode_aac_m4a(
            ffmpeg,
            long_wav,
            FIXTURE_DIR / "long_15s_faststart.m4a",
            faststart=True,
        )
        encode_aac_m4a(
            ffmpeg,
            long_wav,
            FIXTURE_DIR / "long_15s_end_moov.m4a",
            faststart=False,
        )

        # Long marker track for HTTP seek latency/accuracy measurements.
        marker_wav = Path(temp_dir) / "long_markers_15s.wav"
        write_wav(marker_wav, MarkerTrack(LONG_MARKER_FRAMES))
        encode_lame_mp3(lame, marker_wav, FIXTURE_DIR / "markers_15s_lame.mp3")
        encode_aac_m4a(
            ffmpeg,
            marker_wav,
            FIXTURE_DIR / "markers_15s_end_moov.m4a",
            faststart=False,
        )

    manifest: dict = {"sample_rate": SAMPLE_RATE, "fixtures": {}}
    fixtures = manifest["fixtures"]

    for wav_name in sources:
        info = wav_info(FIXTURE_DIR / wav_name)
        if wav_name.startswith("pair_"):
            assert info["frames"] == PAIR_FRAMES, f"{wav_name}: unexpected frame count"
        fixtures[wav_name] = {"role": "source_pcm", **info}

    for mp3_name in (
        "pair_a_lame.mp3",
        "pair_b_lame.mp3",
        "markers_3s_lame.mp3",
        "markers_15s_lame.mp3",
    ):
        header = parse_mp3_header(FIXTURE_DIR / mp3_name)
        assert header.get("xing_or_info_tag") == "Info", f"{mp3_name}: missing Info tag"
        assert header.get("has_lame_tag") is True, f"{mp3_name}: missing LAME tag"
        fixtures[mp3_name] = {"role": "mp3_with_lame_trim_metadata", **header}

    for mp3_name in ("pair_a_no_lame_header.mp3", "pair_b_no_lame_header.mp3"):
        header = parse_mp3_header(FIXTURE_DIR / mp3_name)
        assert header["xing_or_info_tag"] is None, f"{mp3_name}: unexpected Xing/Info tag"
        assert header["has_lame_tag"] is False, f"{mp3_name}: unexpected LAME tag"
        fixtures[mp3_name] = {"role": "mp3_without_trim_metadata", **header}

    for m4a_name, expect_faststart in (
        ("pair_a.m4a", True),
        ("pair_b.m4a", True),
        ("markers_3s_faststart.m4a", True),
        ("markers_3s_end_moov.m4a", False),
        ("long_15s_faststart.m4a", True),
        ("long_15s_end_moov.m4a", False),
        ("markers_15s_end_moov.m4a", False),
    ):
        atoms = parse_mp4_atoms(FIXTURE_DIR / m4a_name)
        assert atoms["moov_before_mdat"] is expect_faststart, (
            f"{m4a_name}: expected moov_before_mdat={expect_faststart}, got {atoms}"
        )
        fixtures[m4a_name] = {
            "role": "m4a_faststart" if expect_faststart else "m4a_trailing_moov",
            **atoms,
        }

    manifest_path = FIXTURE_DIR / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

    print(f"Generated {len(fixtures)} fixtures in {FIXTURE_DIR}")
    for name in sorted(fixtures):
        print(f"  {name}")


if __name__ == "__main__":
    main()
