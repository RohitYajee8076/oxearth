## Summary

Describe the change and why it is needed.

## Security & Quality Checklist

- [ ] Offline tests (`pytest -v`) pass with zero network calls and zero API keys.
- [ ] All execution paths route through `SafetyGate` and fail closed on unknown/error states.
- [ ] No untrusted data is interpolated into `innerHTML`, inline JS handlers, AppleScript, or PowerShell strings.
- [ ] No API keys, tokens, or password field values are written to logs, SSE events, snapshots, or `.oxflow.yaml` files.
- [ ] Any new GitHub Action references are pinned to a full 40-character commit SHA.
