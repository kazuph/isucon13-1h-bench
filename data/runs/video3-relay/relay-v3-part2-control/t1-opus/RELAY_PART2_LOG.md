# ISUCON13 Part 2: Benchmarker + Server Co-Optimization Baton Relay (relay-v3-part2)

- **Baseline** (Part 1 final server + unmodified official benchmarker): PASS / score=553193
  - Part 1 established that s1 CPU is <30% busy (<0.1ms per API) and **the benchmarker client itself (isu13-bench, 2 vCPU) is now the primary bottleneck**!
  - Goal: Optimize **the benchmarker's pure runtime performance** (and co-optimize server if beneficial) while **STRICTLY preserving 100% of ISUCON13's specification, scenarios, validation checks, error judgments, concurrency/timing rules, TLS verification, and scoring formula**.

## Turn 1 (claude-opus-5-5)
- 実測ベースライン(公式bench, 未改変): 539238
- [bench] `benchmarker.run` の負荷投入ループが `select default` + `TryAcquire` の busy spin で 2vCPU の ~35% を消費していた。セマフォ解放時(と attackParallelis 変更時)に buffered chan で起こす方式へ変更。各セマフォの空きが出た瞬間に同じ順序で同じ TryAcquire を行うので投入数・並列度上限は不変。→ 667836 (手動run)
- [bench] Go1.21 の `crypto/rsa.encrypt`(=署名検証)が毎回 `bigmod.NewModulusFromBig` で R^2 mod N を再計算(CPUの5%)。N からの純関数なので sync.Map でキャッシュする stdlib overlay (`bench-repo/build/overlay/rsa.patch`, deploy-bench.sh が -overlay でビルド、crypto/rsa,x509 のテストを通す)。証明書検証自体は毎回フルに実行。
- [bench] main で GOGC=400 / GOMEMLIMIT=2GiB (env 未指定時のみ)。GC CPU ~20% を削減。
- → **770272 PASS** (公式 bench)
- [bench] isupipe クライアントのレスポンス JSON デコード(CPU の 42%)を `encoding/json` 互換の `github.com/goccy/go-json` v0.10.2 に置換 (デコード先の型・後段の validator 検証・エラー時の判定は不変)。エラーメッセージ種別もベースラインと同一。rsa の stdlib 変更は最終的に `build/overlay/rsa.patch`(47行) として保存し、deploy-bench.sh がビルド時に patch→-overlay する。
- → **883237 PASS** (公式 bench)
- [bench] goccy の stream モードは escape 文字列で memmove が支配的だったため、`isupipe/jsondecode.go` でボディを pool バッファへ一括読込→`gojson.Unmarshal`。**失敗時(読込エラー/タイムアウト/不正JSON)は同じバイト列+同じ読込エラーを元の `encoding/json.NewDecoder` に通して結果を返す**ので、エラー判定・メッセージは原本と完全同一。等価性テスト(全レスポンス型×ランダム値/切詰め/末尾ゴミ/不正UTF-8でstdlibと値・エラー文字列一致)を `build/decode_equivalence_test.go.txt` に保存。
- → **1083454 PASS** (公式 bench)
- 試して効果なし(採用せず): PGO(default.pgo) / GOMAXPROCS=cgroup quota(2) / GOGC=1000(RSSが GOMEMLIMIT の 2GiB に張り付くだけ)。
- 注意: isu13-bench は **arm64**、nproc=3 だが cgroup cpu.max=2CPU で、現状でも ~1.86 core 使用(CPU律速)。libsodium 等の .so はベンチVMに無い(cgo 不可)。同一バイナリでも 813k〜1.08M と環境ノイズが大きいので比較は複数回で。
- 残りの CPU: goccy Unmarshal ~15%, TLS handshake ~12%(x509検証/RSA ExpShort/X25519 generic), validator(dive,required) ~9%, syscall ~10%。
- livecomment の expected:400/201 エラーは原本シナリオ由来(NGワードをグローバルに moderated 扱い→別配信へ投稿)でサーバー側では直せない/直すべきでない。
- ビルド: `/home/isucon/work/deploy-bench.sh` (rsa overlay 付き + crypto/rsa,x509 テスト実行)。
- Turn 1 最終: **1083454 PASS** (再現 1079691)
- 同一ソースで 496892(dial tcp i/o timeout 発生、サーバー負荷は低い)→ 直後の再実行で 1078970。環境ノイズで大きく落ちる回があるので、低い値が出たら必ず再計測すること。
