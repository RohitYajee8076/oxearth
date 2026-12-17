"""Audio-driven voice activity detection and turn-taking for OxEarth.

Everything here works on raw little-endian Int16 mono PCM and needs no third-party packages.

Two layers:

* :class:`EnergyVAD` - frame level. Loudness (RMS dBFS) is compared with an adaptive noise floor
  (``max(min_db, floor + margin_db)``). A 90 ms onset gate rejects coughs and clicks, a hangover keeps
  speech open across short dips, and a *steady-noise escape* promotes a constant hum (fan, AC) into the
  noise floor so it can never hold a session open.
* :class:`TurnEndpointer` - turn level. It decides when the speaker is really finished, using a pause
  budget that is long after a mid-clause phrase ("open chrome and ...") and shorter after a finished
  sentence. It never cuts a speaker off while the mic is still voiced.
"""

from __future__ import annotations

import array
import math
import sys
from dataclasses import dataclass, replace
from enum import Enum
from typing import Optional

SILENT_DB = -100.0
_EPS = 1e-6

PCM16_BYTES_PER_SAMPLE = 2


# --------------------------------------------------------------------------------------- PCM helpers


def pcm16_samples(pcm: bytes) -> "array.array[int]":
    """Decode little-endian Int16 bytes (a trailing odd byte is ignored)."""
    samples = array.array("h")
    samples.frombytes(bytes(pcm[: len(pcm) - (len(pcm) % PCM16_BYTES_PER_SAMPLE)]))
    if sys.byteorder == "big":
        samples.byteswap()
    return samples


def samples_to_pcm16(samples: "array.array[int]") -> bytes:
    if sys.byteorder == "big":
        swapped = array.array("h", samples)
        swapped.byteswap()
        return swapped.tobytes()
    return samples.tobytes()


def pcm16_duration_s(pcm: bytes, sample_rate: int) -> float:
    return (len(pcm) // PCM16_BYTES_PER_SAMPLE) / float(sample_rate)


def rms_dbfs(pcm: bytes) -> float:
    """RMS loudness of Int16 PCM in dBFS (full-scale sine ~ -3 dBFS, floor ``SILENT_DB``)."""
    samples = pcm16_samples(pcm)
    if not samples:
        return SILENT_DB
    mean_square = sum(s * s for s in samples) / len(samples)
    if mean_square <= 0:
        return SILENT_DB
    db = 20.0 * math.log10(math.sqrt(mean_square) / 32768.0)
    return max(SILENT_DB, db)


class LinearResampler:
    """Streaming linear-interpolation resampler for Int16 mono PCM (state survives chunk boundaries)."""

    def __init__(self, src_rate: int, dst_rate: int) -> None:
        if src_rate <= 0 or dst_rate <= 0:
            raise ValueError("sample rates must be positive")
        self.src_rate = src_rate
        self.dst_rate = dst_rate
        self._step = src_rate / dst_rate
        self._carry: "array.array[int]" = array.array("h")
        self._pos = 0.0

    def reset(self) -> None:
        self._carry = array.array("h")
        self._pos = 0.0

    def process(self, pcm: bytes) -> bytes:
        if self.src_rate == self.dst_rate:
            return pcm
        data = array.array("h", self._carry)
        data.extend(pcm16_samples(pcm))
        n = len(data)
        out = array.array("h")
        pos = self._pos
        while pos + 1 < n:
            i = int(pos)
            frac = pos - i
            value = data[i] * (1.0 - frac) + data[i + 1] * frac
            out.append(max(-32768, min(32767, int(round(value)))))
            pos += self._step
        keep = min(int(pos), n)
        self._carry = data[keep:]
        self._pos = pos - keep
        return samples_to_pcm16(out)


def resample_pcm16(pcm: bytes, src_rate: int, dst_rate: int) -> bytes:
    """One-shot resample of a complete Int16 mono buffer."""
    return LinearResampler(src_rate, dst_rate).process(pcm)


# --------------------------------------------------------------------------------------- completeness

_TERMINAL = ".?!\u2026\u3002\uff1f\uff01"
_NON_TERMINAL = ",;:-\u2013\u2014(\"'"

#: Last words that almost always mean "I am not done yet" (articles, prepositions, conjunctions,
#: command verbs that still need an object, and thinking fillers).
CONNECTORS = frozenset(
    {
        "and", "then", "to", "for", "in", "on", "with", "the", "a", "an", "of", "at", "from", "about",
        "but", "or", "if", "when", "into", "because", "which", "while", "as", "by", "than", "also",
        "my", "can", "um", "uh", "hmm", "after", "before",
        "open", "search", "type", "find", "check", "tell", "write", "send", "click", "go", "watch", "ask",
    }
)


def is_clause_complete(text: Optional[str]) -> bool:
    """True when ``text`` reads as a finished thought (terminal punctuation or a non-dangling last word).

    Empty or unknown text counts as complete: without evidence of a dangling clause the shorter budget
    still comfortably covers a normal 1.2 s thinking pause.
    """
    if not text:
        return True
    stripped = text.strip()
    if not stripped:
        return True
    if stripped.endswith("...") or stripped.endswith("\u2026"):
        return False
    last = stripped[-1]
    if last in _TERMINAL:
        return True
    if last in _NON_TERMINAL:
        return False
    words = stripped.lower().split()
    tail = words[-1].strip(".,;:!?\"'()[]-\u2013\u2014\u2026") if words else ""
    return tail not in CONNECTORS


def _normalize_words(text: str) -> str:
    return " ".join("".join(ch if ch.isalnum() else " " for ch in text.lower()).split())


# ------------------------------------------------------------------------------------------- config


@dataclass(frozen=True)
class VADConfig:
    """All VAD and turn-taking knobs (milliseconds / dB). Defaults are the product defaults."""

    sample_rate: int = 16_000
    margin_db: float = 12.0
    min_db: float = -45.0
    initial_noise_floor_db: float = -55.0
    floor_smoothing: float = 0.05
    onset_ms: float = 90.0
    hangover_ms: float = 650.0
    noise_escape_ms: float = 750.0
    noise_escape_band_db: float = 6.0
    noise_escape_below_peak_db: float = 10.0
    #: Steady loudness with nothing louder in the run is machine noise after this long (fan on at t=0).
    ambient_escape_ms: float = 1500.0
    peak_hold_ms: float = 300.0
    #: Turn-taking pause budgets (time since the last confirmed voice before the turn is submitted).
    complete_pause_ms: float = 1600.0
    mid_clause_pause_ms: float = 2600.0
    #: Soft turn ceiling; only enforced once speech energy has stopped, so it extends while talking.
    soft_ceiling_ms: float = 45_000.0
    soft_ceiling_quiet_ms: float = 600.0
    #: Loud-room fallback: no new transcript word for this long while the mic is still "voiced".
    transcript_idle_ms: float = 4500.0
    speculative_after_ms: float = 350.0

    def __post_init__(self) -> None:
        if self.sample_rate <= 0:
            raise ValueError("sample_rate must be positive")
        for name in (
            "onset_ms", "hangover_ms", "noise_escape_ms", "ambient_escape_ms",
            "complete_pause_ms", "mid_clause_pause_ms", "soft_ceiling_ms", "transcript_idle_ms",
        ):
            if getattr(self, name) < 0:
                raise ValueError(f"{name} must be >= 0")
        if self.mid_clause_pause_ms < self.complete_pause_ms:
            raise ValueError("mid_clause_pause_ms must be >= complete_pause_ms")

    def with_overrides(self, **changes: float) -> "VADConfig":
        return replace(self, **changes)

    def pause_budget_s(self, complete: bool) -> float:
        return (self.complete_pause_ms if complete else self.mid_clause_pause_ms) / 1000.0


# --------------------------------------------------------------------------------------- frame VAD


class VADEvent(str, Enum):
    SILENCE = "silence"
    SPEECH_START = "speech_start"  # onset gate passed
    SPEECH = "speech"
    SPEECH_END = "speech_end"  # hangover elapsed
    NOISE_ESCAPE = "noise_escape"  # steady hum promoted into the noise floor (also ends speech)


@dataclass(frozen=True)
class VADFrame:
    t: float
    rms_db: float
    voiced: bool
    in_speech: bool
    event: VADEvent
    noise_floor_db: float
    threshold_db: float
    silence_s: float

    @property
    def ended(self) -> bool:
        return self.event in (VADEvent.SPEECH_END, VADEvent.NOISE_ESCAPE)


class EnergyVAD:
    """Adaptive energy VAD. Feed fixed-size Int16 frames (or any chunk size) with :meth:`process`."""

    def __init__(self, config: Optional[VADConfig] = None) -> None:
        self.config = config or VADConfig()
        self._floor = self.config.initial_noise_floor_db
        self.reset_state()

    def reset_state(self) -> None:
        self._t = 0.0
        self._last_voice_t = 0.0
        self._onset_s = 0.0
        self._in_speech = False
        self._peak = SILENT_DB
        self._quiet_s = 0.0
        self._steady_s = 0.0
        self._steady_lo = 0.0
        self._steady_hi = 0.0

    # -- read-only views -------------------------------------------------------------------------

    @property
    def noise_floor_db(self) -> float:
        return self._floor

    @property
    def threshold_db(self) -> float:
        return max(self.config.min_db, self._floor + self.config.margin_db)

    @property
    def in_speech(self) -> bool:
        return self._in_speech

    @property
    def silence_s(self) -> float:
        """Seconds since the last confirmed voiced audio."""
        return max(0.0, self._t - self._last_voice_t)

    # -- processing ------------------------------------------------------------------------------

    def process(self, pcm: bytes, *, guard_db: float = 0.0) -> VADFrame:
        dt = pcm16_duration_s(pcm, self.config.sample_rate)
        return self.process_level(rms_dbfs(pcm), dt, guard_db=guard_db)

    def process_level(self, rms_db: float, dt: float, *, guard_db: float = 0.0) -> VADFrame:
        """Core step on a pre-computed loudness. ``guard_db`` raises the threshold (echo guard)."""
        cfg = self.config
        db = rms_db if math.isfinite(rms_db) else SILENT_DB
        step = max(0.0, dt)
        self._t += step
        threshold = self.threshold_db + guard_db
        voiced = db > threshold
        event = VADEvent.SILENCE

        if not voiced:
            a = cfg.floor_smoothing
            self._floor = (1.0 - a) * self._floor + a * db
            self._steady_s = 0.0
            self._onset_s = 0.0
            self._quiet_s += step
            if self._quiet_s * 1000.0 + _EPS >= cfg.peak_hold_ms:
                self._peak = SILENT_DB
            if self._in_speech:
                if self.silence_s * 1000.0 + _EPS >= cfg.hangover_ms:
                    self._in_speech = False
                    event = VADEvent.SPEECH_END
                else:
                    event = VADEvent.SPEECH
            return self._frame(db, voiced, event)

        self._quiet_s = 0.0
        self._peak = max(self._peak, db)
        if self._steady_s == 0.0:
            self._steady_lo = self._steady_hi = db
        else:
            self._steady_lo = min(self._steady_lo, db)
            self._steady_hi = max(self._steady_hi, db)
            if self._steady_hi - self._steady_lo > cfg.noise_escape_band_db:
                self._steady_lo = self._steady_hi = db
                self._steady_s = 0.0
        self._steady_s += step

        speech_then_hum = (
            self._steady_s * 1000.0 + _EPS >= cfg.noise_escape_ms
            and self._peak - self._steady_hi >= cfg.noise_escape_below_peak_db
        )
        stationary_hum = self._steady_s * 1000.0 + _EPS >= cfg.ambient_escape_ms
        if speech_then_hum or stationary_hum:
            self._floor = max(self._floor, self._steady_hi)
            # The hum is retroactively silence: the pause clock starts where the steady run began.
            self._last_voice_t = max(0.0, self._t - self._steady_s)
            self._steady_s = 0.0
            self._peak = SILENT_DB
            self._onset_s = 0.0
            self._in_speech = False
            return self._frame(db, False, VADEvent.NOISE_ESCAPE)

        if self._in_speech:
            self._last_voice_t = self._t
            event = VADEvent.SPEECH
        else:
            self._onset_s += step
            if self._onset_s * 1000.0 + _EPS >= cfg.onset_ms:
                self._in_speech = True
                self._last_voice_t = self._t
                event = VADEvent.SPEECH_START
        return self._frame(db, voiced, event)

    def _frame(self, db: float, voiced: bool, event: VADEvent) -> VADFrame:
        return VADFrame(
            t=self._t,
            rms_db=db,
            voiced=voiced,
            in_speech=self._in_speech,
            event=event,
            noise_floor_db=self._floor,
            threshold_db=self.threshold_db,
            silence_s=self.silence_s,
        )


# ------------------------------------------------------------------------------------ turn endpointer


class TurnPhase(str, Enum):
    IDLE = "idle"
    SPEAKING = "speaking"
    PAUSED = "paused"


class EndpointReason(str, Enum):
    PAUSE_BUDGET = "pause_budget"
    SOFT_CEILING = "soft_ceiling"
    TRANSCRIPT_IDLE = "transcript_idle"


@dataclass(frozen=True)
class TurnUpdate:
    frame: VADFrame
    phase: TurnPhase
    turn_started: bool = False
    endpoint: bool = False
    reason: Optional[EndpointReason] = None
    aborted: bool = False  # the "turn" was only steady noise; nothing to transcribe
    speech_resumed: bool = False  # confirmed voice returned after a pause
    budget_s: float = 0.0
    progress: float = 0.0  # 0..1 countdown to submit (for UI)
    turn_s: float = 0.0
    silence_s: float = 0.0

    @property
    def closed(self) -> bool:
        return self.endpoint or self.aborted


class TurnEndpointer:
    """Decides when a speaker is done. Feed PCM frames plus (optionally) the live partial transcript."""

    def __init__(self, vad: Optional[EnergyVAD] = None, config: Optional[VADConfig] = None) -> None:
        self.vad = vad or EnergyVAD(config)
        self.config = self.vad.config
        self._reset_turn()

    def _reset_turn(self) -> None:
        self._open = False
        self._turn_start_t = 0.0
        self._turn_peak = SILENT_DB
        self._last_word_t = 0.0
        self._last_words = ""
        self._prev_silence = 0.0
        self._patience = 1.0

    @property
    def turn_open(self) -> bool:
        return self._open

    def keep_listening(self, factor: float = 1.5, cap: float = 3.0) -> None:
        """User asked for more time: stretch the pause budget for the rest of this turn."""
        self._patience = min(cap, self._patience * factor)

    def pause_budget_s(self, transcript: Optional[str]) -> float:
        return self.config.pause_budget_s(is_clause_complete(transcript)) * self._patience

    def feed(self, pcm: bytes, transcript: Optional[str] = None, *, guard_db: float = 0.0) -> TurnUpdate:
        frame = self.vad.process(pcm, guard_db=guard_db)
        return self.feed_frame(frame, transcript)

    def feed_frame(self, frame: VADFrame, transcript: Optional[str] = None) -> TurnUpdate:
        cfg = self.config
        started = False
        if not self._open:
            if frame.event != VADEvent.SPEECH_START:
                return TurnUpdate(frame=frame, phase=TurnPhase.IDLE, silence_s=frame.silence_s)
            self._open = True
            started = True
            self._turn_start_t = frame.t
            self._turn_peak = frame.rms_db
            self._last_word_t = frame.t
            self._last_words = _normalize_words(transcript or "")
            self._prev_silence = 0.0

        if frame.voiced:
            self._turn_peak = max(self._turn_peak, frame.rms_db)

        words = _normalize_words(transcript) if transcript is not None else None
        if words is not None and words != self._last_words:
            self._last_words = words
            self._last_word_t = frame.t

        silence = frame.silence_s
        resumed = (
            not started
            and silence + _EPS < self._prev_silence
            and self._prev_silence * 1000.0 >= cfg.speculative_after_ms
        )
        self._prev_silence = silence
        turn_s = frame.t - self._turn_start_t
        budget = self.pause_budget_s(transcript)

        # A turn that never rose clearly above the (now promoted) noise floor was only machine noise.
        if frame.event == VADEvent.NOISE_ESCAPE and self._turn_peak - frame.noise_floor_db < cfg.margin_db:
            self._reset_turn()
            return TurnUpdate(
                frame=frame, phase=TurnPhase.IDLE, aborted=True, turn_s=turn_s, silence_s=silence
            )

        reason: Optional[EndpointReason] = None
        if silence + _EPS >= budget:
            reason = EndpointReason.PAUSE_BUDGET
        elif turn_s * 1000.0 >= cfg.soft_ceiling_ms and silence * 1000.0 >= cfg.soft_ceiling_quiet_ms:
            reason = EndpointReason.SOFT_CEILING
        elif transcript is not None:
            idle_s = frame.t - self._last_word_t
            if idle_s * 1000.0 >= max(cfg.transcript_idle_ms, (budget + 0.9) * 1000.0):
                reason = EndpointReason.TRANSCRIPT_IDLE

        progress = 0.0
        if silence > 0:
            progress = min(1.0, silence / budget) if budget > 0 else 1.0
        ceiling = cfg.transcript_idle_ms / 1000.0
        if transcript is not None and ceiling > budget:
            idle_s = frame.t - self._last_word_t
            if idle_s > budget:
                progress = max(progress, min(1.0, (idle_s - budget) / (ceiling - budget)))

        if reason is not None:
            update = TurnUpdate(
                frame=frame, phase=TurnPhase.IDLE, turn_started=started, endpoint=True, reason=reason,
                speech_resumed=resumed, budget_s=budget, progress=1.0, turn_s=turn_s, silence_s=silence,
            )
            self._reset_turn()
            return update
        phase = TurnPhase.SPEAKING if frame.in_speech else TurnPhase.PAUSED
        return TurnUpdate(
            frame=frame, phase=phase, turn_started=started, speech_resumed=resumed, budget_s=budget,
            progress=progress, turn_s=turn_s, silence_s=silence,
        )

    def reset(self) -> None:
        self.vad.reset_state()
        self._reset_turn()
