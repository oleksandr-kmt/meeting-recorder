#!/bin/bash
# Збірка + самоперевірка. Результат пишеться в build-check.log у корені проєкту
# (його читає AI-асистент, щоб не копіювати вивід вручну).
cd "$(dirname "$0")/.." || exit 1
LOG=build-check.log
{
  echo "=== $(date '+%Y-%m-%d %H:%M:%S')  git: $(git rev-parse --abbrev-ref HEAD 2>/dev/null) $(git rev-parse --short HEAD 2>/dev/null)"
  echo "=== swift build -c release"
  swift build -c release 2>&1 | grep -E "error|warning:|Compiling|Build complete|Build failed" | grep -v "^\[" 
  BUILD=${PIPESTATUS[0]}
  echo "=== build exit: $BUILD"
  if [ "$BUILD" = "0" ]; then
    echo "=== self-test"
    .build/release/MeetingRecorder --self-test 5 2>&1 | tail -25
    echo "=== self-test exit: ${PIPESTATUS[0]}"
  fi
} > "$LOG" 2>&1
tail -3 "$LOG"
echo "Готово — результат у $LOG"
