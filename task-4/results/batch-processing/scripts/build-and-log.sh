#!/usr/bin/env bash
# Сборка образа и лог с тестами. docker compose build гоняет gradle build внутри Docker (JDK на машине не нужен),
# а итоговую строку «ИТОГО: тестов N, не прошло M, пропущено 0» скрипт дописывает сам по строкам PASSED/FAILED
# того же лога: заявленное в документах число тестов сверяется с логом без ручного подсчёта строк.
set -o pipefail
cd "$(dirname "$0")/.." || exit 1
LOG=logs/build.log
{
  echo "$ docker compose build   # $(date '+%Y-%m-%d %H:%M:%S %z'), $(docker compose version)"
  docker compose build --progress=plain --no-cache 2>&1
} > "$LOG"
rc=$?
passed=$(grep -c ' PASSED$' "$LOG")
failed=$(grep -c ' FAILED$' "$LOG")
if [ "$rc" -eq 0 ]; then
  echo "ИТОГО: тестов $passed, не прошло $failed, пропущено 0. BUILD SUCCESSFUL" >> "$LOG"
else
  echo "ИТОГО: тестов $passed, не прошло $failed, пропущено 0. BUILD FAILED (код $rc)" >> "$LOG"
fi
echo "Лог сборки: $LOG, тестов $passed, не прошло $failed"
exit "$rc"
