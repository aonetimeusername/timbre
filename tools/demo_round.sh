#!/bin/zsh
# One blind listening round for headphones: several ideas, each against the original, numbers only.
#   tools/demo_round.sh song.mp3 [start=45]   -> demo/headphones-round/  (1.ab.m4a … 6.ab.m4a, README.txt, keys/)
# Each N.ab.m4a plays the same 8 s four times, A B A B: one is the original, the other the idea, same loudness.
# The order is shuffled on every run: which number is which idea, and which letter the original, is only in
# keys/ (look after listening). One of them is a control (A and B identical): hearing a difference there is guessing.
# Rendered at system volume ROUND_VOLUME (default -20 dB), so the auto level has room as in normal listening.
# Add or change ideas in the list below (any --render options).
set -euo pipefail
cd "${0:A:h}/.."
[[ $# -ge 1 ]] || { sed -n 2,7p "$0"; exit 2; }
song=${1:A}; start=${2:-45}; volume=${ROUND_VOLUME:--20}
dir=demo/headphones-round
variants=(
  "Timbre as installed now (headphones preset)|"
  "Tone: sub +3 dB (70 Hz shelf), low mids -2 dB (300 Hz), air +2 dB (10 kHz), nothing else|--mode pure --set sub=3,lowmid=-2,air=2"
  "Width: stereo difference +3.5 dB above 300 Hz, centre untouched|--mode pure --set width=1.6"
  "Two virtual speakers in front at ±30° (Apple renderer, its colour removed), dry|--mode pure --speakers 30"
  "The same speakers with a little small-room reverb (0.15)|--mode pure --speakers 30 --speakers-room 0.15"
  "Control: original against original (identical)|--bypass"
)
python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$dir"
mkdir -p "$dir/keys"
order=(${(f)"$(python3 -c "import random,sys; n=int(sys.argv[1]); p=list(range(1,n+1)); random.shuffle(p); print('\n'.join(map(str,p)))" ${#variants})"})
n=0
for idx in $order; do
  v=${variants[$idx]}
  n=$((n + 1)); what=${v%%|*}; args=${v#*|}
  DEMO_OUT="$dir/$n" DEMO_KEY="$dir/keys/$n.txt" tools/demo.sh "$song" headphones "$start" 30 --volume-db "$volume" \
    --ab-seed $((RANDOM)) --ab-lufs -15 ${=args} | tail -1
  { echo "$n: $what"; echo "options: ${args:-(none)}"; cat "$dir/keys/$n.txt"; } > "$dir/keys/$n.tmp" && mv "$dir/keys/$n.tmp" "$dir/keys/$n.txt"
done
cat > "$dir/README.txt" <<TXT
Слепое сравнение для наушников: ${song:t:r}, с ${start} с.

1. Выключи Timbre (иначе звук обработается второй раз), надень наушники, громкость как обычно.
   Пока играет файл, в Пункте управления → Звук → «Пространственное аудио» должно быть «Выкл» или «Not Available».
2. Слушай файлы 1.ab.m4a … $n.ab.m4a. В каждом один и тот же кусок 8 секунд звучит четыре раза: A, B, A, B.
   Одно из двух — оригинал, другое — вариант обработки. Громкость у них одинаковая.
3. Для каждого номера запиши: слышишь разницу или нет; если да — что лучше, A или B, и одним-двумя словами чем
   (голос ближе или дальше, шире, бас, звонче, «как из колонок», «как в голове»).
4. Ответы лежат в keys/, смотреть после. Полные 30 секунд каждого варианта: N.A.m4a и N.B.m4a.
TXT
echo "→ $dir: 1…$n.ab.m4a, README.txt, answers in keys/"
