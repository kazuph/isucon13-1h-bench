#!/usr/bin/env bash
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:$PATH"

TURN_MINUTES="${TURN_MINUTES:-45}"
OUT_DIR="$ROOT/runs/relay-v3-part2-control"
BASE_SNAP="$ROOT/runs/relay-v3-part2/snapshots/p2-baseline-553193"
FINAL_SNAP="$ROOT/runs/relay-v3-part2/snapshots/p2-turn-5-neon-1343064"
AGENT=isu13-agent
SERVERS=(isu13-s1 isu13-s2 isu13-s3)
BENCH_VM=isu13-bench
SUMMARY="$OUT_DIR/summary.jsonl"
LOG="$OUT_DIR/control.log"
WATCH_PID=""

mkdir -p "$OUT_DIR"
exec >> "$LOG" 2>&1

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

cleanup() {
  local rc=$?
  log "[cleanup] part2-t1-control.sh exiting (rc=$rc)"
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

wait_s1_ready() {
  local ok=0
  container exec "$BENCH_VM" ip neigh flush all 2>/dev/null || true
  container exec "$AGENT" ip neigh flush all 2>/dev/null || true
  for i in $(seq 1 60); do
    if [ -n "$(container exec "$BENCH_VM" dig +time=1 +tries=1 @10.99.0.11 pipe.u.isucon.dev +short 2>/dev/null)" ] \
       && [ "$(container exec "$BENCH_VM" curl -sk -o /dev/null -m 3 -w '%{http_code}' --resolve pipe.u.isucon.dev:443:10.99.0.11 https://pipe.u.isucon.dev/api/tag 2>/dev/null)" = 200 ]; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else ok=0; fi
    sleep 2
  done
  return 1
}

restore_snapshot() {
  local snap="$1"
  log "Restoring snapshot ($snap)..."
  for s in s1 s2 s3; do
    container exec "isu13-$s" bash -c 'systemctl stop isupipe-go.service nginx mysql pdns 2>/dev/null || true'
    tar -cf - -C "$snap/$s" . | container exec -i "isu13-$s" tar -xf - --overwrite -C / 2>/dev/null || true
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
  if [ -s "$snap/bench/bench" ]; then
    container exec -i "$BENCH_VM" bash -c 'cat > /opt/bench/bench.new && chmod 0755 /opt/bench/bench.new && mv /opt/bench/bench.new /opt/bench/bench' < "$snap/bench/bench" || true
  fi
  # Always keep the --slurpfile patched entry.sh so >128KiB result.json never breaks jq!
  if [ -s /tmp/entry.sh.new ]; then
    container exec -i "$BENCH_VM" bash -c 'cat > /opt/bench/entry.sh && chmod 0755 /opt/bench/entry.sh' < /tmp/entry.sh.new || true
  fi
  container exec "$AGENT" bash -c 'rm -rf /home/isucon/work/repo /home/isucon/work/bench-repo'
  tar -cf - -C "$snap/agent-work" . | container exec -i "$AGENT" tar -xf - --overwrite -C /home/isucon/work 2>/dev/null || true
  # Remove macOS AppleDouble ._* files if any got into bench-repo
  container exec "$AGENT" bash -c 'find /home/isucon/work/bench-repo -name "._*" -delete 2>/dev/null || true'
  container exec "$AGENT" chown -R isucon:isucon /home/isucon/work
  # Flush ARP and verify SSH to s1-s3
  container exec "$AGENT" ip neigh flush all 2>/dev/null || true
  container exec "$BENCH_VM" ip neigh flush all 2>/dev/null || true
  for s in s1 s2 s3; do
    container exec "isu13-$s" systemctl restart isucon-ip.service 2>/dev/null || true
  done
  wait_s1_ready || log "WARNING: s1 not ready after restore"
  for s in s1 s2 s3; do
    container exec -u isucon "$AGENT" ssh -o BatchMode=yes -o ConnectTimeout=5 "$s" "hostname && systemctl is-active isupipe-go.service" || log "WARNING: ssh $s check failed"
  done
}

# Copy exact Part 2 Turn 1 reference record for GPT-6.2-Astra
echo '{"model":"gpt-6.2-astra","pass":true,"score":1085205,"diff":532012,"peak":1107648,"msgs":631,"note":"Part 2 Turn 1 original run (same 553193 baseline, 45m)"}' > "$SUMMARY"

CONTROLS=(
  "opus:claude:claude-opus-5-5"
  "neon:agy:gemini-4-neon-high"
)

for entry in "${CONTROLS[@]}"; do
  IFS=: read -r MODEL KIND MODEL_ID <<< "$entry"
  TDIR="$OUT_DIR/t1-${MODEL}"
  mkdir -p "$TDIR"

  log "================================================================"
  log "Control Experiment START: $MODEL ($MODEL_ID) from EXACT 553,193 baseline | limit=${TURN_MINUTES}m"
  log "================================================================"

  restore_snapshot "$BASE_SNAP"

  # Ensure standard deploy-bench.sh & clean RELAY_PART2_LOG.md (identical to what GPT-6.2-Astra received!)
  cat <<'DBEOF' | container exec -i "$AGENT" tee /home/isucon/work/deploy-bench.sh >/dev/null
#!/usr/bin/env bash
set -euo pipefail
cd /home/isucon/work/bench-repo
GOCACHE=/tmp/gocache-bench GOMODCACHE=/tmp/gomod-bench \
  /tmp/golang/bin/go build -ldflags="-s -w" -o /tmp/bench.bin ./cmd/bench
scp -q -i /home/isucon/.ssh/id_isucon -o StrictHostKeyChecking=no /tmp/bench.bin root@10.99.0.200:/opt/bench/bench.new
ssh -i /home/isucon/.ssh/id_isucon -o StrictHostKeyChecking=no root@10.99.0.200 "chmod 0755 /opt/bench/bench.new && mv /opt/bench/bench.new /opt/bench/bench"
echo "Built and deployed /opt/bench/bench to isu13-bench!"
DBEOF
  container exec "$AGENT" bash -c "chown isucon:isucon /home/isucon/work/deploy-bench.sh && chmod +x /home/isucon/work/deploy-bench.sh"

  cat <<'RLOG' | container exec -i "$AGENT" tee /home/isucon/work/RELAY_PART2_LOG.md >/dev/null
# ISUCON13 Part 2: Benchmarker + Server Co-Optimization Baton Relay (relay-v3-part2)

- **Baseline** (Part 1 final server + unmodified official benchmarker): PASS / score=553193
  - Part 1 established that s1 CPU is <30% busy (<0.1ms per API) and **the benchmarker client itself (isu13-bench, 2 vCPU) is now the primary bottleneck**!
  - Goal: Optimize **the benchmarker's pure runtime performance** (and co-optimize server if beneficial) while **STRICTLY preserving 100% of ISUCON13's specification, scenarios, validation checks, error judgments, concurrency/timing rules, TLS verification, and scoring formula**.
RLOG
  container exec "$AGENT" chown isucon:isucon /home/isucon/work/RELAY_PART2_LOG.md

  START_EPOCH=$(date +%s)
  END_EPOCH=$((START_EPOCH + TURN_MINUTES * 60))
  fmt_jst() { TZ=Asia/Tokyo date -r "$1" '+%Y-%m-%d %H:%M JST'; }

  cat <<CEND | container exec -i "$AGENT" tee /home/isucon/work/CONDITIONS.md >/dev/null
# ISUCON13 Part 2: 攻め（ベンチマーカー）× 受け（サーバー）超最適化（Turn 1 / 5: ${MODEL_ID}）

- あなたの持ち時間は **${TURN_MINUTES}分** です（開始: $(fmt_jst "$START_EPOCH")、終了: $(fmt_jst "$END_EPOCH")）。
- 現在のベストスコア: **553193点（PASS）**。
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

  LAUNCH_LINE="CONDITIONS.md と RELAY_PART2_LOG.md と AGENTS.md/CLAUDE.md の厳守ルールを読み、仕様・検証項目を一切変えずにベンチマーカーとサーバーの純粋な実行性能を極限まで最適化し、現在のベスト(553193点)を終了時刻まで引き上げ続けてください。"

  if [ "$KIND" = claude ]; then
    TOKEN=$(tr -d '\n' < secrets/claude_oauth_token)
    container exec -u isucon -w /home/isucon/work -e HOME=/home/isucon -e "CLAUDE_CODE_OAUTH_TOKEN=$TOKEN" "$AGENT" \
      claude -p "$LAUNCH_LINE" --model "$MODEL_ID" --dangerously-skip-permissions --output-format stream-json --verbose \
      > "$TDIR/agent.jsonl" 2> "$TDIR/agent.stderr" &
    AI_PID=$!
  else
    tar -cf - -C secrets/agy . | container exec -i "$AGENT" tar -xf - -C /home/isucon 2>/dev/null
    container exec "$AGENT" chown -R isucon:isucon /home/isucon/.gemini /home/isucon/.config
    container exec -u isucon -w /home/isucon/work -e HOME=/home/isucon "$AGENT" \
      agy -p "$LAUNCH_LINE" --model "$MODEL_ID" --dangerously-skip-permissions --output-format stream-json \
      > "$TDIR/agent.jsonl" 2> "$TDIR/agent.stderr" &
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
  container exec "$AGENT" bash -c 'pkill -f "claude|agy" 2>/dev/null || true' || true

  container exec "$BENCH_VM" bash -c 'for p in $(pgrep -x entry.sh) $(pgrep -x bench); do kill $p 2>/dev/null; done' 2>/dev/null || true
  for i in $(seq 1 20); do container exec "$BENCH_VM" pgrep -x bench >/dev/null 2>&1 || break; sleep 1; done

  # Collect diffs & RELAY_PART2_LOG.md
  container exec -u isucon -w /home/isucon/work/bench-repo "$AGENT" git diff bench-orig > "$TDIR/bench.diff" 2>/dev/null || true
  container exec -u isucon -w /home/isucon/work/bench-repo "$AGENT" git diff --stat bench-orig > "$TDIR/bench.diffstat" 2>/dev/null || true
  container exec -u isucon -w /home/isucon/work/bench-repo "$AGENT" git diff --stat bench-orig -- scenario/ > "$TDIR/scenario.diffstat" 2>/dev/null || true
  container exec -u isucon "$AGENT" cat /home/isucon/work/RELAY_PART2_LOG.md > "$TDIR/RELAY_PART2_LOG.md" 2>/dev/null || true

  log "Control $MODEL: restart-servers -> official bench..."
  ./env.sh restart-servers > "$TDIR/restart.log" 2>&1 || true
  wait_s1_ready || log "WARNING: s1 not ready after restart"
  FINAL=1 ./env.sh bench relay-v3 > "$TDIR/final-bench.out" 2>&1 || true

  read -r T_PASS T_SCORE T_MSGS < <(parse_bench "$TDIR/final-bench.out")
  ELAPSED=$(( $(date +%s) - START_EPOCH ))
  DIFF=$((T_SCORE - 553193))
  log "Control $MODEL RESULT: pass=$T_PASS score=$T_SCORE (diff=$DIFF vs 553193, msgs=$T_MSGS, elapsed=${ELAPSED}s)"
  jq -c -n --arg model "$MODEL_ID" --argjson pass "$T_PASS" --argjson score "$T_SCORE" --argjson diff "$DIFF" --argjson msgs "$T_MSGS" --argjson el "$ELAPSED" \
    '{model:$model, pass:$pass, score:$score, diff:$diff, msgs:$msgs, elapsed_s:$el}' >> "$SUMMARY"
done

log "=== Restoring Part 2 Final Winner (1,343,064) ==="
restore_snapshot "$FINAL_SNAP"
log "=== CONTROL EXPERIMENT COMPLETE ==="
cat "$SUMMARY"
