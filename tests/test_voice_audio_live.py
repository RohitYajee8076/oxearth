"""Voice & audio: endpointing, speculative STT, local/loopback/cloud STT policy, and live duplex agent.

Audio is synthesized as real WAV files with only ``wave``/``struct``/``math`` (no third-party deps).
"""

from __future__ import annotations

import asyncio
import json
import math
import random
import struct
import wave
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import httpx
import pytest

from oxearth.audio import (
    EnergyVAD,
    EndpointReason,
    LinearResampler,
    LocalSpeechEngine,
    LocalSpeechUnavailable,
    RuntimeStatus,
    SpeculativeEarlySTT,
    SpeechTranscriber,
    STTBackend,
    STTConfig,
    STTConfigError,
    STTRequestError,
    TurnEndpointer,
    TurnUpdate,
    UnknownSpeechModel,
    VADEvent,
    VoiceLocalityError,
    is_clause_complete,
    is_loopback_url,
    list_models,
    model_status,
    resolve_model,
    rms_dbfs,
)
from oxearth.audio import local_speech
from oxearth.audio.local_speech import cache_dir, install_runtime
from oxearth.live import (
    AudioDelta,
    DuplexLiveAgent,
    GeminiLiveSession,
    Interrupted,
    LiveSession,
    OpenAIRealtimeSession,
    ToolCall,
    TurnComplete,
)
from oxearth.live.base import LiveEvent, LiveSessionError

SR = 16_000
FRAME = 320  # 20 ms


# ------------------------------------------------------------------------------------ synthesis


def _scale_to_rms(samples: List[float], rms_db: float) -> List[float]:
    rms = math.sqrt(sum(s * s for s in samples) / max(1, len(samples))) or 1.0
    gain = (10 ** (rms_db / 20.0)) / rms
    return [s * gain for s in samples]


def voiced_burst(dur_s: float, rms_db: float, f0: float = 140.0) -> List[float]:
    """A voiced, vowel-like burst: harmonics + vibrato with short attack/decay."""
    n = int(dur_s * SR)
    phase = 0.0
    raw: List[float] = []
    for i in range(n):
        t = i / SR
        phase += 2 * math.pi * f0 * (1 + 0.03 * math.sin(2 * math.pi * 5 * t)) / SR
        env = min(1.0, t / 0.015, (dur_s - t) / 0.02)
        raw.append(env * sum(math.sin(k * phase) / k for k in range(1, 9)))
    return _scale_to_rms(raw, rms_db)


def noise(rng: random.Random, dur_s: float, rms_db: float) -> List[float]:
    return _scale_to_rms([rng.gauss(0.0, 1.0) for _ in range(int(dur_s * SR))], rms_db)


def speech(rng: random.Random, words: Tuple[float, ...], rms_db: float = -18.0, gap_db: float = -60.0) -> List[float]:
    """Words (voiced bursts) separated by 70 ms inter-word gaps, like real speech."""
    out: List[float] = []
    for i, dur in enumerate(words):
        out += voiced_burst(dur, rms_db, f0=120.0 + 25.0 * (i % 3))
        out += noise(rng, 0.07, gap_db)
    return out


def room(rng: random.Random, dur_s: float, db: float = -62.0) -> List[float]:
    return noise(rng, dur_s, db)


def mix(a: List[float], b: List[float]) -> List[float]:
    return [x + y for x, y in zip(a, b)]


def write_wav(path: Path, samples: List[float]) -> Path:
    pcm = b"".join(struct.pack("<h", max(-32768, min(32767, int(round(s * 32768.0))))) for s in samples)
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(SR)
        wav.writeframes(pcm)
    return path


def read_wav(path: Path) -> bytes:
    with wave.open(str(path), "rb") as wav:
        assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) == (1, 2, SR)
        return wav.readframes(wav.getnframes())


def frames(pcm: bytes, size: int = FRAME) -> List[bytes]:
    step = size * 2
    return [pcm[i : i + step] for i in range(0, len(pcm) - step + 1, step)]


def run_turns(pcm: bytes, transcript_at: Any = None, endpointer: Optional[TurnEndpointer] = None) -> List[TurnUpdate]:
    endpointer = endpointer or TurnEndpointer()
    updates: List[TurnUpdate] = []
    for idx, chunk in enumerate(frames(pcm)):
        t = (idx + 1) * FRAME / SR
        updates.append(endpointer.feed(chunk, transcript_at(t) if transcript_at else None))
    return updates


# -------------------------------------------------------------------------------- 1. thinking pause


def test_thinking_pause_mid_sentence_is_not_cut_off(tmp_path: Path) -> None:
    rng = random.Random(7)
    clause_a = speech(rng, (0.28, 0.24, 0.30))  # ~1.0 s
    pause = room(rng, 1.2)  # the 1.2 s mid-sentence thinking pause
    clause_b = speech(rng, (0.26, 0.30, 0.22))
    tail = room(rng, 3.0)
    samples = room(rng, 0.4) + clause_a + pause + clause_b + tail
    pcm = read_wav(write_wav(tmp_path / "thinking_pause.wav", samples))

    t_pause_start = 0.4 + len(clause_a) / SR
    t_b_start = t_pause_start + len(pause) / SR
    t_b_end = t_b_start + len(clause_b) / SR

    def transcript_at(t: float) -> str:
        return "open chrome and" if t < t_b_start + 0.5 else "open chrome and search the weather today."

    for hint in (transcript_at, None):  # with live transcript hints, and audio only
        updates = run_turns(pcm, hint)
        endpoints = [u for u in updates if u.endpoint]
        assert len(endpoints) == 1, "exactly one utterance, no early cut at the 1.2 s pause"
        end = endpoints[0]
        assert end.reason is EndpointReason.PAUSE_BUDGET
        assert end.frame.t > t_b_end, "must wait for the second clause"
        assert end.frame.t == pytest.approx(t_b_end + 1.6, abs=0.35)
        # the pause really looked like silence to the frame VAD (hangover elapsed) yet the turn stayed open
        assert any(u.frame.event is VADEvent.SPEECH_END for u in updates if t_pause_start < u.frame.t < t_b_start)
        assert not any(u.endpoint for u in updates if u.frame.t < t_b_start)
        assert any(u.speech_resumed for u in updates)
        assert max(u.progress for u in updates if u.frame.t < t_b_start) < 0.9

    # progress rises 0 -> 1 as the countdown runs, for a visual ring
    progress = [u.progress for u in updates if t_b_end < u.frame.t <= end.frame.t]
    assert progress[0] < 0.1
    assert progress == sorted(progress) and progress[-1] == 1.0


def test_mid_clause_ending_gets_longer_budget_than_complete_sentence() -> None:
    rng = random.Random(11)
    pcm_bytes = b"".join(
        struct.pack("<h", int(s * 32768)) for s in room(rng, 0.3) + speech(rng, (0.3, 0.3, 0.3)) + room(rng, 3.4)
    )
    t_end = 0.3 + 3 * 0.37

    complete = [u for u in run_turns(pcm_bytes, lambda t: "open safari.") if u.endpoint][0]
    dangling = [u for u in run_turns(pcm_bytes, lambda t: "open safari and then") if u.endpoint][0]
    assert complete.frame.t == pytest.approx(t_end + 1.6, abs=0.3)
    assert dangling.frame.t == pytest.approx(t_end + 2.6, abs=0.3)
    assert dangling.frame.t - complete.frame.t == pytest.approx(1.0, abs=0.1)

    assert is_clause_complete("What is the weather today?")
    assert is_clause_complete("open safari")
    assert not is_clause_complete("open chrome and")
    assert not is_clause_complete("let me think,")
    assert not is_clause_complete("hmm...")


def test_keep_listening_stretches_the_budget() -> None:
    rng = random.Random(5)
    samples = room(rng, 0.3) + speech(rng, (0.3, 0.3)) + room(rng, 4.0)
    pcm = b"".join(struct.pack("<h", int(s * 32768)) for s in samples)
    base = [u for u in run_turns(pcm, lambda t: "done.") if u.endpoint][0].frame.t

    endpointer = TurnEndpointer()
    patient: Optional[float] = None
    for chunk in frames(pcm):
        update = endpointer.feed(chunk, "done.")
        if update.progress > 0.5 and update.budget_s == pytest.approx(1.6):
            endpointer.keep_listening()  # user taps "keep listening" while the ring is filling
        if update.endpoint:
            patient = update.frame.t
            break
    assert patient is not None and patient > base + 0.6


# ------------------------------------------------------------------------------------ 2. fan noise


def test_utterance_inside_steady_minus35_fan_noise_adapts_and_finishes(tmp_path: Path) -> None:
    rng = random.Random(21)
    voice = speech(rng, (0.28, 0.26, 0.30, 0.24), rms_db=-16.0, gap_db=-80.0)
    dur_pre, dur_tail = 0.5, 4.0
    body = [0.0] * int(dur_pre * SR) + voice + [0.0] * int(dur_tail * SR)
    fan = noise(rng, len(body) / SR, -35.0)  # MacBook fan for the whole clip
    pcm = read_wav(write_wav(tmp_path / "fan.wav", mix(body, fan)))
    assert rms_dbfs(pcm[: SR * 2 // 2]) == pytest.approx(-35.0, abs=1.0)  # the lead-in really is -35 dBFS

    endpointer = TurnEndpointer()
    updates: List[TurnUpdate] = []
    for chunk in frames(pcm):
        updates.append(endpointer.feed(chunk, "open the settings."))
    t_voice_end = dur_pre + len(voice) / SR

    endpoints = [u for u in updates if u.endpoint]
    assert len(endpoints) == 1, "finishes via noise escape + pause budget instead of hanging"
    end = endpoints[0]
    assert end.frame.t < t_voice_end + 3.0
    assert end.frame.t > t_voice_end
    escapes = [u for u in updates if u.frame.event is VADEvent.NOISE_ESCAPE]
    assert escapes and escapes[-1].frame.t == pytest.approx(t_voice_end + 0.75, abs=0.25)
    assert -37.0 < endpointer.vad.noise_floor_db < -33.0, "the floor adapted to the fan"
    assert endpointer.vad.threshold_db > -25.0
    assert not endpointer.vad.in_speech


def test_pure_fan_noise_never_opens_or_hangs_a_turn(tmp_path: Path) -> None:
    rng = random.Random(22)
    pcm = read_wav(write_wav(tmp_path / "fan_only.wav", noise(rng, 5.0, -35.0)))
    endpointer = TurnEndpointer()
    updates = [endpointer.feed(chunk, "") for chunk in frames(pcm)]
    assert not any(u.endpoint for u in updates)
    assert any(u.aborted for u in updates), "a turn that was only hum is dropped, not submitted"
    assert not endpointer.turn_open and not endpointer.vad.in_speech
    assert endpointer.vad.noise_floor_db > -37.0


# --------------------------------------------------------------------------------- 3. cough / noise


def test_room_noise_and_short_cough_do_not_open_an_utterance(tmp_path: Path) -> None:
    rng = random.Random(31)
    cough = noise(rng, 0.08, -15.0)  # 80 ms < 90 ms onset gate
    click = noise(rng, 0.04, -12.0)
    samples = room(rng, 1.0) + cough + room(rng, 1.0) + click + room(rng, 1.5)
    pcm = read_wav(write_wav(tmp_path / "cough.wav", samples))
    endpointer = TurnEndpointer()
    updates = [endpointer.feed(chunk) for chunk in frames(pcm)]
    assert any(u.frame.voiced for u in updates), "the cough was loud enough to be voiced"
    assert not any(u.frame.event is VADEvent.SPEECH_START for u in updates)
    assert not any(u.turn_started or u.endpoint for u in updates)
    assert not endpointer.turn_open

    # ...but a 150 ms burst does count as speech onset
    vad = EnergyVAD()
    events = [vad.process(c).event for c in frames(b"".join(struct.pack("<h", int(s * 32768)) for s in noise(rng, 0.2, -15.0)))]
    assert VADEvent.SPEECH_START in events


# ---------------------------------------------------------------------- 4. speculative early STT


def test_speculative_stt_starts_on_pause_and_discards_when_speech_resumes(tmp_path: Path) -> None:
    rng = random.Random(41)
    samples = (
        room(rng, 0.3) + speech(rng, (0.3, 0.3, 0.3)) + room(rng, 0.6)  # 0.6 s pause (> 350 ms)
        + speech(rng, (0.3, 0.3)) + room(rng, 3.0)
    )
    pcm = read_wav(write_wav(tmp_path / "resume.wav", samples))

    async def scenario() -> None:
        calls: List[int] = []
        cancelled: List[int] = []
        ready: List[str] = []
        never = asyncio.Event()

        async def transcribe(audio: bytes) -> str:
            index = len(calls)
            calls.append(len(audio))
            if index == 0:  # the first (speculative) run is slow, so it is still running when speech resumes
                try:
                    await never.wait()
                except asyncio.CancelledError:
                    cancelled.append(index)
                    raise
                return "STALE SPECULATIVE TEXT"
            return "full utterance"

        endpointer = TurnEndpointer()
        early = SpeculativeEarlySTT(transcribe, on_ready=ready.append)
        result = None
        for chunk in frames(pcm):
            update = endpointer.feed(chunk)
            early.feed(chunk, update)
            await asyncio.sleep(0)
            if update.endpoint:
                result = await early.finalize()
                break
        assert result is not None
        assert cancelled == [0], "speculative run was cancelled when speech resumed"
        assert early.stats.discarded == 1
        assert "STALE" not in result.text and result.text == "full utterance"
        assert "STALE SPECULATIVE TEXT" not in ready, "the discarded transcript was never surfaced"
        assert len(calls) == 2 and calls[1] > calls[0], "second run covers the longer, resumed utterance"

    asyncio.run(scenario())


def test_speculative_stt_result_is_used_when_endpoint_arrives_first(tmp_path: Path) -> None:
    rng = random.Random(42)
    pcm = read_wav(write_wav(tmp_path / "plain.wav", room(rng, 0.3) + speech(rng, (0.3, 0.3, 0.3)) + room(rng, 3.0)))

    async def scenario(start_after_s: float) -> Tuple[Optional[Any], int, SpeculativeEarlySTT]:
        calls: List[int] = []

        async def transcribe(audio: bytes) -> str:
            calls.append(len(audio))
            return "hello world"

        endpointer = TurnEndpointer()
        early = SpeculativeEarlySTT(transcribe, start_after_s=start_after_s)
        result = None
        for chunk in frames(pcm):
            update = endpointer.feed(chunk)
            early.feed(chunk, update)
            await asyncio.sleep(0)
            if update.endpoint:
                result = await early.finalize()
                break
        return result, len(calls), early

    result, n_calls, early = asyncio.run(scenario(0.35))
    assert result is not None and result.speculative and result.text == "hello world"
    assert n_calls == 1 and early.stats.used == 1 and early.stats.discarded == 0

    result, n_calls, early = asyncio.run(scenario(60.0))  # speculation never starts -> normal full run
    assert result is not None and not result.speculative and result.text == "hello world"
    assert n_calls == 1 and early.stats.full_runs == 1


# ------------------------------------------------------------ 5a. STT locality / loopback enforcement


def test_is_loopback_url_is_strict() -> None:
    for ok in ("http://127.0.0.1:8080/inference", "http://localhost:9000", "http://[::1]:8080/x", "https://LOCALHOST/v1"):
        assert is_loopback_url(ok), ok
    for bad in (
        "https://api.openai.com/v1",
        "http://127.0.0.1.evil.com/",
        "http://localhost.evil.com/",
        "http://127.0.0.1@evil.com/",
        "http://127.0.0.2/",
        "http://0.0.0.0/",
        "ftp://127.0.0.1/",
        "file:///etc/passwd",
        "not a url",
        "",
    ):
        assert not is_loopback_url(bad), bad


def test_voice_stays_local_rejects_remote_urls() -> None:
    cloud = STTConfig(backend=STTBackend.CLOUD_OPENAI, base_url="https://api.openai.com/v1", api_key="sk-secret")
    assert cloud.voice_stays_local is True
    with pytest.raises(VoiceLocalityError):
        SpeechTranscriber(cloud)
    assert "sk-secret" not in repr(cloud)

    remote_whisper = STTConfig(backend=STTBackend.LOOPBACK_WHISPER, base_url="https://whisper.example.com")
    with pytest.raises(VoiceLocalityError):
        SpeechTranscriber(remote_whisper)
    # voice_stays_local off is not enough for the loopback backend: it needs its own explicit opt-out
    with pytest.raises(VoiceLocalityError):
        SpeechTranscriber(STTConfig(**{**remote_whisper.__dict__, "voice_stays_local": False}))
    SpeechTranscriber(
        STTConfig(**{**remote_whisper.__dict__, "voice_stays_local": False, "allow_non_loopback_whisper": True})
    )
    # remote cloud works only when explicitly allowed, needs a key and https
    SpeechTranscriber(STTConfig(**{**cloud.__dict__, "voice_stays_local": False}))
    with pytest.raises(STTConfigError):
        SpeechTranscriber(STTConfig(backend=STTBackend.CLOUD_OPENAI, voice_stays_local=False))
    with pytest.raises(STTConfigError):
        SpeechTranscriber(
            STTConfig(backend=STTBackend.CLOUD_OPENAI, base_url="http://stt.example.com/v1", api_key="k", voice_stays_local=False)
        )


def test_loopback_whisper_request_and_redirect_blocked() -> None:
    seen: List[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        if request.url.path == "/redirect":
            return httpx.Response(307, headers={"location": "https://evil.example.com/steal"})
        return httpx.Response(200, json={"text": "  hello world  "})

    async def scenario() -> None:
        pcm = b"".join(struct.pack("<h", int(8000 * math.sin(i / 7))) for i in range(SR))  # 1 s
        transport = httpx.MockTransport(handler)
        async with SpeechTranscriber(STTConfig(backend=STTBackend.LOOPBACK_WHISPER, language="en"), transport=transport) as stt:
            assert await stt.transcribe(pcm) == "hello world"
            assert await stt.transcribe(pcm[:100]) == ""  # too short to bother the server
        request = seen[0]
        assert request.url.host == "127.0.0.1" and request.url.path == "/inference"
        assert "authorization" not in request.headers
        body = request.read()
        assert b"RIFF" in body and b'name="language"' in body

        async with SpeechTranscriber(
            STTConfig(backend=STTBackend.LOOPBACK_WHISPER, base_url="http://localhost:9", endpoint_path="/redirect"),
            transport=transport,
        ) as stt:
            with pytest.raises(STTRequestError):
                await stt.transcribe(pcm)
        assert all(r.url.host in ("127.0.0.1", "localhost") for r in seen), "redirect was not followed"

        cloud = STTConfig(
            backend=STTBackend.CLOUD_OPENAI, base_url="https://api.openai.com/v1", api_key="sk-test", voice_stays_local=False
        )
        async with SpeechTranscriber(cloud, transport=transport) as stt:
            assert await stt.transcribe(pcm) == "hello world"
        assert seen[-1].url.path == "/v1/audio/transcriptions"
        assert seen[-1].headers["authorization"] == "Bearer sk-test"

    asyncio.run(scenario())


# ------------------------------------------------------------------- 5b. local speech registry


def test_local_speech_registry_catalog_and_missing_runtime(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    keys = [m.key for m in list_models()]
    assert keys == ["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"]
    assert resolve_model().key == "parakeet:v3" and resolve_model("parakeet").key == "parakeet:v3"
    assert resolve_model("WHISPER").key == "whisper:small"
    assert all(len(m.revision) == 40 and int(m.revision, 16) >= 0 for m in list_models()), "models are pinned to commits"
    with pytest.raises(UnknownSpeechModel):
        resolve_model("gpt-9000")

    default_root = Path.home() / ".oxearth" / "models" / "speech"
    assert cache_dir(resolve_model()) == default_root.resolve() / "parakeet-v3"
    assert cache_dir(resolve_model("whisper:turbo"), tmp_path) == tmp_path.resolve() / "whisper-turbo"

    monkeypatch.setattr(local_speech, "runtime_status", lambda: RuntimeStatus(installed=False, message="onnx-asr is not installed"))
    status = model_status("parakeet:v3", tmp_path)
    assert not status.ready and not status.runtime_installed and "not installed" in status.message
    engine = LocalSpeechEngine(cache_root=tmp_path)
    assert not engine.available
    with pytest.raises(LocalSpeechUnavailable, match="onnx-asr"):
        engine.transcribe_pcm16(b"\x01\x00" * 1600)
    with pytest.raises(LocalSpeechUnavailable):
        asyncio.run(SpeechTranscriber(STTConfig(), local_engine=engine).transcribe(b"\x01\x00" * 16_000))

    dry = install_runtime()
    assert not dry.ran and "onnx-asr" in " ".join(dry.command)


def test_local_speech_engine_uses_pinned_cache_and_chunks_whisper_input(tmp_path: Path) -> None:
    loads: List[Tuple[str, Dict[str, Any]]] = []
    heard: List[int] = []

    class FakeModel:
        def recognize(self, waveform: Any, sample_rate: int = 16_000, **_: Any) -> str:
            heard.append(len(waveform))
            return f"part{len(heard)}"

    def loader(name: str, **kwargs: Any) -> FakeModel:
        loads.append((name, kwargs))
        return FakeModel()

    engine = LocalSpeechEngine("whisper:small", cache_root=tmp_path, loader=loader)
    assert engine.available
    pcm = b"\x10\x00" * (31 * SR)  # 31 s > Whisper's 30 s window
    assert engine.transcribe_pcm16(pcm) == "part1 part2"
    assert heard == [30 * SR, SR]
    name, kwargs = loads[0]
    spec = resolve_model("whisper:small")
    assert name == spec.onnx_asr_id and kwargs["revision"] == spec.revision
    assert Path(kwargs["path"]) == tmp_path.resolve() / "whisper-small" and Path(kwargs["path"]).is_dir()
    assert len(loads) == 1, "model is loaded once"
    with pytest.raises(Exception):
        engine.transcribe_pcm16(pcm, sample_rate=44_100)


def test_linear_resampler_keeps_length_across_chunks() -> None:
    pcm = b"".join(struct.pack("<h", int(10000 * math.sin(i / 20))) for i in range(24_000))
    one_shot = LinearResampler(24_000, 16_000).process(pcm)
    chunked = LinearResampler(24_000, 16_000)
    pieces = b"".join(chunked.process(pcm[i : i + 960]) for i in range(0, len(pcm), 960))
    assert abs(len(one_shot) - 32_000) <= 4 and abs(len(pieces) - len(one_shot)) <= 4
    assert pieces[:2000] == one_shot[:2000], "chunking does not change the output"


# ------------------------------------------------------------------ 5c. DuplexLiveAgent barge-in


class FakeLiveSession(LiveSession):
    name = "fake"
    input_sample_rate = 16_000

    def __init__(self) -> None:
        self.queue: "asyncio.Queue[Optional[LiveEvent]]" = asyncio.Queue()
        self.audio: List[bytes] = []
        self.frames: List[bytes] = []
        self.tool_results: List[Tuple[str, Any, Optional[str]]] = []
        self.interrupts = 0
        self.connected = False
        self.closed = False

    async def connect(self) -> None:
        self.connected = True

    async def send_audio_pcm(self, pcm: bytes) -> None:
        self.audio.append(pcm)

    async def send_frame_jpeg(self, jpeg: bytes) -> None:
        self.frames.append(jpeg)

    async def send_tool_result(self, call_id: str, result: Any, *, name: Optional[str] = None) -> None:
        self.tool_results.append((call_id, result, name))

    async def receive_events(self):  # type: ignore[override]
        while True:
            event = await self.queue.get()
            if event is None:
                return
            yield event

    async def close(self) -> None:
        self.closed = True
        self.queue.put_nowait(None)

    async def interrupt(self) -> None:
        self.interrupts += 1


async def _settle(times: int = 5) -> None:
    for _ in range(times):
        await asyncio.sleep(0)


def _pcm(samples: List[float]) -> bytes:
    return b"".join(struct.pack("<h", int(s * 32768)) for s in samples)


def test_duplex_agent_barge_in_flushes_queued_speech_and_drops_stale_audio() -> None:
    async def scenario() -> None:
        rng = random.Random(51)
        session = FakeLiveSession()
        flushes: List[int] = []
        played: List[AudioDelta] = []
        tool_log: List[str] = []
        clock = {"t": 100.0}

        async def tool(call: ToolCall) -> Any:
            tool_log.append(call.name)
            if call.name == "check":
                raise RuntimeError("boom")
            return {"done": call.args.get("instruction")} if call.name == "act" else None

        agent = DuplexLiveAgent(
            session, on_tool_call=tool, on_audio=played.append, on_flush=lambda: flushes.append(1), clock=lambda: clock["t"]
        )
        await agent.start()
        assert session.connected

        for _ in range(5):  # 5 x 100 ms of model speech queued for playback
            session.queue.put_nowait(AudioDelta(pcm=b"\x01\x00" * 2400, sample_rate=24_000))
        await _settle()
        assert agent.playback_depth == 5 and agent.model_speaking and len(played) == 5

        quiet = _pcm(room(rng, 0.5))
        for chunk in frames(quiet):
            await agent.feed_audio(chunk)
        assert agent.generation == 0 and session.interrupts == 0, "room noise never interrupts"

        echo = _pcm(noise(rng, 0.4, -38.0))  # speaker leakage: above the idle threshold, below the echo guard
        for chunk in frames(echo):
            await agent.feed_audio(chunk)
        assert agent.generation == 0 and agent.playback_depth == 5

        voice = _pcm(voiced_burst(0.4, -18.0))
        for chunk in frames(voice):
            await agent.feed_audio(chunk)
        assert agent.generation == 1, "local VAD onset bumps the generation"
        assert agent.playback_depth == 0, "queued PCM is flushed"
        assert flushes == [1] and session.interrupts == 1
        assert agent.stats.flushed_chunks == 5 and agent.stats.barge_ins == 1
        assert not agent.model_speaking
        assert len(session.audio) == len(frames(quiet)) + len(frames(echo)) + len(frames(voice)), "mic audio keeps streaming"

        session.queue.put_nowait(AudioDelta(pcm=b"\x02\x00" * 2400, sample_rate=24_000))  # stale, in flight
        await _settle()
        assert agent.playback_depth == 0 and agent.stats.dropped_stale_audio == 1 and len(played) == 5

        session.queue.put_nowait(Interrupted())  # server confirms the cut
        session.queue.put_nowait(AudioDelta(pcm=b"\x03\x00" * 2400, sample_rate=24_000))  # a fresh response
        await _settle()
        assert agent.generation == 1, "no double flush after the local barge-in"
        assert agent.playback_depth == 1 and len(played) == 6

        session.queue.put_nowait(ToolCall(call_id="c1", name="act", args={"instruction": "open safari"}))
        session.queue.put_nowait(ToolCall(call_id="c2", name="check", args={}))
        session.queue.put_nowait(ToolCall(call_id="c3", name="say", args={"text": "ok"}))
        session.queue.put_nowait(TurnComplete())
        await _settle(10)
        results = {cid: (res, name) for cid, res, name in session.tool_results}
        assert results["c1"] == ({"done": "open safari"}, "act")
        assert "RuntimeError: boom" in results["c2"][0]["error"]
        assert results["c3"] == ({"ok": True}, "say")
        assert sorted(tool_log) == ["act", "check", "say"] and agent.stats.tool_errors == 1

        assert await agent.send_frame(b"jpeg-1") is True
        assert await agent.send_frame(b"jpeg-2") is False, "rate limited"
        clock["t"] += 1.0
        assert await agent.send_frame(b"jpeg-1") is False, "identical frame skipped"
        assert await agent.send_frame(b"jpeg-3") is True
        assert session.frames == [b"jpeg-1", b"jpeg-3"]

        await agent.close()
        await agent.close()  # idempotent
        assert session.closed and not agent._tool_tasks
        await agent.feed_audio(voice[:640])  # ignored after close
        assert agent.generation == 1

    asyncio.run(scenario())


def test_duplex_agent_without_speech_playing_never_barges_in() -> None:
    async def scenario() -> None:
        session = FakeLiveSession()
        agent = DuplexLiveAgent(session, on_tool_call=lambda call: None)
        await agent.start()
        for chunk in frames(_pcm(voiced_burst(0.5, -18.0))):
            await agent.feed_audio(chunk)
        assert agent.generation == 0 and session.interrupts == 0 and agent.stats.barge_ins == 0
        await agent.close()

    asyncio.run(scenario())


# --------------------------------------------------------------- provider adapters (fake sockets)


class FakeWS:
    def __init__(self) -> None:
        self.sent: List[Dict[str, Any]] = []
        self._inbox: "asyncio.Queue[Any]" = asyncio.Queue()
        self.closed = False

    def push(self, message: Dict[str, Any], binary: bool = False) -> None:
        raw = json.dumps(message)
        self._inbox.put_nowait(raw.encode() if binary else raw)

    async def send(self, data: str) -> None:
        self.sent.append(json.loads(data))

    async def recv(self) -> Any:
        item = await self._inbox.get()
        if item is None:
            raise EOFError
        return item

    async def close(self) -> None:
        self.closed = True
        self._inbox.put_nowait(None)


async def _collect(session: LiveSession, count: int) -> List[LiveEvent]:
    out: List[LiveEvent] = []
    async for event in session.receive_events():
        out.append(event)
        if len(out) == count:
            break
    return out


def test_gemini_live_adapter_protocol() -> None:
    async def scenario() -> None:
        ws = FakeWS()
        ws.push({"setupComplete": {}}, binary=True)
        seen: List[Tuple[str, Dict[str, str]]] = []

        async def connector(url: str, headers: Dict[str, str]) -> FakeWS:
            seen.append((url, headers))
            return ws

        session = GeminiLiveSession(api_key="gem-secret", connector=connector)
        assert "gem-secret" not in repr(session)
        await session.connect()
        url, headers = seen[0]
        assert "BidiGenerateContent" in url and "gem-secret" not in url and headers["x-goog-api-key"] == "gem-secret"
        setup = ws.sent[0]["setup"]
        assert setup["generationConfig"]["responseModalities"] == ["AUDIO"]
        assert [d["name"] for d in setup["tools"][0]["functionDeclarations"]] == ["act", "find", "check", "say"]

        await session.send_audio_pcm(b"\x00\x01" * 160)
        await session.send_frame_jpeg(b"\xff\xd8jpeg")
        await session.send_tool_result("id1", {"ok": True}, name="act")
        assert ws.sent[1]["realtimeInput"]["audio"]["mimeType"] == "audio/pcm;rate=16000"
        assert ws.sent[2]["realtimeInput"]["video"]["mimeType"] == "image/jpeg"
        assert ws.sent[3]["toolResponse"]["functionResponses"][0] == {"id": "id1", "name": "act", "response": {"ok": True}}

        import base64

        audio_b64 = base64.b64encode(b"\x05\x00" * 10).decode()
        ws.push({"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": audio_b64}}]}}})
        ws.push({"serverContent": {"interrupted": True}})
        ws.push({"toolCall": {"functionCalls": [{"id": "t1", "name": "find", "args": {"query": "send button"}}]}})
        ws.push({"serverContent": {"turnComplete": True}}, binary=True)
        events = await _collect(session, 4)
        assert events[0] == AudioDelta(pcm=b"\x05\x00" * 10, sample_rate=24_000)
        assert isinstance(events[1], Interrupted)
        assert events[2] == ToolCall(call_id="t1", name="find", args={"query": "send button"})
        assert isinstance(events[3], TurnComplete)
        await session.close()
        assert ws.closed
        with pytest.raises(LiveSessionError):
            await session.send_audio_pcm(b"\x00\x00")

    asyncio.run(scenario())


def test_gemini_requires_key_and_fails_cleanly() -> None:
    async def scenario() -> None:
        with pytest.raises(LiveSessionError, match="GEMINI_API_KEY"):
            await GeminiLiveSession(api_key="", connector=None).connect()

        async def refuse(url: str, headers: Dict[str, str]) -> Any:
            raise OSError("secret-host-detail")

        with pytest.raises(LiveSessionError) as info:
            await GeminiLiveSession(api_key="k", connector=refuse).connect()
        assert "secret-host-detail" not in str(info.value)

    asyncio.run(scenario())


def test_openai_realtime_adapter_protocol() -> None:
    async def scenario() -> None:
        ws = FakeWS()
        seen: List[Tuple[str, Dict[str, str]]] = []

        async def connector(url: str, headers: Dict[str, str]) -> FakeWS:
            seen.append((url, headers))
            return ws

        session = OpenAIRealtimeSession(api_key="oa-secret", model="gpt-realtime-test", connector=connector)
        assert "oa-secret" not in repr(session)
        await session.connect()
        url, headers = seen[0]
        assert url.endswith("/v1/realtime?model=gpt-realtime-test") and "oa-secret" not in url
        assert headers["Authorization"] == "Bearer oa-secret"
        update = ws.sent[0]
        assert update["type"] == "session.update"
        assert update["session"]["input_audio_format"] == "pcm16" and update["session"]["turn_detection"]["type"] == "server_vad"
        assert [t["name"] for t in update["session"]["tools"]] == ["act", "find", "check", "say"]

        await session.send_audio_pcm(b"\x00\x01" * 480)
        await session.send_tool_result("call_1", {"ok": True}, name="act")
        await session.interrupt()
        assert ws.sent[1]["type"] == "input_audio_buffer.append"
        assert ws.sent[2]["item"] == {"type": "function_call_output", "call_id": "call_1", "output": '{"ok": true}'}
        assert ws.sent[3] == {"type": "response.create"} and ws.sent[4] == {"type": "response.cancel"}

        import base64

        ws.push({"type": "response.audio.delta", "delta": base64.b64encode(b"\x07\x00" * 5).decode()})
        ws.push({"type": "input_audio_buffer.speech_started"})
        ws.push({"type": "error", "error": {"code": "response_cancel_not_active", "message": "nothing to cancel"}})
        ws.push({"type": "response.function_call_arguments.done", "call_id": "c9", "name": "act", "arguments": '{"instruction": "go"}'})
        ws.push({"type": "response.done", "response": {"status": "completed"}})
        events = await _collect(session, 4)
        assert events[0] == AudioDelta(pcm=b"\x07\x00" * 5, sample_rate=24_000)
        assert isinstance(events[1], Interrupted)
        assert events[2] == ToolCall(call_id="c9", name="act", args={"instruction": "go"})
        assert isinstance(events[3], TurnComplete)
        await session.close()

    asyncio.run(scenario())
