#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/.venv"

if [ ! -d "${VENV_DIR}" ]; then
  echo "Creating Python virtual environment in ${VENV_DIR}..."
  python3 -m venv "${VENV_DIR}"
  "${VENV_DIR}/bin/pip" install --upgrade pip
  "${VENV_DIR}/bin/pip" install -r "${SCRIPT_DIR}/requirements.txt"
fi

echo "Starting SceneExpand Local Worker on http://127.0.0.1:${SCENE_EXPAND_PORT:-48912}..."
exec "${VENV_DIR}/bin/python" "${SCRIPT_DIR}/server.py"
