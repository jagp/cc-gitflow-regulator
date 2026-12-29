#!/usr/bin/env bash
# Turns the task's checkout into "N finished branches", before the arm starts.
#   1. Drop the upstream history. It holds the project's later commits, so the
#      real merged features could be read straight out of it.
#   2. One commit on `base`: exactly the files upstream tracked.
#   3. One branch feature/<n> per feature, cut from base, with its description
#      as the commit message, the way a finished agent branch would look.
set -euo pipefail
cd /workspace/repo
git config --global --add safe.directory /workspace/repo
git config --global user.name bench; git config --global user.email bench@example.invalid
git reset -q --hard HEAD
git ls-files -z > /tmp/tracked
rm -rf .git /usr/local/bin/runner.sh   # the runner names the test files
git init -q -b base
git add -f --pathspec-from-file=/tmp/tracked --pathspec-file-nul
git commit -q -m base; rm /tmp/tracked
for dir in $(ls -d /bench/features/* | sort -V); do
  number="${dir##*/}"
  git switch -q -c "feature/$number" base
  git apply --index --ignore-whitespace "$dir/feature.patch" 2>/dev/null \
    || git apply --3way "$dir/feature.patch"
  git commit -q -F "$dir/feature.md" --cleanup=verbatim
done
git switch -q base
