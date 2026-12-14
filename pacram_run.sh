#!/usr/bin/env bash
# PaCRAM: 仅复现 Ramulator 2.0 缓解机制仿真（使用仓库自带特性数据）
# 用法:  tmux new -s pacram   然后   bash pacram_run.sh
set -Eeuo pipefail

# ======================= 可调参数 =======================
REPO_URL="${REPO_URL:-https://github.com/CMU-SAFARI/PaCRAM.git}"
WORKDIR="${WORKDIR:-$PWD/PaCRAM}"
NCORES=$(nproc)
MAX_JOBS="${MAX_JOBS:-$(( NCORES > 4 ? NCORES - 2 : 1 ))}"   # 24 核 -> 22
BUILD_JOBS="${BUILD_JOBS:-8}"                                  # 编译并行度(防编译OOM)
TOTAL_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
RESERVE_KB="${RESERVE_KB:-$(( TOTAL_KB/10 > 4194304 ? TOTAL_KB/10 : 4194304 ))}" # 保留 max(10%,4GB)
EMERG_KB="${EMERG_KB:-$(( RESERVE_KB/2 ))}"                    # 低于此值暂停任务
DEFAULT_JOB_KB="${DEFAULT_JOB_KB:-2097152}"                    # 初始每任务内存估计 2GB
TIME_BUDGET_MIN="${TIME_BUDGET_MIN:-170}"
AUTO_RETRY="${AUTO_RETRY:-1}"                                  # 检查失败后自动重跑次数
# 可选：缩小实验范围以满足时间预算(Python 列表字面量)，例如：
#   NRH_OVERRIDE="[1024, 256, 64]"   MITIGATION_OVERRIDE='["PARA", "RFM"]'
NRH_OVERRIDE="${NRH_OVERRIDE:-}"
MITIGATION_OVERRIDE="${MITIGATION_OVERRIDE:-}"
# ========================================================

LOGDIR="$PWD/pacram_logs"; mkdir -p "$LOGDIR"; LOG="$LOGDIR/main.log"
log(){ printf '[%(%F %T)T] %s\n' -1 "$*" | tee -a "$LOG"; }
T_START=$(date +%s)

# ---------- 0. 环境检查 ----------
command -v git >/dev/null && command -v python3 >/dev/null || { echo "需要 git 和 python3"; exit 1; }
GXX_MAJOR=$(g++ -dumpversion 2>/dev/null | cut -d. -f1 || echo 0)
(( GXX_MAJOR >= 10 )) || log "警告: g++ 版本 $GXX_MAJOR < 10，可能无法编译 C++20"
log "核数=$NCORES 并发=$MAX_JOBS 内存=$((TOTAL_KB/1024))MB 保留=$((RESERVE_KB/1024))MB"

# ---------- 1. 获取代码 ----------
[[ -d "$WORKDIR/.git" ]] || git clone "$REPO_URL" "$WORKDIR"
cd "$WORKDIR"
LS_DIR="$WORKDIR/.localslurm"; mkdir -p "$LS_DIR"/{bin,run,pend,scripts}
touch "$LS_DIR/done.log" "$LS_DIR/submitted.log" "$LS_DIR/stopped"
[[ -f "$LS_DIR/mem_est_kb" ]] || echo "$DEFAULT_JOB_KB" > "$LS_DIR/mem_est_kb"
export LOCALSLURM_DIR="$LS_DIR" LOCALSLURM_MAX_JOBS="$MAX_JOBS" LOCALSLURM_RESERVE_KB="$RESERVE_KB"

# ---------- 2. 生成本地 Slurm 替身 ----------
cat > "$LS_DIR/bin/sbatch" <<'EOF'
#!/usr/bin/env bash
set -u
Q="${LOCALSLURM_DIR:?}"; MAXJ="${LOCALSLURM_MAX_JOBS:-22}"; RESERVE_KB="${LOCALSLURM_RESERVE_KB:-4194304}"
wrap=""; out=""; err=""; name="sbatch"; chdir=""; parsable=0; REST=()
NOVAL=" --parsable --exclusive --requeue --no-requeue --hold --wait --overcommit --oversubscribe --contiguous --test-only --quiet --verbose --no-kill "
parse_opts(){ REST=(); while [[ $# -gt 0 ]]; do a="$1"; case "$a" in
  --wrap=*) wrap="${a#*=}";; --wrap) wrap="${2-}"; shift;;
  -o|--output) out="${2-}"; shift;; --output=*) out="${a#*=}";;
  -e|--error) err="${2-}"; shift;; --error=*) err="${a#*=}";;
  -J|--job-name) name="${2-}"; shift;; --job-name=*) name="${a#*=}";;
  -D|--chdir) chdir="${2-}"; shift;; --chdir=*) chdir="${a#*=}";;
  --parsable) parsable=1;;
  --*=*) ;;
  --*) [[ "$NOVAL" == *" $a "* ]] || shift;;
  -H|-Q|-v|-W|-O|-s|-h) ;;
  -[A-Za-z]) shift;;
  -*) ;;
  *) REST=("$@"); return;;
 esac; shift; done; }
parse_opts "$@"
script=""; sargs=()
if [[ -z "$wrap" ]]; then
  if [[ ${#REST[@]} -gt 0 ]]; then script="${REST[0]}"; sargs=("${REST[@]:1}")
  else script="$Q/scripts/stdin_$$.sh"; cat > "$script"; fi
  if [[ -f "$script" ]]; then   # 解析 #SBATCH 指令，命令行优先
    c_out=$out c_err=$err c_name=$name c_chdir=$chdir; out=""; err=""; name="sbatch"; chdir=""
    while IFS= read -r d; do read -ra parts <<< "$d"; parse_opts "${parts[@]}"; done \
      < <(sed -n 's/^#SBATCH[[:space:]]\+//p' "$script")
    [[ -n $c_out ]] && out=$c_out; [[ -n $c_err ]] && err=$c_err
    [[ $c_name != sbatch ]] && name=$c_name; [[ -n $c_chdir ]] && chdir=$c_chdir
  fi
fi
# ---- 准入控制：CPU 槽位 + 内存 ----
exec 9>"$Q/lock"
while :; do
  flock 9; now=$(date +%s); running=0; young=0
  for f in "$Q"/run/*.info; do [[ -e "$f" ]] || continue; read -r _j pid st _n < "$f"
    if kill -0 "$pid" 2>/dev/null; then running=$((running+1)); (( now-st < 60 )) && young=$((young+1)); else rm -f "$f"; fi
  done
  avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo); est=$(cat "$Q/mem_est_kb" 2>/dev/null || echo 2097152)
  need=$(( RESERVE_KB + est*(young+1) ))
  if (( running < MAXJ && avail > need )) && [[ ! -e "$Q/PAUSE" ]]; then break; fi
  flock -u 9; sleep 3
done
jid=$(( $(cat "$Q/counter" 2>/dev/null || echo 1000) + 1 )); echo "$jid" > "$Q/counter"
wd="${chdir:-$PWD}"
if [[ -n "$wrap" ]]; then script="$Q/scripts/$jid.sh"; printf '#!/bin/bash\n%s\n' "$wrap" > "$script"; sargs=(); fi
[[ "$script" != /* ]] && script="$PWD/$script"
[[ -z "$out" ]] && out="slurm-%j.out"; [[ -z "$err" ]] && err="$out"
sub(){ local s="$1"; s="${s//%j/$jid}"; s="${s//%J/$jid}"; s="${s//%A/$jid}"; s="${s//%a/0}"; s="${s//%x/$name}"; s="${s//%u/${USER:-user}}"; echo "$s"; }
out=$(sub "$out"); err=$(sub "$err"); [[ "$out" != /* ]] && out="$wd/$out"; [[ "$err" != /* ]] && err="$wd/$err"
nohup setsid "$Q/bin/_runjob" "$jid" "$wd" "$out" "$err" "$name" "$script" "${sargs[@]}" </dev/null >/dev/null 2>&1 &
echo "$jid $! $(date +%s) $name" > "$Q/run/$jid.info"
echo "$jid $(date +%s) $name" >> "$Q/submitted.log"
flock -u 9
(( parsable )) && echo "$jid" || echo "Submitted batch job $jid"
EOF

cat > "$LS_DIR/bin/_runjob" <<'EOF'
#!/usr/bin/env bash
jid=$1 wd=$2 out=$3 err=$4 name=$5; shift 5; Q="$LOCALSLURM_DIR"
echo 900 > /proc/self/oom_score_adj 2>/dev/null || true     # OOM 时优先杀仿真，而非系统
export SLURM_JOB_ID=$jid SLURM_JOBID=$jid SLURM_JOB_NAME=$name SLURM_CPUS_PER_TASK=1 SLURM_NTASKS=1
export OMP_NUM_THREADS=1 MKL_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
mkdir -p "$(dirname "$out")" "$(dirname "$err")"
cd "$wd" || { echo "$jid 127 0 $name" >> "$Q/done.log"; rm -f "$Q/run/$jid.info"; exit 1; }
sb=$(head -n1 "$1" 2>/dev/null)
if [[ "$sb" == '#!'* && "$sb" != *sh* ]]; then read -ra runner <<< "${sb#\#!}"; else runner=(bash); fi
st=$(date +%s)
IO=(); command -v ionice >/dev/null && IO=(ionice -c2 -n7)
if [[ "$out" == "$err" ]]; then "${IO[@]}" nice -n 5 "${runner[@]}" "$@" >"$out" 2>&1
else "${IO[@]}" nice -n 5 "${runner[@]}" "$@" >"$out" 2>"$err"; fi
rc=$?
echo "$jid $rc $(( $(date +%s)-st )) $name" >> "$Q/done.log"
rm -f "$Q/run/$jid.info"; exit $rc
EOF

cat > "$LS_DIR/bin/squeue" <<'EOF'
#!/usr/bin/env bash
Q="${LOCALSLURM_DIR:?}"; hdr=1; fmt=""
while [[ $# -gt 0 ]]; do case "$1" in -h|--noheader) hdr=0;; -o|--format|-O|--Format) fmt="${2-}"; shift;;
  --format=*|--Format=*) fmt="${1#*=}";; esac; shift; done
(( hdr )) && echo "JOBID PARTITION NAME USER ST TIME NODES NODELIST"
for f in "$Q"/run/*.info "$Q"/pend/*.info; do [[ -e $f ]] || continue; read -r jid pid st nm < "$f"; kill -0 "$pid" 2>/dev/null || continue
  if [[ -n "$fmt" ]]; then l=$(sed -E 's/%\.?[0-9]*([a-zA-Z])/%\1/g' <<< "$fmt")
    l="${l//%i/$jid}"; l="${l//%A/$jid}"; l="${l//%j/$nm}"; l="${l//%T/RUNNING}"; l="${l//%t/R}"; l="${l//%u/${USER:-user}}"; echo "$l"
  else echo "$jid local $nm ${USER:-user} R 0:00 1 localhost"; fi
done
EOF

cat > "$LS_DIR/bin/scancel" <<'EOF'
#!/usr/bin/env bash
Q="${LOCALSLURM_DIR:?}"; ids=(); all=0
for a in "$@"; do case "$a" in -u|--user|--me) all=1;; -*) ;; *) [[ "$a" =~ ^[0-9]+$ ]] && ids+=("$a");; esac; done
for f in "$Q"/run/*.info; do [[ -e $f ]] || continue; read -r jid pid _ _ < "$f"
  if (( all )) || [[ " ${ids[*]} " == *" $jid "* ]]; then kill -CONT -- -"$pid" 2>/dev/null; kill -TERM -- -"$pid" 2>/dev/null; fi
done
EOF
cat > "$LS_DIR/bin/srun" <<'EOF'
#!/usr/bin/env bash
# 本地 srun：阻塞运行，先按 CPU 槽位/内存排队，再执行；排队期间也会被 squeue 统计
Q="${LOCALSLURM_DIR:?}"; MAXJ="${LOCALSLURM_MAX_JOBS:-22}"; RESERVE_KB="${LOCALSLURM_RESERVE_KB:-4194304}"
name=srun
while [[ $# -gt 0 ]]; do case "$1" in
  --job-name=*) name="${1#*=}";; -J) name="${2-}"; shift;;
  --*) ;; -[A-Za-z]) shift;; -*) ;; *) break;;
esac; shift; done
[[ $# -gt 0 ]] || { echo "srun: no command" >&2; exit 1; }
exec 9>"$Q/lock"; flock 9
jid=$(( $(cat "$Q/counter" 2>/dev/null || echo 1000) + 1 )); echo "$jid" > "$Q/counter"
echo "$jid $$ $(date +%s) $name" > "$Q/pend/$jid.info"
echo "$jid $(date +%s) $name" >> "$Q/submitted.log"
flock -u 9
while :; do
  flock 9; now=$(date +%s); running=0; young=0
  for f in "$Q"/run/*.info; do [[ -e "$f" ]] || continue; read -r _j pid st _n < "$f"
    if kill -0 "$pid" 2>/dev/null; then running=$((running+1)); (( now-st < 60 )) && young=$((young+1)); else rm -f "$f"; fi
  done
  avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo); est=$(cat "$Q/mem_est_kb" 2>/dev/null || echo 2097152)
  if (( running < MAXJ && avail > RESERVE_KB + est*(young+1) )) && [[ ! -e "$Q/PAUSE" ]]; then break; fi
  flock -u 9; sleep 3
done
export OMP_NUM_THREADS=1 MKL_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 SLURM_JOB_ID=$jid
IO=(); command -v ionice >/dev/null && IO=(ionice -c2 -n7)
setsid "${IO[@]}" nice -n 5 "$@" 9>&- &
cpid=$!
echo 900 > /proc/$cpid/oom_score_adj 2>/dev/null || true
echo "$jid $cpid $(date +%s) $name" > "$Q/run/$jid.info"; rm -f "$Q/pend/$jid.info"
flock -u 9; exec 9>&-
st=$(date +%s); wait "$cpid"; rc=$?
echo "$jid $rc $(( $(date +%s)-st )) $name" >> "$Q/done.log"
rm -f "$Q/run/$jid.info"; exit $rc
EOF
chmod +x "$LS_DIR"/bin/*

# ---------- 公共函数 ----------
count_running(){ local n=0 f pid; for f in "$LS_DIR"/run/*.info "$LS_DIR"/pend/*.info; do [[ -e $f ]] || continue
  read -r _ pid _ _ < "$f"; kill -0 "$pid" 2>/dev/null && n=$((n+1)); done; echo $n; }

watchdog_tick(){   # 测量内存 + 紧急暂停/恢复
  local avail est maxrss=0 rss f jid pid st nm entries=() n_run=0
  avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
  for f in "$LS_DIR"/run/*.info; do [[ -e $f ]] || continue; read -r jid pid st nm < "$f"
    kill -0 "$pid" 2>/dev/null || continue; entries+=("$st $pid")
    grep -qx "$pid" "$LS_DIR/stopped" || n_run=$((n_run+1))
    rss=$(ps -o rss= -s "$pid" 2>/dev/null | awk '{s+=$1} END{print s+0}'); (( rss > maxrss )) && maxrss=$rss
  done
  est=$(cat "$LS_DIR/mem_est_kb"); (( maxrss*12/10 > est )) && echo $(( maxrss*12/10 )) > "$LS_DIR/mem_est_kb"
  # 清理已结束的暂停记录
  if [[ -s "$LS_DIR/stopped" ]]; then
    while read -r p; do kill -0 "$p" 2>/dev/null && echo "$p"; done < "$LS_DIR/stopped" > "$LS_DIR/stopped.tmp" || true
    mv "$LS_DIR/stopped.tmp" "$LS_DIR/stopped"
  fi
  if (( avail < EMERG_KB && n_run > 1 )); then
    local y; y=$(printf '%s\n' "${entries[@]}" | sort -k1,1nr | while read -r s p; do
      grep -qx "$p" "$LS_DIR/stopped" || { echo "$p"; break; }; done)
    if [[ -n "$y" ]]; then kill -STOP -- -"$y" 2>/dev/null && echo "$y" >> "$LS_DIR/stopped"
      touch "$LS_DIR/PAUSE"; log "内存紧张(可用 $((avail/1024))MB)，暂停任务组 $y"; fi
  elif [[ -s "$LS_DIR/stopped" ]] && (( avail > RESERVE_KB + $(cat "$LS_DIR/mem_est_kb") )); then
    local p; p=$(head -n1 "$LS_DIR/stopped"); kill -CONT -- -"$p" 2>/dev/null; sed -i 1d "$LS_DIR/stopped"
    log "内存恢复，继续任务组 $p"
  fi
  [[ -s "$LS_DIR/stopped" ]] || rm -f "$LS_DIR/PAUSE"
}

kill_all(){ log "收到中断，终止所有本地任务"; pkill -f "run_ramulator_all_slurm.sh|run_tests_|prepare_warmups" 2>/dev/null; pkill -f "$LS_DIR/bin/srun" 2>/dev/null; for f in "$LS_DIR"/run/*.info; do [[ -e $f ]] || continue
  read -r _ pid _ _ < "$f"; kill -CONT -- -"$pid" 2>/dev/null; kill -TERM -- -"$pid" 2>/dev/null; done; exit 130; }
trap kill_all INT TERM

run_phase(){   # $1=阶段名 $2=官方slurm脚本
  local name=$1 script=$2 d0 s0 sp t0 last=0 now r stats
  d0=$(wc -l < "$LS_DIR/done.log"); s0=$(wc -l < "$LS_DIR/submitted.log")
  log "== [$name] 运行 $script（并发上限 $MAX_JOBS）"
  ( PATH="$LS_DIR/bin:$PATH" bash "$script" ) > "$LOGDIR/$name.submit.log" 2>&1 &
  sp=$!; t0=$(date +%s)
  while :; do
    watchdog_tick; r=$(count_running)
    if ! kill -0 "$sp" 2>/dev/null && (( r == 0 )); then break; fi
    now=$(date +%s)
    if (( now - last >= 60 )); then last=$now
      stats=$(tail -n +"$((d0+1))" "$LS_DIR/done.log" | awk '{n++; if($2!=0)f++; s+=$3} END{printf "%d %d %d",n,f+0,(n?s/n:0)}')
      read -r dn fl avg <<< "$stats"
      log "[$name] 已提交=$(( $(wc -l < "$LS_DIR/submitted.log") - s0 )) 运行中=$r 完成=$dn 失败=$fl 平均=${avg}s \
内存可用=$(( $(awk '/MemAvailable/{print $2}' /proc/meminfo)/1024 ))MB 每任务估计=$(( $(cat "$LS_DIR/mem_est_kb")/1024 ))MB 阶段用时=$(( (now-t0)/60 ))min 总用时=$(( (now-T_START)/60 ))min"
      (( (now-T_START)/60 > TIME_BUDGET_MIN )) && log "警告: 已超过时间预算 ${TIME_BUDGET_MIN}min"
    fi
    sleep 5
  done
  wait "$sp" || log "[$name] 提交脚本返回非零，见 $LOGDIR/$name.submit.log"
  (( $(wc -l < "$LS_DIR/submitted.log") > s0 )) || log "警告: [$name] 没有通过 srun/sbatch 提交任何任务，请检查 $LOGDIR/$name.submit.log"
}

needs_retry(){ grep -Eiq '((fail|not[ _-]?found|missing|running)[^0-9]*[1-9])|([1-9][0-9]*[[:space:]]+([a-z]+[[:space:]]+)*(fail|not[ _-]?found|missing|running))' "$1"; }

check_and_retry(){   # $1=阶段名 $2=检查脚本 $3=官方slurm脚本
  local name=$1 checker=$2 script=$3 tries=0
  while :; do
    python3 "$checker" > "$LOGDIR/$name.check.log" 2>&1 || true
    tail -n 20 "$LOGDIR/$name.check.log" | tee -a "$LOG"
    if needs_retry "$LOGDIR/$name.check.log"; then
      if (( tries < AUTO_RETRY )); then tries=$((tries+1)); run_phase "$name-retry$tries" "$script"; continue; fi
      log "警告: [$name] 仍有失败/缺失的任务，请查看 $LOGDIR/$name.check.log"; return 1
    fi
    return 0
  done
}

# ---------- 3. 安装/编译（限制编译并行度） ----------
if [[ ! -f .setup_done ]]; then
  log "== 限制编译并行度为 -j$BUILD_JOBS 并运行 setup_all.sh"
  grep -rlE --include='*.sh' 'make[[:space:]]+-j|--parallel 8' . | grep -v '^./.localslurm' | while read -r f; do
    sed -i -E "s/make([[:space:]]+)-j[[:space:]]*(\\\$\(nproc\)|[0-9]+)?/make\1-j$BUILD_JOBS/g; \
s/--parallel 8([[:space:]]+[0-9]+)?/--parallel 8 $BUILD_JOBS/g" "$f"; done
  MAKEFLAGS="-j$BUILD_JOBS" CMAKE_BUILD_PARALLEL_LEVEL="$BUILD_JOBS" nice -n 5 bash ./setup_all.sh 2>&1 | tee "$LOGDIR/setup.log"
  touch .setup_done
fi

# ---------- 4. 配置调整（git diff 可查看修改） ----------
python3 - "$MAX_JOBS" "$NRH_OVERRIDE" "$MITIGATION_OVERRIDE" <<'PY'
import re, sys, os
n, nrh, mit = sys.argv[1], sys.argv[2], sys.argv[3]
def patch(path, subs):
    if not os.path.exists(path): print("未找到", path); return
    s = open(path).read(); o = s
    for pat, rep in subs: s = re.sub(pat, rep, s, flags=re.M | re.S)
    if s != o: open(path, "w").write(s); print("已修改", path)
patch("Ram_scripts/utils_slurm.py", [(r"^(MAX_SLURM_JOBS\s*=\s*)[^\n]*", rf"\g<1>{n}"),
                                     (r"^(SLURM_RETRY_DELAY\s*=\s*)[^\n]*", r"\g<1>5")])
subs = []
if nrh: subs.append((r"^(NRH_VALUES\s*=\s*)\[.*?\]", lambda m: m.group(1) + nrh))
if mit: subs.append((r"^(MITIGATION_LIST\s*=\s*)\[.*?\]", lambda m: m.group(1) + mit))
if subs: patch("Ram_scripts/utils_runs.py", subs)
PY

# ---------- 5. 预热检查点 ----------
if [[ ! -f .warmup_done ]]; then
  run_phase warmup ./prepare_warmups_slurm.sh
  check_and_retry warmup check_warmup_status.py ./prepare_warmups_slurm.sh && touch .warmup_done
fi

# ---------- 6. 主仿真 ----------
if [[ ! -f .runs_done ]]; then
  run_phase runs ./run_ramulator_all_slurm.sh
  check_and_retry runs check_run_status.py ./run_ramulator_all_slurm.sh && touch .runs_done
fi

# ---------- 7. 解析 + 出图 ----------
log "== 解析结果并出图"
nice -n 5 bash ./parse_ram_results.sh 2>&1 | tee "$LOGDIR/parse.log"
nice -n 5 bash ./plot_ram_figures.sh  2>&1 | tee "$LOGDIR/plot.log"
log "全部完成，总用时 $(( ($(date +%s)-T_START)/60 )) 分钟。日志: $LOGDIR"
