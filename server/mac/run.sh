#!/bin/sh
# Обёртка для launchd: подставляет переменные из .env и запускает сервер.
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
set -a
. ./.env
set +a
export GIGAAM_THREADS=6
exec .venv/bin/python server.py