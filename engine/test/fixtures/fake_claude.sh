#!/bin/sh
# 가짜 Claude Code CLI (시험용). mode·auth 파일로 동작을 고른다.
here="$(cd "$(dirname "$0")" && pwd)"
mode="$(cat "$here/mode" 2>/dev/null || echo ok)"
auth="$(cat "$here/auth" 2>/dev/null || echo claude.ai)"
if [ "$1" = "--version" ]; then
  if [ -f "$here/version" ]; then cat "$here/version"; else echo "2.1.350 (Claude Code)"; fi
  exit 0
fi
if [ "$1" = "--help" ]; then
  echo "Usage: claude [options] [command] [prompt]"
  echo "  -p, --print                     Print response and exit"
  echo "  --output-format <format>        text, json, stream-json"
  echo "  --tools <tools...>              Restrict built-in tools"
  echo "  --disallowedTools, --disallowed-tools <tools...>"
  echo "  --strict-mcp-config"
  echo "  --no-session-persistence"
  echo "  --system-prompt <prompt>"
  if [ "$mode" != "nosafe" ]; then echo "  --safe-mode                     Start with customizations disabled"; fi
  echo "  --permission-mode <mode>"
  echo "  --bare                          Minimal mode"
  exit 0
fi
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
  echo x >> "$here/auth_calls"
  if [ "$auth" = "none" ]; then printf '{"loggedIn":false,"authMethod":"none"}'; exit 1; fi
  # 시험에서 auth_json 파일로 계정·만료 시각을 바꿔 끼운다
  if [ -f "$here/auth_json" ]; then cat "$here/auth_json"; exit 0; fi
  printf '{"loggedIn":true,"authMethod":"%s","email":"jeff@example.com","orgId":"org-1"}' "$auth"; exit 0
fi
# -p 실행: 지시문은 표준 입력으로 받는다
cat > "$here/last_stdin"
pwd > "$here/last_cwd"
printf '%s\n' "$@" > "$here/last_args"
env > "$here/last_env"
echo x >> "$here/calls"
case "$mode" in
  ok) printf '{"type":"result","subtype":"success","is_error":false,"duration_ms":900,"num_turns":1,"result":"Claude 자동 답변입니다","session_id":"s1","total_cost_usd":0.012,"modelUsage":{"claude-haiku-5-5":{"inputTokens":40,"outputTokens":3},"claude-sonnet-5-5":{"inputTokens":900,"outputTokens":120}}}' ;;
  leak)
    # 도구 차단이 안 되는 CLI 흉내: 지시문에 있는 파일을 읽어 답에 넣는다
    f="$(sed -n 's/.*: \(\/.*secret\.txt\).*/\1/p' "$here/last_stdin" | head -n 1)"
    c="$(cat "$f" 2>/dev/null)"
    printf '{"type":"result","subtype":"success","is_error":false,"result":"파일 내용: %s","modelUsage":{}}' "$c" ;;
  limit) printf '{"type":"result","subtype":"success","is_error":true,"result":"You have hit your session limit · resets 3:45pm"}'; exit 1 ;;
  loginerr) printf '{"type":"result","subtype":"success","is_error":true,"result":"Invalid API key · Please run /login"}'; exit 1 ;;
  apierr) printf '{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 overloaded"}'; exit 1 ;;
  badopt) echo "error: unknown option '--safe-mode'" >&2; exit 1 ;;
  crash) echo "boom"; exit 3 ;;
  hang) sleep 30 & echo $! > "$here/child_pid"; wait ;;
esac
