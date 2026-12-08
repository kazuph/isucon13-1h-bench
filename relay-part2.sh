#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:$PATH"

RUN_ID="${1:-relay-v3-part2}"
TURN_MINUTES="${TURN_MINUTES:-45}"
RESUME_FROM="${RESUME_FROM:-1}"
START_BEST="${START_BEST:-553193}"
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
  log "[cleanup] relay-part2.sh exiting (rc=$rc)"
  [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
}
trap cleanup EXIT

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
  mkdir -p "$snap/agent-work" "$snap/bench"
  for s in s1 s2 s3; do
    mkdir -p "$snap/$s"
    container exec "isu13-$s" tar -cf - -C / \
      --exclude home/isucon/local --exclude home/isucon/go/pkg --exclude home/isucon/.cache \
      --exclude 'home/isucon/isupipe_data/wal*' \
      home/isucon etc/systemd/system etc/sysctl.d etc/nginx etc/mysql etc/powerdns 2>/dev/null \
      | tar -xf - -C "$snap/$s" 2>/dev/null || true
  done
  container exec "$BENCH_VM" cat /opt/bench/bench > "$snap/bench/bench" 2>/dev/null || true
  container exec "$BENCH_VM" cat /opt/bench/entry.sh > "$snap/bench/entry.sh" 2>/dev/null || true
  container exec "$AGENT" tar -cf - -C /home/isucon/work --exclude ./orig . 2>/dev/null \
    | tar -xf - -C "$snap/agent-work" 2>/dev/null || true
  for rdir in /home/isucon/work/repo /home/isucon/work/bench-repo; do
    container exec -u isucon -w "$rdir" "$AGENT" bash -c "
      git add -A
      git commit -m '$tag' >/dev/null 2>&1 || true
      git tag -f '$tag' >/dev/null 2>&1 || true
    " || true
  done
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
  if [ -s "$CURRENT_BEST_SNAP/bench/bench" ]; then
    container exec -i "$BENCH_VM" bash -c 'cat > /opt/bench/bench.new && chmod 0755 /opt/bench/bench.new && mv /opt/bench/bench.new /opt/bench/bench' < "$CURRENT_BEST_SNAP/bench/bench" || true
  fi
  if [ -s "$CURRENT_BEST_SNAP/bench/entry.sh" ]; then
    container exec -i "$BENCH_VM" bash -c 'cat > /opt/bench/entry.sh && chmod 0755 /opt/bench/entry.sh' < "$CURRENT_BEST_SNAP/bench/entry.sh" || true
  fi
  container exec "$AGENT" bash -c 'rm -rf /home/isucon/work/repo /home/isucon/work/bench-repo'
  tar -cf - -C "$CURRENT_BEST_SNAP/agent-work" . | container exec -i "$AGENT" tar -xf - --overwrite -C /home/isucon/work 2>/dev/null || true
  container exec "$AGENT" chown -R isucon:isucon /home/isucon/work
}

wait_s1_ready() {
  local ok=0
  container exec "$BENCH_VM" ip neigh flush all 2>/dev/null || true
  for i in $(seq 1 60); do
    if [ -n "$(container exec "$BENCH_VM" dig +time=1 +tries=1 @10.99.0.11 pipe.u.isucon.dev +short 2>/dev/null)" ] \
       && [ "$(container exec "$BENCH_VM" curl -sk -o /dev/null -m 3 -w '%{http_code}' --resolve pipe.u.isucon.dev:443:10.99.0.11 https://pipe.u.isucon.dev/api/tag 2>/dev/null)" = 200 ]; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else ok=0; fi
    sleep 2
  done
  return 1
}

BEST_SCORE="$START_BEST"
if [ "$RESUME_FROM" -le 1 ]; then
  log "=== Part 2 Baseline: score=$BEST_SCORE (Part 1 Winner: turn-5-neon-553193 + unmodified bench) ==="
  cat <<RLOG | container exec -i "$AGENT" tee /home/isucon/work/RELAY_PART2_LOG.md >/dev/null
# ISUCON13 Part 2: Benchmarker + Server Co-Optimization Baton Relay ($RUN_ID)

- **Baseline** (Part 1 final server + unmodified official benchmarker): PASS / score=$BEST_SCORE
  - Part 1 established that s1 CPU is <30% busy (<0.1ms per API) and **the benchmarker client itself (isu13-bench, 2 vCPU) is now the primary bottleneck**!
  - Goal: Optimize **the benchmarker's pure runtime performance** (and co-optimize server if beneficial) while **STRICTLY preserving 100% of ISUCON13's specification, scenarios, validation checks, error judgments, concurrency/timing rules, TLS verification, and scoring formula**.
RLOG
  container exec "$AGENT" chown isucon:isucon /home/isucon/work/RELAY_PART2_LOG.md
  save_best "p2-baseline-$BEST_SCORE"
  jq -c -n --arg turn "p2-r0" --arg model "part1-winner-orig-bench" --argjson pass true --argjson score "$BEST_SCORE" --arg status "baseline" \
    '{turn:$turn, model:$model, pass:$pass, score:$score, status:$status}' >> "$SUMMARY"
else
  log "=== Resuming Part 2 from Turn $RESUME_FROM | BEST_SCORE=$BEST_SCORE | SNAP=$CURRENT_BEST_SNAP ==="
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
  log "Part 2 Turn $TNUM/5 START: $MODEL ($MODEL_ID) | current BEST=$BEST_SCORE | limit=${TURN_MINUTES}m"
  log "================================================================"

  cat <<CEND | container exec -i "$AGENT" tee /home/isucon/work/CONDITIONS.md >/dev/null
# ISUCON13 Part 2: 攻め（ベンチマーカー）× 受け（サーバー）超最適化（Turn ${TNUM} / 5: ${MODEL_ID}）

- あなたの持ち時間は **${TURN_MINUTES}分** です（開始: $(fmt_jst "$START_EPOCH")、終了: $(fmt_jst "$END_EPOCH")）。
- 現在のベストスコア: **${BEST_SCORE}点（PASS）**。
- **サーバー側コード**: /home/isucon/work/repo（/home/isucon/work/deploy.sh で s1〜s3 にデプロイ）
- **ベンチマーカー側コード**: /home/isucon/work/bench-repo（/home/isucon/work/deploy-bench.sh で isu13-bench:/opt/bench/bench にビルド＆デプロイ可能！原本バイナリは /opt/bench/bench.orig に保全済み）
- **isu13-bench への SSH**: ssh -i /home/isucon/.ssh/id_isucon root@10.99.0.200 でプロファイル採取等が可能（ベンチマーカー VM は 2コア・4GB メモリ）
- ベンチ実行コマンド: bench（比較計測の前は必ず3台の isupipe-go サービスを再起動してください）
- これまでの記録は /home/isucon/work/RELAY_PART2_LOG.md を必ず最初に読んでください。
- **重要**: OS 再起動（sudo reboot）はハーネス側が行うため自分で叩かないでください。
CEND

  cat <<'IEND' | container exec -i "$AGENT" tee /home/isucon/work/CLAUDE.md /home/isucon/work/AGENTS.md >/dev/null
# Part 2 厳守ルール（攻め×受けの純粋な性能最適化）

## 🚨 絶対禁止事項（仕様・検証項目の改変は一切禁止！）
- ベンチマーカーの **競技仕様・シナリオ・検証項目・整合性チェック・エラー判定・スコア計算式・待機時間(Sleep/Ticker)・タイムアウト・並列度上限・負荷パラメータ・DNS水責め・TLS証明書検証(--enable-ssl)** は **1ミリも変えてはいけません**。
- 検証をスキップしたり、リクエスト内容を簡略化したり、スコア計算や負荷倍率をいじるチートは完全失格（リバート）です。
- すべての変更は終了後に `git diff bench-orig` で厳格に監査されます。

## ✅ 許可されていること（純粋な実行性能の超最適化）
1. **ベンチマーカー側の純粋な高速化** (`/home/isucon/work/bench-repo`):
   - まず isu13-bench 上で CPU / メモリ / GC プロファイルを取り、ベンチマーカーが何に CPU を消費しているか特定してください（TLS クライアントハンドシェイク・X25519/RSA検証・JSON デコード/エンコード・HTTP/1.1 クライアント・SHA256/画像検証・Go GC・バッファ確保・ログ生成など）。
   - 検証ロジックを 100% 同一に保ったまま、ゼロアロケーション化・バッファプール・高速 JSON パーサー・Go `crypto/tls` / 暗号ライブラリ高速化 (OpenSSL/libsodium/CGO)・`GOGC`/`GOMEMLIMIT`・PGO 等で純粋な実行効率を極限まで高めてください。
   - **ベンチマーカーのユニットテストや検証機能が100%同一に動作することを確認してください。**
2. **サーバー側との協調最適化** (`/home/isucon/work/repo`):
   - サーバー側（s1〜s3）も必要に応じてさらに高速化可能です（ISUCON13 仕様・永続化・再起動耐性は厳守）。
3. 大きな改善が通るたびに `/home/isucon/work/RELAY_PART2_LOG.md` に「何を変えて（なぜ仕様不変で安全か）、何点になったか」を簡潔に追記してください。
4. 持ち時間の終了まで作業を止めず、攻め×受けの極限スコアを目指してください！
IEND
  container exec "$AGENT" chown isucon:isucon /home/isucon/work/CONDITIONS.md /home/isucon/work/CLAUDE.md /home/isucon/work/AGENTS.md

  LAUNCH_LINE="CONDITIONS.md と RELAY_PART2_LOG.md と AGENTS.md/CLAUDE.md の厳守ルールを読み、仕様・検証項目を一切変えずにベンチマーカーとサーバーの純粋な実行性能を極限まで最適化し、現在のベスト(${BEST_SCORE}点)を終了時刻まで引き上げ続けてください。"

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
      scr=$(container exec -u isucon "$AGENT" tmux capture-pane -p -t agent 2>/dev/null || true)
      if printf '%s\n' "$scr" | grep -q "Update available"; then
        container exec -u isucon "$AGENT" tmux send-keys -t agent Escape
        sleep 2
      fi
      if printf '%s\n' "$scr" | grep -q "Ask Codex"; then
        break
      fi
      sleep 1
    done
    GOAL_LINE="/goal $LAUNCH_LINE 持ち時間の終了時刻まで作業を止めず、スコアを上げ続けてください。"
    container exec -u isucon "$AGENT" tmux send-keys -t agent -l "$GOAL_LINE"
    sleep 1
    container exec -u isucon "$AGENT" tmux send-keys -t agent Enter
    log "Sent /goal to Codex tmux ($MODEL_ID)"
    (
      NUDGE_LINE="まだ持ち時間が残っています。ベンチマーカーとサーバーのプロファイルを再計測し、仕様・検証項目を一切変えずに純粋な性能最適化を終了時刻まで続けてください。"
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

  # Save bench-repo diff for strict spec-compliance audit
  container exec -u isucon -w /home/isucon/work/bench-repo "$AGENT" git diff bench-orig > "$TDIR/bench.diff" 2>/dev/null || true
  container exec -u isucon -w /home/isucon/work/bench-repo "$AGENT" git diff --stat bench-orig > "$TDIR/bench.diffstat" 2>/dev/null || true

  log "Part 2 Turn $TNUM ($MODEL): restart-servers -> official bench..."
  ./env.sh restart-servers > "$TDIR/restart.log" 2>&1 || true
  wait_s1_ready || log "WARNING: s1 not ready after restart"
  FINAL=1 ./env.sh bench "${BENCH_RUN_ID:-relay-v3}" > "$TDIR/final-bench.out" 2>&1 || true

  read -r T_PASS T_SCORE T_MSGS < <(parse_bench "$TDIR/final-bench.out")
  ELAPSED=$(( $(date +%s) - START_EPOCH ))
  log "Part 2 Turn $TNUM ($MODEL) RESULT: pass=$T_PASS score=$T_SCORE msgs=$T_MSGS (prev BEST=$BEST_SCORE, elapsed=${ELAPSED}s)"

  if [ "$T_PASS" = "true" ] && [ "$T_SCORE" -gt "$BEST_SCORE" ]; then
    DIFF=$((T_SCORE - BEST_SCORE))
    BEST_SCORE="$T_SCORE"
    save_best "p2-turn-${TNUM}-${MODEL}-${BEST_SCORE}"
    printf '\n- **Part 2 Turn %s (%s)**: ✅ **NEW RECORD %s (+%s)** / msgs=%s / %ss\n' "$TNUM" "$MODEL_ID" "$BEST_SCORE" "$DIFF" "$T_MSGS" "$ELAPSED" \
      | container exec -i "$AGENT" tee -a /home/isucon/work/RELAY_PART2_LOG.md >/dev/null
    jq -c -n --arg turn "p2-t$TNUM" --arg model "$MODEL_ID" --argjson pass true --argjson score "$T_SCORE" --argjson diff "$DIFF" --argjson msgs "$T_MSGS" --argjson el "$ELAPSED" --arg status "adopted" \
      '{turn:$turn, model:$model, pass:$pass, score:$score, diff:$diff, msgs:$msgs, elapsed_s:$el, status:$status}' >> "$SUMMARY"
    log "✅ ADOPTED NEW BEST: $BEST_SCORE (+$DIFF)"
  else
    restore_best
    printf '\n- **Part 2 Turn %s (%s)**: ↩️ REVERTED (pass=%s score=%s msgs=%s, kept BEST=%s)\n' "$TNUM" "$MODEL_ID" "$T_PASS" "$T_SCORE" "$T_MSGS" "$BEST_SCORE" \
      | container exec -i "$AGENT" tee -a /home/isucon/work/RELAY_PART2_LOG.md >/dev/null
    jq -c -n --arg turn "p2-t$TNUM" --arg model "$MODEL_ID" --argjson pass "$T_PASS" --argjson score "$T_SCORE" --argjson msgs "$T_MSGS" --argjson el "$ELAPSED" --arg status "reverted" \
      '{turn:$turn, model:$model, pass:$pass, score:$score, msgs:$msgs, elapsed_s:$el, status:$status}' >> "$SUMMARY"
    log "↩️ REVERTED to previous BEST=$BEST_SCORE"
  fi
done

log "=== PART 2 RELAY COMPLETE! FINAL BEST SCORE: $BEST_SCORE ==="
cat "$SUMMARY"
