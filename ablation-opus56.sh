#!/usr/bin/env bash
# Opus 5.6 の60分後の形（runs/opus56-seme-1）を復元し、手法を1つずつ外して点を比べる（Mac mini 上、ほかに重い処理が無い時に実行する）。
#   full   : 最終形のまま
#   nodrop : 存在しない名前への大量の DNS 問い合わせにも全部答える（Astra と同じ）
#   gc     : メモリの掃除（GC）の設定を Astra と同じにする（GOGC=300 GOMAXPROCS=2）
#   nohold : 返事をわざと待たせる仕組みを切る
# 各3回、順番を入れ替えて測る。結果は runs/<run-id>/result.tsv
set -uo pipefail
cd "$(dirname "$0")"; export PATH="/opt/homebrew/bin:$PATH" COPYFILE_DISABLE=1
ID=${1:-ablation-opus56-1}; SRC=runs/opus56-seme-1/servers; O=runs/$ID; B=isu13-bench
[ ! -e "$O/result.tsv" ] || { echo "$O がある"; exit 1; }
trap './env.sh down >/dev/null 2>&1' EXIT
./env.sh up "$ID" || exit 1
c=isu13-s1
container exec $c bash -c 'systemctl disable --now isupipe-go nginx mysql pdns 2>/dev/null; true'
tar -cf - --uid 0 --gid 0 -C "$SRC/s1" home/isucon/isupipe home/isucon/env.sh etc/systemd/system/isupipe-go.service etc/sysctl.conf etc/sysctl.d | container exec -i $c tar -xf - --overwrite -C / || exit 1
container exec $c bash -c 'chown -R isucon:isucon /home/isucon/isupipe /home/isucon/env.sh; systemctl daemon-reload; sysctl --system >/dev/null 2>&1; systemctl enable isupipe-go 2>/dev/null; cp /home/isucon/isupipe/app.env /root/final.env; true'
# s2・s3 は Opus の最終形では使っていないので止める
for s in isu13-s2 isu13-s3; do container exec $s bash -c 'systemctl disable --now isupipe-go nginx mysql pdns 2>/dev/null; true'; done
H='ISUPIPE_HOLD_'
printf 'order\tcond\tpass\tscore\tresolved\tloadavg\n' > "$O/result.tsv"
n=0
for cond in full nodrop gc nohold  nohold gc nodrop full  gc full nohold nodrop; do
  n=$((n + 1))
  case $cond in
    full)   E='cat /root/final.env' ;;
    nodrop) E='cat /root/final.env; echo ISUPIPE_DNS_DROP=0' ;;
    gc)     E='grep -v ^GO /root/final.env; echo GOGC=300; echo GOMAXPROCS=2; echo GOMEMLIMIT=2800MiB' ;;
    nohold) E="grep -v ^$H /root/final.env" ;;
  esac
  container exec $c bash -c "($E) > /home/isucon/isupipe/app.env; systemctl restart isupipe-go"
  ok=0
  for i in $(seq 1 60); do
    if [ -n "$(container exec $B dig +time=1 +tries=1 @10.99.0.11 pipe.u.isucon.dev +short 2>/dev/null)" ] && [ "$(container exec $B curl -sk -o /dev/null -m 3 -w '%{http_code}' --resolve pipe.u.isucon.dev:443:10.99.0.11 https://pipe.u.isucon.dev/api/tag)" = 200 ]; then ok=$((ok + 1)); [ $ok -ge 3 ] && break; else ok=0; fi
    sleep 1
  done
  [ $ok -ge 3 ] || { echo "$cond: アプリが応答しない"; container exec $c journalctl -u isupipe-go -n 20 --no-pager; exit 1; }
  FINAL=0 ./env.sh bench "$ID" > "$O/$n-$cond.out" 2>&1
  tail -n 1 "$O/$n-$cond.out" | jq -r --arg n $n --arg c $cond '[$n,$c,.pass,.score,.resolved_count,(.host_loadavg|tostring)]|@tsv' >> "$O/result.tsv" || { tail -c 600 "$O/$n-$cond.out"; exit 1; }
  tail -1 "$O/result.tsv"
done
echo DONE
