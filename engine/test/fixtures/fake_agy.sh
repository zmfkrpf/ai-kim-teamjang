#!/bin/sh
here="$(cd "$(dirname "$0")" && pwd)"
mode="$(cat "$here/mode")"
if [ "$1" = "models" ]; then
  # 실제 agy(윈도우)처럼: 안내 문구는 stderr, 목록은 stdout에 '이름<탭>설명'
  printf 'Fetching available models...\n' >&2
  printf '\033[Kgemini-4-neon-high\tGemini Neon (High)\n'
  printf 'gemini-4-neon-low\tGemini Neon (Low)\n'
  printf 'claude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)\n'
  printf 'gemini-pro-orchestrator     Orchestrator (Carbon)\n'
  printf 'claude-opus-5-5-high        Claude Opus 5.5 (High)\n'
  exit 0
fi
if [ "$1" = "--help" ]; then
  echo "Usage: agy [options]"
  echo "  -p, --print <prompt>"
  if [ "$mode" != "nosettings" ]; then echo "  --settings <json>  per-invocation settings"; fi
  exit 0
fi
printf '%s' "$2" > "$here/last_prompt"
pwd > "$here/last_cwd"
env > "$here/last_env"
cp meeting.md "$here/last_meeting" 2>/dev/null || true
printf '%s\n' "$@" > "$here/last_args"
case "$mode" in
  ok) printf '{"conversation_id":"c1","status":"SUCCESS","response":"Gemini 구독 답변입니다","num_turns":1}' ;;
  limit) printf '{"status":"ERROR","error":"Usage Limit Reached. Your limit will reset in 3 days"}'; echo "quota exhausted" >&2; exit 1 ;;
  auth) echo "Error: authentication required" >&2; exit 1 ;;
  badopt) echo 'Error: --settings: unknown setting "useAiCredits"' >&2; exit 1 ;;
  empty) exit 0 ;;
  crash) echo "panic: boom" ; exit 3 ;;
  hang) sleep 30 & echo $! > "$here/child_pid"; wait ;;
esac
