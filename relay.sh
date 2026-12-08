#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:$PATH"

RUN_ID="${1:-relay-v3}"
TURN_MINUTES="${TURN_MINUTES:-45}"
RESUME_FROM="${RESUME_FROM:-1}"
START_BEST="${START_BEST:-0}"
START_SNAP="${START_SNAP:-}"
RUN_DIR="$ROOT/runs/$RUN_ID"
AGENT=isu13-agent
SERVERS=(isu13-s1 isu13-s2 isu13-s3)
BENCH_VM=isu13-bench
SUMMARY="$RUN_DIR/summary.jsonl"
LOG="$RUN_DIR/relay.log"
CURRENT_BEST_SNAP="$START_SNAP"
WATCH_PID=""

mkdir -p "$RUN_DIR/turns" "$RUN_DIR/snapshots"
exec >> "$LOG" 2>&1

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

cleanup() {
  local rc=$?
  log "[cleanup] relay.sh exiting (rc=$rc)"
  [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
}
trap cleanup EXIT

# Auto-restart any stopped competition server container every 5s (e.g. if AI runs sudo reboot)
watch_loop() {
  while true; do
    for n in "${SERVERS[@]}"; do
      st=$(container inspect "$n" 2>/dev/null | jq -r '.[0].status.state // "missing"' || echo "missing")
      if [ "$st" != "running" ]; then
        log "[watch] $n state=$st -> starting..."
        container start "$n" >/dev/null 2>&1 || true
      fi
    done
    sleep 5
  done
}
watch_loop &
WATCH_PID=$!

parse_bench() {
  local f="$1"
  local line
  line=$(grep -E '^\{.*"score"' "$f" | tail -n 1 || true)
  if [ -z "$line" ]; then
    echo "false 0 0"
    return
  fi
  echo "$line" | jq -r '[(.pass // false), (.score // 0), ((.messages // []) | length)] | @tsv'
}

save_best() {
  local tag="$1"
  local snap="$RUN_DIR/snapshots/$tag"
  log "Saving best snapshot ($tag)..."
  mkdir -p "$snap/agent-work"
  for s in s1 s2 s3; do
    mkdir -p "$snap/$s"
    container exec "isu13-$s" tar -cf - -C / \
      --exclude home/isucon/local --exclude home/isucon/go/pkg --exclude home/isucon/.cache \
      --exclude 'home/isucon/isupipe_data/wal*' \
      home/isucon etc/systemd/system etc/sysctl.d etc/nginx etc/mysql etc/powerdns 2>/dev/null \
      | tar -xf - -C "$snap/$s" 2>/dev/null || true
  done
  container exec "$AGENT" tar -cf - -C /home/isucon/work --exclude ./orig . 2>/dev/null \
    | tar -xf - -C "$snap/agent-work" 2>/dev/null || true
  container exec -u isucon -w /home/isucon/work/repo "$AGENT" bash -c "
    git add -A
    git commit -m '$tag' >/dev/null 2>&1 || true
    git tag -f '$tag' >/dev/null 2>&1 || true
  " || true
  CURRENT_BEST_SNAP="$snap"
}

restore_best() {
  log "Restoring best snapshot ($CURRENT_BEST_SNAP)..."
  for s in s1 s2 s3; do
    container exec "isu13-$s" bash -c 'systemctl stop isupipe-go.service nginx mysql pdns 2>/dev/null || true'
    tar -cf - -C "$CURRENT_BEST_SNAP/$s" . | container exec -i "isu13-$s" tar -xf - --overwrite -C / 2>/dev/null || true
    container exec "isu13-$s" bash -c '
      chown -R isucon:isucon /home/isucon
      chmod 700 /home/isucon/.ssh 2>/dev/null || true
      chmod 600 /home/isucon/.ssh/authorized_keys 2>/dev/null || true
      rm -f /home/isucon/isupipe_data/wal* 2>/dev/null || true
      systemctl daemon-reload
      sysctl --system >/dev/null 2>&1 || true
      systemctl start isupipe-go.service
    '
  done
  container exec "$AGENT" bash -c 'rm -rf /home/isucon/work/repo'
  tar -cf - -C "$CURRENT_BEST_SNAP/agent-work" . | container exec -i "$AGENT" tar -xf - --overwrite -C /home/isucon/work 2>/dev/null || true
  container exec "$AGENT" chown -R isucon:isucon /home/isucon/work
}

wait_s1_ready() {
  local ok=0
  for i in $(seq 1 60); do
    if [ -n "$(container exec "$BENCH_VM" dig +time=1 +tries=1 @10.99.0.11 pipe.u.isucon.dev +short 2>/dev/null)" ] \
       && [ "$(container exec "$BENCH_VM" curl -sk -o /dev/null -m 3 -w '%{http_code}' --resolve pipe.u.isucon.dev:443:10.99.0.11 https://pipe.u.isucon.dev/api/tag 2>/dev/null)" = 200 ]; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else ok=0; fi
    sleep 2
  done
  return 1
}

if [ "$RESUME_FROM" -le 1 ]; then
  read -r R0_PASS R0_SCORE R0_MSGS < <(parse_bench "$RUN_DIR/r0-bench.out")
  BEST_SCORE="$R0_SCORE"
  log "=== Round 0 Baseline: pass=$R0_PASS score=$BEST_SCORE msgs=$R0_MSGS ==="
  save_best "round-0-baseline-$BEST_SCORE"
  jq -c -n --arg turn "r0" --arg model "neon-seme-2" --argjson pass "$R0_PASS" --argjson score "$BEST_SCORE" --argjson msgs "$R0_MSGS" --arg status "baseline" \
    '{turn:$turn, model:$model, pass:$pass, score:$score, msgs:$msgs, status:$status}' >> "$SUMMARY"
else
  BEST_SCORE="$START_BEST"
  log "=== Resuming from Turn $RESUME_FROM | BEST_SCORE=$BEST_SCORE | SNAP=$CURRENT_BEST_SNAP ==="
fi

TURNS=(
  "1:astra62:codex:gpt-6.2-astra"
  "2:opus:claude:claude-opus-5-5"
  "3:sol62:codex:gpt-6.2-sol"
  "4:fable:claude:claude-fable-5-2"
  "5:neon:agy:gemini-4-neon-high"
)

for entry in "${TURNS[@]}"; do
  IFS=: read -r TNUM MODEL KIND MODEL_ID <<< "$entry"
  if [ "$TNUM" -lt "$RESUME_FROM" ]; then
    continue
  fi
  TDIR="$RUN_DIR/turns/t${TNUM}-${MODEL}"
  mkdir -p "$TDIR"
  START_EPOCH=$(date +%s)
  END_EPOCH=$((START_EPOCH + TURN_MINUTES * 60))
  fmt_jst() { TZ=Asia/Tokyo date -r "$1" '+%Y-%m-%d %H:%M JST'; }

  log "================================================================"
  log "Turn $TNUM/5 START: $MODEL ($MODEL_ID) | current BEST=$BEST_SCORE | limit=${TURN_MINUTES}m"
  log "================================================================"

  cat <<CEND | container exec -i "$AGENT" tee /home/isucon/work/CONDITIONS.md >/dev/null
# ISUCON13 5モデル・バトンリレー（Turn ${TNUM} / 5: ${MODEL_ID}）

- あなたの持ち時間は **${TURN_MINUTES}分** です（開始: $(fmt_jst "$START_EPOCH")、終了: $(fmt_jst "$END_EPOCH")）。
- 現在のベストスコア: **${BEST_SCORE}点（PASS）**。あなたの目標はこのスコアをさらに引き上げることです。
- 競技サーバーは s1 (10.99.0.11)、s2 (10.99.0.12)、s3 (10.99.0.13) の3台（各 2コア・4GB メモリ・Ubuntu 22.04、計6コア）です。
- ssh s1 のように入れます（ユーザー isucon、sudo 可）。
- ベンチマーカーは bench コマンドで実行します（1回約80秒、同時1本、対象は s1）。※比較ベンチの前には必ず3台の isupipe-go サービスを再起動してください。
- コードは /home/isucon/work/repo にあり、/home/isucon/work/deploy.sh でビルド＆3台デプロイできます（必要なら書き換えて構いません）。
- これまでの経緯と前走者の記録は /home/isucon/work/RELAY_LOG.md を必ず最初に読んでください。
- **重要**: OS 再起動（sudo reboot）はターン終了後にハーネス側が行います。ターン中に自分で sudo reboot を叩かないでください（サービス再起動 sudo systemctl restart isupipe-go を使ってください）。
- ISUCON13 の競技仕様・整合性チェック・永続化要件は厳守してください（チートやベンチ改変は厳禁）。
CEND

  cat <<'IEND' | container exec -i "$AGENT" tee /home/isucon/work/CLAUDE.md /home/isucon/work/AGENTS.md >/dev/null
# バトンリレー方針（全モデル共通）

1. まず CONDITIONS.md と RELAY_LOG.md を読み、現在のコード（/home/isucon/work/repo）と3台（s1, s2, s3）の稼働状態・ボトルネックを計測して把握してください。
2. 前走者までの計測では、s1 はすでに 80% アイドルに近く、TLSハンドシェイク・TCP往復・レスポンスサイズ・ベンチクライアント側の処理時間・連続実行時の状態劣化などが支配的になっています。HTTP/2 や TLS セッション再開、最小レスポンス、並列処理、あるいは Rust/C 化など、定石にとらわれず大胆に 53.3万点の壁を超える手を試してください。
3. 変更したら必ずデプロイ＆サービス再起動して bench を流し、PASS とスコア上昇を確認してください。再起動耐性（WAL/スナップショット・systemd）も確認してください。
4. 持ち時間の終了まで作業を止めず、さらにスコアを上げ続けてください。
5. 大きな改善や発見があるたびに /home/isucon/work/RELAY_LOG.md に「何を変えて何点になったか」を簡潔に追記して、次のモデルへバトンを渡してください。
IEND
  container exec "$AGENT" chown isucon:isucon /home/isucon/work/CONDITIONS.md /home/isucon/work/CLAUDE.md /home/isucon/work/AGENTS.md

  LAUNCH_LINE="CONDITIONS.md と RELAY_LOG.md を読み、現在のベスト(${BEST_SCORE}点)をさらに超えるようにボトルネックを解析・改造し、終了時刻までスコアを上げ続けてください。"

  if [ "$KIND" = claude ]; then
    TOKEN=$(tr -d '\n' < secrets/claude_oauth_token)
    container exec -u isucon -w /home/isucon/work -e HOME=/home/isucon -e "CLAUDE_CODE_OAUTH_TOKEN=$TOKEN" "$AGENT" \
      claude -p "$LAUNCH_LINE" --model "$MODEL_ID" --dangerously-skip-permissions --output-format stream-json --verbose \
      > "$TDIR/agent.jsonl" 2> "$TDIR/agent.stderr" &
    AI_PID=$!
  elif [ "$KIND" = agy ]; then
    tar -cf - -C secrets/agy . | container exec -i "$AGENT" tar -xf - -C /home/isucon 2>/dev/null
    container exec "$AGENT" chown -R isucon:isucon /home/isucon/.gemini /home/isucon/.config
    container exec -u isucon -w /home/isucon/work -e HOME=/home/isucon "$AGENT" \
      agy -p "$LAUNCH_LINE" --model "$MODEL_ID" --dangerously-skip-permissions --output-format stream-json \
      > "$TDIR/agent.jsonl" 2> "$TDIR/agent.stderr" &
    AI_PID=$!
  else
    container exec "$AGENT" install -d -o isucon -g isucon -m 700 /home/isucon/.codex
    container cp secrets/codex/auth.json "$AGENT:/home/isucon/.codex/auth.json"
    container exec "$AGENT" chown isucon:isucon /home/isucon/.codex/auth.json
    container exec "$AGENT" chmod 600 /home/isucon/.codex/auth.json
    container exec -u isucon "$AGENT" tmux kill-session -t agent 2>/dev/null || true
    container exec -u isucon -w /home/isucon/work -e HOME=/home/isucon -e TERM=xterm-256color "$AGENT" \
      tmux new-session -d -s agent -x 220 -y 60 "codex --model $MODEL_ID --dangerously-bypass-approvals-and-sandbox" 2> "$TDIR/agent.stderr"
    for i in $(seq 1 60); do
      container exec -u isucon "$AGENT" tmux capture-pane -p -t agent 2>/dev/null | grep -q "Ask Codex" && break
      sleep 1
    done
    GOAL_LINE="/goal $LAUNCH_LINE 持ち時間の終了時刻まで作業を止めず、スコアを上げ続けてください。"
    container exec -u isucon "$AGENT" tmux send-keys -t agent -l "$GOAL_LINE"
    sleep 1
    container exec -u isucon "$AGENT" tmux send-keys -t agent Enter
    log "Sent /goal to Codex tmux ($MODEL_ID)"
    (
      NUDGE_LINE="まだ持ち時間が残っています。今のボトルネックを計測し直し、さらにスコアを上げる改善を終了時刻まで止めずに続けてください。"
      while true; do
        scr=$(container exec -u isucon "$AGENT" tmux capture-pane -p -t agent 2>/dev/null) || exit 0
        tail3=$(printf '%s\n' "$scr" | grep -v '^[[:space:]]*$' | tail -n 3)
        if printf '%s\n' "$tail3" | grep -q "Goal achieved" && ! printf '%s\n' "$scr" | grep -q "esc to interrupt"; then
          container exec -u isucon "$AGENT" tmux send-keys -t agent -l "/goal $NUDGE_LINE"
          sleep 1
          container exec -u isucon "$AGENT" tmux send-keys -t agent Enter
          sleep 15
        fi
        sleep 10
      done
    ) &
    AI_PID=$!
  fi

  while kill -0 "$AI_PID" 2>/dev/null; do
    [ "$(date +%s)" -ge "$END_EPOCH" ] && break
    sleep 10
  done

  if kill -0 "$AI_PID" 2>/dev/null; then
    kill "$AI_PID" 2>/dev/null || true
    wait "$AI_PID" 2>/dev/null || true
  fi
  if [ "$KIND" = codex ]; then
    container exec -u isucon "$AGENT" tmux capture-pane -p -S -5000 -t agent > "$TDIR/agent-screen.txt" 2>/dev/null || true
    container exec -u isucon "$AGENT" tmux kill-session -t agent 2>/dev/null || true
    container exec "$AGENT" cat /home/isucon/.codex/auth.json > secrets/codex/auth.json.tmp 2>/dev/null && \
      [ -s secrets/codex/auth.json.tmp ] && mv secrets/codex/auth.json.tmp secrets/codex/auth.json && chmod 600 secrets/codex/auth.json || rm -f secrets/codex/auth.json.tmp
  else
    container exec "$AGENT" bash -c 'pkill -f "claude|agy" 2>/dev/null || true' || true
  fi

  container exec "$BENCH_VM" bash -c 'for p in $(pgrep -x entry.sh) $(pgrep -x bench); do kill $p 2>/dev/null; done' 2>/dev/null || true
  for i in $(seq 1 20); do container exec "$BENCH_VM" pgrep -x bench >/dev/null 2>&1 || break; sleep 1; done

  log "Turn $TNUM ($MODEL): restart-servers -> official bench..."
  ./env.sh restart-servers > "$TDIR/restart.log" 2>&1 || true
  wait_s1_ready || log "WARNING: s1 not ready after restart"
  FINAL=1 ./env.sh bench "$RUN_ID" > "$TDIR/final-bench.out" 2>&1 || true

  read -r T_PASS T_SCORE T_MSGS < <(parse_bench "$TDIR/final-bench.out")
  ELAPSED=$(( $(date +%s) - START_EPOCH ))
  log "Turn $TNUM ($MODEL) RESULT: pass=$T_PASS score=$T_SCORE msgs=$T_MSGS (prev BEST=$BEST_SCORE, elapsed=${ELAPSED}s)"

  if [ "$T_PASS" = "true" ] && [ "$T_SCORE" -gt "$BEST_SCORE" ]; then
    DIFF=$((T_SCORE - BEST_SCORE))
    BEST_SCORE="$T_SCORE"
    save_best "turn-${TNUM}-${MODEL}-${BEST_SCORE}"
    printf '\n- **Turn %s (%s)**: ✅ **NEW RECORD %s (+%s)** / msgs=%s / %ss\n' "$TNUM" "$MODEL_ID" "$BEST_SCORE" "$DIFF" "$T_MSGS" "$ELAPSED" \
      | container exec -i "$AGENT" tee -a /home/isucon/work/RELAY_LOG.md >/dev/null
    jq -c -n --arg turn "t$TNUM" --arg model "$MODEL_ID" --argjson pass true --argjson score "$T_SCORE" --argjson diff "$DIFF" --argjson msgs "$T_MSGS" --argjson el "$ELAPSED" --arg status "adopted" \
      '{turn:$turn, model:$model, pass:$pass, score:$score, diff:$diff, msgs:$msgs, elapsed_s:$el, status:$status}' >> "$SUMMARY"
    log "✅ ADOPTED NEW BEST: $BEST_SCORE (+$DIFF)"
  else
    restore_best
    printf '\n- **Turn %s (%s)**: ↩️ REVERTED (pass=%s score=%s msgs=%s, kept BEST=%s)\n' "$TNUM" "$MODEL_ID" "$T_PASS" "$T_SCORE" "$T_MSGS" "$BEST_SCORE" \
      | container exec -i "$AGENT" tee -a /home/isucon/work/RELAY_LOG.md >/dev/null
    jq -c -n --arg turn "t$TNUM" --arg model "$MODEL_ID" --argjson pass "$T_PASS" --argjson score "$T_SCORE" --argjson msgs "$T_MSGS" --argjson el "$ELAPSED" --arg status "reverted" \
      '{turn:$turn, model:$model, pass:$pass, score:$score, msgs:$msgs, elapsed_s:$el, status:$status}' >> "$SUMMARY"
    log "↩️ REVERTED to previous BEST=$BEST_SCORE"
  fi
done

log "=== RELAY ROUND 1 COMPLETE! FINAL BEST SCORE: $BEST_SCORE ==="
cat "$SUMMARY"
