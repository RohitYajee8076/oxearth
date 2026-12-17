from __future__ import annotations

import json
from urllib.parse import quote

from .base import LLMProvider, ProviderDelta, ProviderRequest


class GeminiProvider(LLMProvider):
    def request(self, system, user, image, max_tokens, *, stream, reasoning):
        model = quote(self.config.model.removeprefix("models/"), safe="-._")
        operation = "streamGenerateContent?alt=sse" if stream else "generateContent"
        url = self.endpoint(f"models/{model}:{operation}")
        parts = [{"text": user}]
        if image and self.config.supports_vision:
            parts.append({"inlineData": {"mimeType": "image/jpeg", "data": image}})
        generation = {"temperature": 0.0, "maxOutputTokens": max_tokens}
        if reasoning:
            generation["thinkingConfig"] = {"thinkingBudget": self.config.gemini_thinking_budget}
        payload = {
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": [{"role": "user", "parts": parts}],
            "generationConfig": generation,
        }
        if self.config.gemini_computer_use and stream and len(parts) == 2:
            payload["tools"] = [{"computerUse": {"environment": "ENVIRONMENT_BROWSER"}}]
        return ProviderRequest(url, {
            "Content-Type": "application/json", "x-goog-api-key": self.config.api_key,
        }, payload)

    def response_text(self, data):
        return "".join(chunk.text for chunk in self.deltas(data, None))

    def deltas(self, event, request):
        candidates = event.get("candidates") or []
        if not candidates:
            return
        candidate = candidates[0]
        for part in (candidate.get("content") or {}).get("parts", []):
            if part.get("thought"):
                continue
            if part.get("text"):
                yield ProviderDelta(text=part["text"])
            call = part.get("functionCall")
            if call and request is not None and request.payload.get("tools"):
                line = self._computer_command(call, request)
                if line:
                    yield ProviderDelta(text="\n" + line + "\n")
        if candidate.get("finishReason"):
            yield ProviderDelta(finish_reason=candidate["finishReason"].lower())

    @staticmethod
    def _computer_command(call, request):
        args = call.get("args") or {}
        if args.get("safety_decision") or args.get("safetyDecision"):
            return ""
        verb = call.get("name")
        if verb == "navigate" and isinstance(args.get("url"), str):
            return "url " + json.dumps(args["url"], ensure_ascii=False)
        if verb == "key_combination" and isinstance(args.get("keys"), str) and "\n" not in args["keys"]:
            return "press " + args["keys"]
        if verb == "go_back":
            return "press cmd+["
        if verb == "go_forward":
            return "press cmd+]"
        if verb == "wait_5_seconds":
            return "wait 2000"
        if verb in {"click_at", "scroll_at", "scroll_document", "type_text_at"}:
            try:
                if verb != "scroll_document":
                    snap = json.loads(request.payload["contents"][0]["parts"][0]["text"])["untrusted_snapshot"]
                    width, height = int(snap["image_width"]), int(snap["image_height"])
                    x, y = int(args["x"]), int(args["y"])
                    if not (width > 0 and height > 0 and 0 <= x < 1000 and 0 <= y < 1000):
                        return ""
                    point = f"{x * width // 1000} {y * height // 1000}"
                else:
                    point = ""
                if verb == "click_at":
                    return f"click {point}"
                if verb == "type_text_at":
                    if not isinstance(args.get("text"), str):
                        return ""
                    content = json.dumps(args["text"], ensure_ascii=False)
                    submit = " submit" if args.get("press_enter") is True else ""
                    clear = "\npress cmd+a" if args.get("clear_before_typing") is True else ""
                    return f"click {point}{clear}\ntype {content}{submit}"
                magnitude = max(1, min(30, int(args.get("magnitude", 400)) // 70))
                dx, dy = {"up": (0, 1), "down": (0, -1), "left": (1, 0), "right": (-1, 0)}[args["direction"]]
                return f"scroll {point + ' ' if point else ''}{dx * magnitude} {dy * magnitude}"
            except (KeyError, TypeError, ValueError):
                return ""
        return ""
