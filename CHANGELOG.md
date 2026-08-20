# Changelog

All notable changes to `q` are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.9.0] - Unreleased

### Added
- `q uninstall` — interactively (or via `-y`/`--yes`/`-f`/`--force`) removes the `q`
  binary, `~/.config/q` (config + qignore), the session log directory, and any
  installed shell hook, then deletes itself. Prints a summary of what will be
  removed before prompting.
- `q uninstall-hooks` — strips the q session hook block from `~/.zshrc`,
  `~/.bashrc`, `~/.bash_profile`, and `~/.profile` without touching anything else.
- Both subcommands wired into zsh/bash/fish completions and `q -h`/`q --help`.

### Changed
- `q install-hook` now wraps the emitted block in `# >>> q session hook >>>` /
  `# <<< q session hook <<<` markers so `q uninstall-hooks` can locate and remove
  it precisely.
- `q install-hook` output routes its post-hook instructions to stderr (keeping
  stdout clean for piping, e.g. `q install-hook >> ~/.zshrc`) and now mentions
  `q uninstall-hooks` for removal.
- README: documented the new `## Uninstall` section and subcommand table entries.

## [0.8.0] - 2026-04-28

### Added
- `q code <prompt>` — code-only output with no explanation or markdown fences.

### Changed
- README updated for the new `q code` subcommand.

## [0.7.0] - 2026-04-28

### Added
- `q completions [bash|zsh|fish]` — prints a shell completion script for the
  given shell (or the current shell if omitted).

## [0.6.0] - Initial release

### Added
- Core `q` CLI: one-shot prompts, `q debug`/`q wtf` with terminal session
  context, `q log` (dry-run context preview), `q clear`, `q config`,
  `q install-hook`, `q ignore` (list/add/remove redaction patterns).
- `q-start` / `q-stop` shell aliases to resume/pause session logging.
- Multi-provider support: `openai`, `nova`, `azure`, `anthropic`, and custom
  OpenAI-compatible endpoints via `Q_ENDPOINT`/`Q_API_KEY`/`Q_MODEL`.
- qignore-based secret redaction before context is sent to the LLM.
