#!/bin/bash
# Makes a small repo with one bug, then lets OpenCode fix it.
set -u

: "${MODEL_URL:?MODEL_URL must be set}"
: "${MODEL_NAME:?MODEL_NAME must be set}"
: "${MODEL_KEY:?MODEL_KEY must be set}"
export MODEL_URL MODEL_NAME MODEL_KEY

APP="${APP:-/work/app}"
rm -rf "$APP"
mkdir -p "$APP" "$HOME" && cd "$APP" || exit 1

cat > calc.py <<'PY'
def add(a, b):
    return a - b
PY

cat > test_calc.py <<'PY'
import unittest
from calc import add
class T(unittest.TestCase):
    def test_add(self): self.assertEqual(add(2, 3), 5)
PY

printf '__pycache__\n' > .gitignore
git config --global user.name demo
git config --global user.email demo@example.invalid
git init -q
git add -A
git commit -qm "Start with a bug"

mkdir -p ~/.config/opencode
cat > ~/.config/opencode/opencode.json <<J
{"autoupdate": false, "share": "disabled", "permission": {"*": "allow"}, "model": "nai/$MODEL_NAME",
 "provider": {"nai": {"npm": "@ai-sdk/openai-compatible", "name": "NAI", "options": {"baseURL": "$MODEL_URL", "apiKey": "{env:MODEL_KEY}"},
 "models": {"$MODEL_NAME": {"name": "$MODEL_NAME", "tool_call": true}}}}}
J

echo "kernel: $(uname -r)  opencode: $(opencode --version)  model: $MODEL_NAME"
S=$(date +%s.%N)
timeout 100 opencode run "The tests fail. Find the bug, fix it, rerun the tests and commit." </dev/null
echo "opencode exit=$?"
python3 -c "import time;print('agent seconds: %.1f' % (time.time()-$S))"

echo "--- independent check"
git log --oneline
git status --short
python3 -m unittest
test_rc=$?
commits=$(git rev-list --count HEAD 2>/dev/null || echo 0)
if [ "$test_rc" -ne 0 ] || [ "$commits" -le 1 ]; then
  echo "FAIL: unittest_exit=$test_rc commits=$commits" >&2
  exit 1
fi
exit 0
