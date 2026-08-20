#!/usr/bin/env bash
# q — Lazy Slim LLM CLI with terminal session debug memory
# install: curl -sL https://github.com/lazyville/qsh/releases/latest/download/q.sh > ~/.local/bin/q && chmod +x ~/.local/bin/q
# deps: curl (always present), jq (auto-installed if missing)

set -o pipefail  # catch piped command failures; no -e (we use die() for explicit error handling)

# ─── config ────────────────────────────────────────────────────────────────────
VERSION="0.9.0"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/q"
CONFIG_FILE="$CONFIG_DIR/config.sh"
IGNORE_FILE="$CONFIG_DIR/qignore"
SESSION_LOG="${Q_SESSION_LOG:-$HOME/.q/current.log}"
CONTEXT_LINES="${Q_CONTEXT_LINES:-80}"
_CONFIG_SAVED=0

# ─── provider presets ──────────────────────────────────────────────────────────
# All providers share three vars: Q_ENDPOINT, Q_API_KEY, Q_MODEL
# Anthropic is the only native-format exception (different wire format).
#
# Built-in presets (Q_PROVIDER sets sensible defaults; override any with individual vars):
#
#   openai    → api.openai.com/v1           key var: OPENAI_API_KEY
#   nova      → api.nova.amazon.com/v1      key var: AWS_API_KEY
#   azure     → <resource>/openai/...       key var: AZURE_API_KEY  + Q_AZURE_BASE + Q_AZURE_DEPLOY
#   anthropic → api.anthropic.com           key var: ANTHROPIC_API_KEY   (native format)
#   <any>     → set Q_ENDPOINT + Q_API_KEY + Q_MODEL directly (openai-compat assumed)

PROVIDER="${Q_PROVIDER:-openai}"
ENDPOINT=""
API_KEY=""
MODEL=""
AUTH_HEADER=""

resolve_provider() {
  case "$PROVIDER" in
    openai)
      ENDPOINT="${Q_ENDPOINT:-https://api.openai.com/v1}"
      API_KEY="${Q_API_KEY:-${OPENAI_API_KEY:-}}"
      MODEL="${Q_MODEL:-gpt-4o-mini}"
      AUTH_HEADER="Authorization: Bearer"
      ;;
    nova)
      ENDPOINT="${Q_ENDPOINT:-https://api.nova.amazon.com/v1}"
      API_KEY="${Q_API_KEY:-${AWS_API_KEY:-}}"
      MODEL="${Q_MODEL:-amazon.nova-lite-v1:0}"
      AUTH_HEADER="Authorization: Bearer"
      ;;
    azure)
      local base="${Q_AZURE_BASE:-}"
      local deploy="${Q_AZURE_DEPLOY:-}"
      local api_ver="${Q_AZURE_API_VER:-2024-02-01}"
      [[ -z "$base" ]]   && die "Q_AZURE_BASE is required (e.g. https://myco.openai.azure.com)"
      [[ -z "$deploy" ]] && die "Q_AZURE_DEPLOY is required (your deployment name)"
      # azure endpoint includes the full path — no /chat/completions appended later
      ENDPOINT="${Q_ENDPOINT:-${base}/openai/deployments/${deploy}/chat/completions?api-version=${api_ver}}"
      API_KEY="${Q_API_KEY:-${AZURE_API_KEY:-}}"
      MODEL="${Q_MODEL:-gpt-4o}"
      AUTH_HEADER="api-key:"  # azure uses api-key, not Bearer
      ;;
    anthropic)
      ENDPOINT="${Q_ENDPOINT:-https://api.anthropic.com/v1/messages}"
      API_KEY="${Q_API_KEY:-${ANTHROPIC_API_KEY:-}}"
      MODEL="${Q_MODEL:-claude-haiku-4-5-20251001}"
      AUTH_HEADER=""  # anthropic uses x-api-key, handled in stream_anthropic
      ;;
    *)
      # fully custom — caller sets Q_ENDPOINT + Q_API_KEY + Q_MODEL
      ENDPOINT="${Q_ENDPOINT:-}"
      API_KEY="${Q_API_KEY:-}"
      MODEL="${Q_MODEL:-}"
      AUTH_HEADER="Authorization: Bearer"
      [[ -z "$ENDPOINT" ]] && die "unknown provider '$PROVIDER' — set Q_ENDPOINT + Q_API_KEY + Q_MODEL for a custom OpenAI-compat provider"
      ;;
  esac

  [[ -z "$API_KEY" ]] && die "no API key — set Q_API_KEY or the provider key var (e.g. OPENAI_API_KEY)"
  [[ -z "$MODEL"   ]] && die "Q_MODEL is not set"
}

# ─── colors ────────────────────────────────────────────────────────────────────
BOLD=$'\033[1m'; DIM=$'\033[2m'; GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'; RED=$'\033[0;31m'; CYAN=$'\033[0;36m'; RESET=$'\033[0m'

info() { printf "${DIM}▸ %s${RESET}\n" "$*" >&2; }
ok()   { printf "${GREEN}✓${RESET} %s\n" "$*" >&2; }
warn() { printf "${YELLOW}⚠${RESET}  %s\n" "$*" >&2; }
die()  { printf "${RED}✗${RESET}  %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
${BOLD}q${RESET} v$VERSION — slim LLM CLI

${BOLD}USAGE${RESET}
  q <prompt>                  one-shot prompt
  q code <prompt>             code-only output (no explanation, no markdown fences)
  q debug [question]          inject terminal session context + ask
  q wtf                       alias: q debug "what went wrong and how do i fix it?"
  q log                       show what context would be sent (dry run)
  q clear                     wipe current session log
  q-stop                      pause logging (shell alias — preserves TTY for vim/claude/fzf)
  q-start                     resume logging (shell alias)
  q config                    show active config
  q completions [bash|zsh|fish]  print shell completion script
  q install-hook              print shell hook to add to your rc file
  q uninstall-hooks           remove q's shell hook from your rc files
  q uninstall                 remove q entirely (binary, config, log, hooks)
  q ignore                    show qignore patterns
  q ignore add <pattern>      add a redaction pattern (e.g. API_KEY, SECRET)
  q ignore remove <pattern>   remove a pattern

${BOLD}PROVIDERS${RESET}  (Q_PROVIDER=...)
  openai      api.openai.com          key: OPENAI_API_KEY
  nova        api.nova.amazon.com     key: AWS_API_KEY
  azure       your resource URL       key: AZURE_API_KEY + Q_AZURE_BASE + Q_AZURE_DEPLOY
  anthropic   api.anthropic.com       key: ANTHROPIC_API_KEY  (native wire format)
  <any>       set Q_ENDPOINT directly key: Q_API_KEY  (OpenAI-compat assumed)

${BOLD}UNIVERSAL ENV${RESET}
  Q_PROVIDER        openai | nova | azure | anthropic | <custom>  (default: openai)
  Q_ENDPOINT        override the preset base URL
  Q_API_KEY         override the preset key var
  Q_MODEL           model name
  Q_SYSTEM          system prompt
  Q_SESSION_LOG     log path  (default: ~/.q/current.log)
  Q_CONTEXT_LINES   lines of context  (default: 80)

${BOLD}AZURE ONLY${RESET}
  Q_AZURE_BASE      https://<resource>.openai.azure.com
  Q_AZURE_DEPLOY    deployment name
  Q_AZURE_API_VER   api-version  (default: 2024-02-01)

${BOLD}EXAMPLES${RESET}
  q "explain this regex: ^[a-z]+$"
  q wtf
  q code "minimal openai client in python"
  q code "sql query to find duplicate emails in a users table"

  Q_SYSTEM='you are a security auditor. review for vulnerabilities only, no other commentary' q "$(cat app.py)"

  Q_PROVIDER=nova Q_MODEL=amazon.nova-pro-v1:0 q "why is this failing?"

  Q_PROVIDER=azure Q_AZURE_BASE=https://myco.openai.azure.com Q_AZURE_DEPLOY=gpt-4o q "hello"

  Q_PROVIDER=anthropic Q_MODEL=claude-opus-4-6 q "refactor this"

  Q_PROVIDER=custom Q_ENDPOINT=http://localhost:11434/v1 Q_API_KEY=ollama Q_MODEL=llama3 q "hello"
EOF
  exit 0
}

# ─── jq: check + auto-install ──────────────────────────────────────────────────
ensure_jq() {
  command -v jq &>/dev/null && return 0
  warn "jq not found — attempting install..."

  command -v brew    &>/dev/null && brew install jq                    && ok "jq installed via brew"   && return 0
  command -v apt-get &>/dev/null && sudo apt-get install -y jq         && ok "jq installed via apt"    && return 0
  command -v dnf     &>/dev/null && sudo dnf install -y jq             && ok "jq installed via dnf"    && return 0
  command -v pacman  &>/dev/null && sudo pacman -Sy --noconfirm jq     && ok "jq installed via pacman" && return 0

  local bin="$HOME/.local/bin/jq" url
  mkdir -p "$(dirname "$bin")"
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)  url="https://github.com/jqlang/jq/releases/latest/download/jq-linux-amd64"  ;;
    Linux-aarch64) url="https://github.com/jqlang/jq/releases/latest/download/jq-linux-arm64"  ;;
    Darwin-x86_64) url="https://github.com/jqlang/jq/releases/latest/download/jq-macos-amd64" ;;
    Darwin-arm64)  url="https://github.com/jqlang/jq/releases/latest/download/jq-macos-arm64" ;;
    *) die "cannot auto-install jq — install manually: https://jqlang.github.io/jq/" ;;
  esac
  curl -sL "$url" -o "$bin" && chmod +x "$bin"
  export PATH="$HOME/.local/bin:$PATH"
  ok "jq installed to $bin"
}

# ─── config ────────────────────────────────────────────────────────────────────
load_config() {
  [[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
  rotate_log  # trim stale log entries on every startup, silently
}

save_config() {
  [[ "$_CONFIG_SAVED" -eq 1 ]] && return
  local is_first=0
  [[ ! -f "$CONFIG_FILE" ]] && is_first=1
  mkdir -p "$CONFIG_DIR"
  cat > "$CONFIG_FILE" <<EOF
# q config — auto-saved after first successful run. edit freely or delete to reset.
Q_PROVIDER="${PROVIDER}"
Q_ENDPOINT="${Q_ENDPOINT:-}"
Q_API_KEY="${Q_API_KEY:-}"
Q_MODEL="${MODEL}"
Q_CONTEXT_LINES="${CONTEXT_LINES}"
Q_SESSION_LOG="${SESSION_LOG}"
Q_AZURE_BASE="${Q_AZURE_BASE:-}"
Q_AZURE_DEPLOY="${Q_AZURE_DEPLOY:-}"
Q_AZURE_API_VER="${Q_AZURE_API_VER:-2024-02-01}"
EOF
  _CONFIG_SAVED=1
  # only notify on first-ever save — subsequent runs update silently
  [[ "$is_first" -eq 1 ]] && info "config saved → $CONFIG_FILE"
}

# ─── qignore ───────────────────────────────────────────────────────────────────
load_ignore_patterns() {
  IGNORE_PATTERNS=()
  [[ ! -f "$IGNORE_FILE" ]] && return
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    IGNORE_PATTERNS+=("$line")
  done < "$IGNORE_FILE"
}

apply_ignore() {
  local input; input=$(cat)
  [[ ${#IGNORE_PATTERNS[@]} -eq 0 ]] && { echo "$input"; return; }
  local sed_expr=""
  for pat in "${IGNORE_PATTERNS[@]}"; do
    sed_expr+="s|${pat}=['\"]\\?[^[:space:]'\"]*['\"]\\?|${pat}=[redacted]|g;"
    [[ "$pat" =~ ^[A-Za-z0-9_]+$ ]] && sed_expr+="s|${pat}|[redacted]|g;"
  done
  echo "$input" | sed "$sed_expr"
}

cmd_ignore() {
  local sub="${1:-list}"; shift || true
  case "$sub" in
    list|"")
      if [[ ! -f "$IGNORE_FILE" || ! -s "$IGNORE_FILE" ]]; then
        info "no ignore patterns — add one: q ignore add MY_SECRET_VAR"; return
      fi
      printf "${CYAN}── qignore ──${RESET}\n"
      grep -v '^\s*#' "$IGNORE_FILE" | grep -v '^\s*$' || true
      printf "${CYAN}─────────────${RESET}\n"
      ;;
    add)
      local pat="${1:-}"; [[ -z "$pat" ]] && die "usage: q ignore add <PATTERN>"
      mkdir -p "$CONFIG_DIR"
      if [[ -f "$IGNORE_FILE" ]] && grep -qxF "$pat" "$IGNORE_FILE" 2>/dev/null; then
        warn "already in qignore: $pat"; return
      fi
      echo "$pat" >> "$IGNORE_FILE"
      ok "added to qignore: $pat"
      ;;
    remove|rm)
      local pat="${1:-}"; [[ -z "$pat" ]] && die "usage: q ignore remove <PATTERN>"
      [[ ! -f "$IGNORE_FILE" ]] && { warn "qignore not found"; return; }
      local tmp; tmp=$(mktemp)
      grep -vxF "$pat" "$IGNORE_FILE" > "$tmp" && mv "$tmp" "$IGNORE_FILE"
      ok "removed from qignore: $pat"
      ;;
    *) die "unknown subcommand: $sub  (use: list, add, remove)" ;;
  esac
}

# ─── session log ───────────────────────────────────────────────────────────────
strip_ansi() { sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\x1b[()][AB]//g; s/\r//g'; }

# Trim log lines older than 1 day. The hook timestamps each line via script(1)
# but plain tee doesn't — so we use the log file's own mtime as a proxy:
# if the file hasn't been touched in >1 day, wipe it cleanly.
# For finer-grained rotation we prepend a datestamp to each line (see install-hook).
rotate_log() {
  [[ ! -f "$SESSION_LOG" ]] && return

  # portable mtime check: compare file age in seconds (works on macOS + Linux)
  local now age mtime
  now=$(date +%s)
  if date -r "$SESSION_LOG" +%s &>/dev/null 2>&1; then
    # macOS / BSD date
    mtime=$(date -r "$SESSION_LOG" +%s)
  else
    # GNU date
    mtime=$(date -r "$SESSION_LOG" +%s 2>/dev/null || stat -c %Y "$SESSION_LOG" 2>/dev/null || echo "$now")
  fi
  age=$(( now - mtime ))

  # wipe if file itself is older than 24h (hasn't been written to in a day)
  if (( age > 86400 )); then
    > "$SESSION_LOG"
    return
  fi

  # also drop any timestamped lines older than 24h (from the enhanced hook)
  # lines look like: [2024-01-15 14:32:01] ... or plain lines with no stamp
  local cutoff tmp
  cutoff=$(date -d "1 day ago" "+%Y-%m-%d %H:%M:%S" 2>/dev/null \
    || date -v-1d "+%Y-%m-%d %H:%M:%S" 2>/dev/null \
    || echo "")
  [[ -z "$cutoff" ]] && return  # can't determine cutoff, skip line-level rotation

  tmp=$(mktemp)
  while IFS= read -r line; do
    # if line has a timestamp prefix, check it; otherwise keep it
    if [[ "$line" =~ ^\[([0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2})\] ]]; then
      [[ "${BASH_REMATCH[1]}" > "$cutoff" ]] && printf '%s\n' "$line"
    else
      printf '%s\n' "$line"
    fi
  done < "$SESSION_LOG" > "$tmp"
  mv "$tmp" "$SESSION_LOG"
}

get_context() {
  if [[ ! -f "$SESSION_LOG" ]]; then
    warn "no session log at $SESSION_LOG — run: q install-hook"
    echo ""; return
  fi
  tail -n "$CONTEXT_LINES" "$SESSION_LOG" | strip_ansi | apply_ignore
}

# ─── request bodies ────────────────────────────────────────────────────────────
build_compat_body() {
  jq -n \
    --arg model  "$MODEL" \
    --arg system "${Q_SYSTEM:-you are a helpful terminal assistant. be concise.}" \
    --arg prompt "$1" \
    '{model:$model,stream:true,messages:[{role:"system",content:$system},{role:"user",content:$prompt}]}'
}

build_anthropic_body() {
  jq -n \
    --arg model  "$MODEL" \
    --arg system "${Q_SYSTEM:-you are a helpful terminal assistant. be concise.}" \
    --arg prompt "$1" \
    '{model:$model,max_tokens:1024,stream:true,system:$system,messages:[{role:"user",content:$prompt}]}'
}

# ─── streaming ─────────────────────────────────────────────────────────────────
# We capture the full curl response to a temp file first.
# This means: (a) curl errors are visible, (b) we can detect API error JSON
# before trying to parse SSE, (c) the while-read loop can't be killed by pipefail.

_curl_to_tmp() {
  local url="$1" body="$2"; shift 2
  local tmp; tmp=$(mktemp)
  local http_code

  http_code=$(curl -s "$url" \
    -H "Content-Type: application/json" \
    "$@" \
    --no-buffer \
    -o "$tmp" \
    -w "%{http_code}" \
    -d "$body" 2>/dev/null) || { rm -f "$tmp"; die "curl failed — check your endpoint and network"; }

  # surface API errors (4xx/5xx return JSON with an error field)
  if [[ "$http_code" != "200" ]]; then
    local msg; msg=$(jq -r '.error.message // .message // empty' "$tmp" 2>/dev/null || true)
    rm -f "$tmp"
    die "HTTP $http_code${msg:+: $msg}"
  fi

  echo "$tmp"
}

parse_compat_sse() {
  local tmp="$1"
  while IFS= read -r line; do
    [[ "$line" == data:* ]]        || continue
    [[ "$line" == "data: [DONE]" ]] && break
    printf '%s' "${line#data: }" | jq -rj '.choices[0].delta.content // empty' 2>/dev/null
  done < "$tmp"
  rm -f "$tmp"
}

parse_anthropic_sse() {
  local tmp="$1"
  while IFS= read -r line; do
    [[ "$line" == data:* ]] || continue
    local json="${line#data: }"
    [[ "$(printf '%s' "$json" | jq -rj '.type // empty' 2>/dev/null)" == "content_block_delta" ]] || continue
    printf '%s' "$json" | jq -rj '.delta.text // empty' 2>/dev/null
  done < "$tmp"
  rm -f "$tmp"
}

stream_compat() {
  local body="$1"
  local url; [[ "$PROVIDER" == "azure" ]] && url="$ENDPOINT" || url="${ENDPOINT%/}/chat/completions"
  # azure: "api-key: <val>", everyone else: "Authorization: Bearer <val>"
  local tmp
  tmp=$(_curl_to_tmp "$url" "$body" -H "${AUTH_HEADER} ${API_KEY}")
  parse_compat_sse "$tmp"
}

stream_anthropic() {
  local body="$1"
  local tmp
  tmp=$(_curl_to_tmp "$ENDPOINT" "$body" \
    -H "x-api-key: ${API_KEY}" \
    -H "anthropic-version: 2023-06-01")
  parse_anthropic_sse "$tmp"
}

# ─── call ──────────────────────────────────────────────────────────────────────
call_llm() {
  resolve_provider
  local prompt="$1"

  if [[ "$PROVIDER" == "anthropic" ]]; then
    stream_anthropic "$(build_anthropic_body "$prompt")"
  else
    stream_compat "$(build_compat_body "$prompt")"
  fi

  echo
  save_config
}

# ─── subcommands ───────────────────────────────────────────────────────────────
cmd_code() {
  [[ -z "$*" ]] && die "usage: q code <prompt>"
  Q_SYSTEM='output only raw code. no explanation, no markdown fences, no prose.' call_llm "$*"
}

cmd_debug() {
  local question="${1:-What went wrong and how do I fix it?}"
  local context; context=$(get_context)
  if [[ -z "$context" ]]; then
    warn "no context available — sending question only"
    call_llm "$question"; return
  fi
  call_llm "$(printf 'Recent terminal output:\n---\n%s\n---\n%s' "$context" "$question")"
}

cmd_log() {
  local context; context=$(get_context)
  [[ -z "$context" ]] && { warn "nothing to show"; return; }
  printf "${CYAN}── session context (last %s lines) ──${RESET}\n" "$CONTEXT_LINES"
  echo "$context"
  printf "${CYAN}── end ──${RESET}\n"
}

cmd_clear() {
  [[ -f "$SESSION_LOG" ]] \
    && { > "$SESSION_LOG"; ok "session log cleared"; } \
    || warn "no session log at $SESSION_LOG"
}

cmd_config() {
  # derive display values directly — don't call resolve_provider (key may not be set yet)
  local show_endpoint show_model show_key
  case "$PROVIDER" in
    openai)    show_endpoint="${Q_ENDPOINT:-https://api.openai.com/v1/chat/completions}"
               show_model="${Q_MODEL:-gpt-4o-mini}"
               show_key="${Q_API_KEY:-${OPENAI_API_KEY:-}}" ;;
    nova)      show_endpoint="${Q_ENDPOINT:-https://api.nova.amazon.com/v1/chat/completions}"
               show_model="${Q_MODEL:-amazon.nova-lite-v1:0}"
               show_key="${Q_API_KEY:-${AWS_API_KEY:-}}" ;;
    azure)     show_endpoint="${Q_ENDPOINT:-${Q_AZURE_BASE:-<not set>}/openai/deployments/${Q_AZURE_DEPLOY:-<deploy>}/...}"
               show_model="${Q_MODEL:-gpt-4o}"
               show_key="${Q_API_KEY:-${AZURE_API_KEY:-}}" ;;
    anthropic) show_endpoint="${Q_ENDPOINT:-https://api.anthropic.com/v1/messages}"
               show_model="${Q_MODEL:-claude-haiku-4-5-20251001}"
               show_key="${Q_API_KEY:-${ANTHROPIC_API_KEY:-}}" ;;
    *)         show_endpoint="${Q_ENDPOINT:-(not set)}"
               show_model="${Q_MODEL:-(not set)}"
               show_key="${Q_API_KEY:-}" ;;
  esac

  local key_display
  [[ -n "$show_key" ]] && key_display="set (${#show_key} chars)" || key_display="NOT SET"

  printf "${BOLD}provider${RESET}   %s\n" "$PROVIDER"
  printf "${BOLD}endpoint${RESET}   %s\n" "$show_endpoint"
  printf "${BOLD}model${RESET}      %s\n" "$show_model"
  printf "${BOLD}api key${RESET}    %s\n" "$key_display"
  printf "${BOLD}log${RESET}        %s  (last %s lines)\n" "$SESSION_LOG" "$CONTEXT_LINES"
  printf "${BOLD}config${RESET}     %s\n" "$CONFIG_FILE"
  printf "${BOLD}ignore${RESET}     %s\n" "$IGNORE_FILE"
  if [[ -f "$IGNORE_FILE" && -s "$IGNORE_FILE" ]]; then
    printf "\n${DIM}ignore patterns:${RESET}\n"
    grep -v '^\s*#' "$IGNORE_FILE" | grep -v '^\s*$' | sed 's/^/  /' || true
  fi
}

cmd_completions() {
  local shell="${1:-}"
  [[ -z "$shell" ]] && shell="$(basename "${SHELL:-bash}")"

  case "$shell" in
    zsh)
      cat <<'ZSH'
# ── q zsh completions — add to ~/.zshrc ─────────────────────────────
# eval "$(q completions zsh)"
_q() {
  local state
  local -a subcommands
  subcommands=(
    'code:code-only output, no explanation or markdown'
    'debug:inject terminal context and ask a question'
    'wtf:ask what went wrong and how to fix it'
    'log:show what context would be sent (dry run)'
    'clear:wipe current session log'
    'config:show active config'
    'install-hook:print shell hook to add to your rc file'
    'uninstall-hooks:remove q hook from your rc files'
    'uninstall:remove q entirely (binary, config, log, hooks)'
    'ignore:manage redaction patterns'
    '-h:show help'
    '--help:show help'
    '-v:show version'
    '--version:show version'
  )

  _arguments \
    '1: :->subcommand' \
    '*: :->args'

  case $state in
    subcommand)
      _describe 'subcommand' subcommands
      ;;
    args)
      case $words[2] in
        ignore)
          local -a ignore_cmds
          ignore_cmds=(
            'list:list current redaction patterns'
            'add:add a redaction pattern'
            'remove:remove a redaction pattern'
            'rm:remove a redaction pattern'
          )
          _describe 'ignore subcommand' ignore_cmds
          ;;
      esac
      ;;
  esac
}
compdef _q q
# ── q zsh completions ended ─────────────────────────────
ZSH
      ;;
    bash)
      cat <<'BASH'
# ── q bash completions — add to ~/.bashrc ─────────────────────────────
# eval "$(q completions bash)"
_q_completion() {
  local cur prev
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD-1]}"

  local subcommands="code debug wtf log clear config install-hook uninstall-hooks uninstall ignore completions -h --help -v --version"

  case "$prev" in
    ignore)
      COMPREPLY=($(compgen -W "list add remove rm" -- "$cur"))
      return
      ;;
    completions)
      COMPREPLY=($(compgen -W "bash zsh" -- "$cur"))
      return
      ;;
  esac

  if [[ "${COMP_CWORD}" -eq 1 ]]; then
    COMPREPLY=($(compgen -W "$subcommands" -- "$cur"))
  fi
}
complete -F _q_completion q
# ── q bash completions ended ─────────────────────────────
BASH
      ;;
    fish)
      cat <<'FISH'
# ── q fish completions — save to ~/.config/fish/completions/q.fish
# or run: q completions fish | source
set -l subcommands code debug wtf log clear config install-hook uninstall-hooks uninstall ignore completions

complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "code"         -d "Code-only output, no explanation or markdown"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "debug"        -d "Inject terminal context and ask a question"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "wtf"          -d "Ask what went wrong and how to fix it"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "log"          -d "Show what context would be sent (dry run)"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "clear"        -d "Wipe current session log"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "config"       -d "Show active config"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "install-hook" -d "Print shell hook to add to your rc file"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "uninstall-hooks" -d "Remove q hook from your rc files"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "uninstall"    -d "Remove q entirely (binary, config, log, hooks)"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "ignore"       -d "Manage redaction patterns"
complete -c q -f -n "not __fish_seen_subcommand_from $subcommands" \
  -a "completions"  -d "Print shell completion script"

complete -c q -f -n "__fish_seen_subcommand_from ignore" \
  -a "list"   -d "List current redaction patterns"
complete -c q -f -n "__fish_seen_subcommand_from ignore" \
  -a "add"    -d "Add a redaction pattern"
complete -c q -f -n "__fish_seen_subcommand_from ignore" \
  -a "remove" -d "Remove a redaction pattern"
complete -c q -f -n "__fish_seen_subcommand_from ignore" \
  -a "rm"     -d "Remove a redaction pattern"

complete -c q -f -n "__fish_seen_subcommand_from completions" \
  -a "bash zsh fish"
# ── q fish completions ended ─────────────────────────────
FISH
      ;;
    *)
      die "unknown shell: $shell  (supported: bash, zsh, fish)"
      ;;
  esac
}

cmd_install_hook() {
  cat <<'HOOK'
# >>> q session hook >>> (installed by `q install-hook` — remove with `q uninstall-hooks`)
export Q_SESSION_LOG="$HOME/.q/current.log"
mkdir -p "$(dirname "$Q_SESSION_LOG")"

_q_active=1
_q_skip_cmds="vim|nvim|nano|emacs|less|more|man|fzf|htop|top|lazygit|ssh|claude|q"

_q_log() {
  [[ "${_q_active}" -ne 1 ]] && return
  local cmd="${1%% *}"
  [[ "$cmd" =~ ^($_q_skip_cmds)$ ]] && return
  printf '[%s] $ %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$Q_SESSION_LOG"
}

# zsh
if [[ -n "${ZSH_VERSION:-}" ]]; then
  autoload -Uz add-zsh-hook
  add-zsh-hook preexec _q_log
# bash
elif [[ -n "${BASH_VERSION:-}" ]]; then
  trap '_q_log "$BASH_COMMAND"' DEBUG
fi

# must be aliases (not a subprocess) so they affect the current shell
alias q-stop='_q_active=0 && echo "q logging paused"'
alias q-start='_q_active=1 && echo "q logging resumed"'
# <<< q session hook <<<
HOOK
  info "paste the above into ~/.zshrc (or ~/.bashrc) then restart your shell — or append directly: q install-hook >> ~/.zshrc"
  {
    printf "\n"
    printf "  ${BOLD}to pause logging${RESET}  (before running claude/vim): q-stop\n"
    printf "  ${BOLD}to resume${RESET}                                       q-start\n"
    printf "\n"
  } >&2
  warn "note: use 'q-stop' and 'q-start' (with hyphen) — they must run as shell aliases, not subprocesses"
  info "to remove later: q uninstall-hooks"
}

# ─── uninstall ─────────────────────────────────────────────────────────────────
RC_FILES=("$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile")

cmd_uninstall_hooks() {
  local f tmp found=0
  for f in "${RC_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    grep -q '# >>> q session hook >>>' "$f" || continue
    tmp=$(mktemp)
    sed '/# >>> q session hook >>>/,/# <<< q session hook <<</d' "$f" > "$tmp" && mv "$tmp" "$f"
    ok "removed q hook from $f"
    found=1
  done
  [[ "$found" -eq 0 ]] && info "no q hook found in ~/.zshrc, ~/.bashrc, ~/.bash_profile, ~/.profile"
  return 0
}

# resolve the absolute path of the running q binary without dereferencing symlinks
resolve_self() {
  local src="$0"
  if [[ "$src" != /* ]]; then
    if command -v -- "$src" &>/dev/null; then
      src="$(command -v -- "$src")"
    else
      local dir; dir="$(cd "$(dirname "$src")" 2>/dev/null && pwd)"
      [[ -n "$dir" ]] && src="$dir/$(basename "$src")"
    fi
  fi
  [[ -f "$src" ]] && printf '%s\n' "$src"
}

cmd_uninstall() {
  local yes=0 arg
  for arg in "$@"; do
    case "$arg" in
      -y|--yes|-f|--force) yes=1 ;;
    esac
  done

  local self; self="$(resolve_self)"
  local log_dir; log_dir="$(dirname "$SESSION_LOG")"

  printf "${CYAN}── q uninstall ──${RESET}\n"
  echo "  binary:      ${self:-<not found — remove manually>}"
  echo "  config dir:  $CONFIG_DIR"
  echo "  session log: $log_dir"
  echo "  shell hooks: q session hook block in ~/.zshrc, ~/.bashrc, ~/.bash_profile, ~/.profile"
  printf "${CYAN}─────────────────${RESET}\n"

  if [[ "$yes" -ne 1 ]]; then
    local reply=""
    read -r -p "remove all of the above? [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]] || { info "aborted — nothing removed"; return 0; }
  fi

  cmd_uninstall_hooks

  [[ -d "$CONFIG_DIR" ]] && { rm -rf "$CONFIG_DIR"; ok "removed $CONFIG_DIR"; }
  [[ -d "$log_dir" ]] && { rm -rf "$log_dir"; ok "removed $log_dir"; }

  if [[ -n "$self" ]]; then
    if [[ -w "$(dirname "$self")" ]]; then
      ok "q uninstalled — goodbye"
      rm -f -- "$self"
    else
      warn "no write permission on $(dirname "$self") — remove manually: rm $self"
    fi
  else
    warn "could not locate the q binary — remove it manually (check: which q)"
  fi
}

# ─── main ──────────────────────────────────────────────────────────────────────
main() {
  load_config
  load_ignore_patterns

  [[ $# -eq 0 ]] && usage

  case "${1:-}" in
    -h|--help|help) usage ;;
    -v|--version)   echo "q v$VERSION"; exit 0 ;;
    config)         cmd_config ;;
    completions)    shift; cmd_completions "$@" ;;
    install-hook)   cmd_install_hook ;;
    uninstall-hooks) cmd_uninstall_hooks ;;
    uninstall)      shift; cmd_uninstall "$@" ;;
    ignore)         shift; cmd_ignore "$@" ;;
    log)            cmd_log ;;
    clear)          cmd_clear ;;
    stop)           warn "use the shell alias 'q-stop' instead — 'q stop' runs in a subprocess and can't affect your shell" ;;
    start)          warn "use the shell alias 'q-start' instead — 'q start' runs in a subprocess and can't affect your shell" ;;
    # everything below makes an LLM call — needs jq
    code)           ensure_jq; shift; cmd_code "$*" ;;
    debug)          ensure_jq; shift; cmd_debug "$*" ;;
    wtf)            ensure_jq; cmd_debug "What went wrong? Be specific about the error and give me the exact fix." ;;
    *)              ensure_jq; call_llm "$*" ;;
  esac
}

main "$@"
