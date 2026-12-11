# apple-fm-swift

Shared Apple Foundation Models Swift library and helper. `CLAUDE.md` only imports this file.

## Commands
- Test: `swift test`
- Build: `swift build`

## Guardrails
- **Apple-provided models only:** Target Apple Foundation Models; do not add Ollama, LM Studio, or MLX backends.
- For cloud work, read `docs/CLOUD-WORK.md` before setup or implementation.
- Follow Fleet's current `/council` and `docs/model-routing.md` policy rather than hardcoded single-vendor reviewers.
- Include before/after test/command output (or screenshots when visual) in every PR.
- Keep repo bugs in GitHub Issues (`Closes #<n>`); cross-project milestones live in Linear (`MON-12`).
