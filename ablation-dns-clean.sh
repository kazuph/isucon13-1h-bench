#!/usr/bin/env bash
# Opus 5.6 の60分後の形（runs/opus56-seme-1）を復元し、手法を1つずつ外して点を比べる（Mac mini 上、ほかに重い処理が無い時に実行する）。
#   full   : 最終形のまま
#   nodrop : 存在しない名前への大量の DNS 問い合わせにも全部答える（Astra と同じ）
#   gc     : メモリの掃除（GC）の設定を Astra と同じにする（GOGC=300 GOMAXPROCS=2）
#   nohold : 返事をわざと待たせる仕組みを切る
# この版は full と nodrop だけを、有効な回が4回ずつそろうまで交互に測る。Mac mini でほかの処理が動いている間は始めず、
# （残って何もしていないプロセスで止まらないよう、名前ではなく CPU 使用率だけで判断する）
# 計測中にほかの処理が CPU を合計150%以上使った回は valid=0 として数えない（2026-12-22、ikesu のテストと重なって点が半分になったため）
set -uo pipefail
cd "$(dirname "$0")"; export PATH="/opt/homebrew/bin:$PATH" COPYFILE_DISABLE=1
ID=${1:-ablation-opus56-2}; SRC=runs/opus56-seme-1/servers; O=runs/$ID; B=isu13-bench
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
printf 'order\tcond\tpass\tscore\tresolved\tother_cpu_max\tvalid\n' > "$O/result.tsv"
# 仮想マシン以外のプロセスの CPU 使用率の合計（%）
other() { ps -Ao pcpu=,comm= | awk '!/Virtualization|container|kernel_task|WindowServer/ {s+=$1} END {printf "%d\n", s}'; }
quiet() { local q=0; while [ $q -lt 6 ]; do if [ "$(other)" -lt 110 ]; then q=$((q + 1)); else q=0; fi; sleep 5; done; }
n=0; vf=0; vn=0
while [ $vf -lt 4 ] || [ $vn -lt 4 ]; do
  n=$((n + 1)); [ $n -le 24 ] || { echo "24回で打ち切り"; break; }
  if [ $vf -lt $vn ]; then cond=full; elif [ $vn -lt $vf ]; then cond=nodrop; elif [ $((vf % 2)) = 0 ]; then cond=full; else cond=nodrop; fi
  if [ $cond = full ]; then E='cat /root/final.env'; else E='cat /root/final.env; echo ISUPIPE_DNS_DROP=0'; fi
  quiet
  container exec $c bash -c "($E) > /home/isucon/isupipe/app.env; systemctl restart isupipe-go"
  ok=0
  for i in $(seq 1 60); do
    if [ -n "$(container exec $B dig +time=1 +tries=1 @10.99.0.11 pipe.u.isucon.dev +short 2>/dev/null)" ] && [ "$(container exec $B curl -sk -o /dev/null -m 3 -w '%{http_code}' --resolve pipe.u.isucon.dev:443:10.99.0.11 https://pipe.u.isucon.dev/api/tag)" = 200 ]; then ok=$((ok + 1)); [ $ok -ge 3 ] && break; else ok=0; fi
    sleep 1
  done
  [ $ok -ge 3 ] || { echo "$cond: アプリが応答しない"; exit 1; }
  ( while :; do other; sleep 3; done > "$O/$n-other.txt" ) & sp=$!
  FINAL=0 ./env.sh bench "$ID" > "$O/$n-$cond.out" 2>&1
  kill $sp 2>/dev/null; wait $sp 2>/dev/null
  mx=$(sort -n "$O/$n-other.txt" | tail -1); v=1; [ "${mx:-999}" -lt 150 ] || v=0
  tail -n 1 "$O/$n-$cond.out" | jq -r --arg n $n --arg c $cond --arg m "$mx" --arg v $v '[$n,$c,.pass,.score,.resolved_count,$m,$v]|@tsv' >> "$O/result.tsv" || { tail -c 600 "$O/$n-$cond.out"; exit 1; }
  if [ $v = 1 ]; then [ $cond = full ] && vf=$((vf + 1)) || vn=$((vn + 1)); fi
  tail -1 "$O/result.tsv"
done
echo DONE
