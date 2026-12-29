#!/usr/bin/env bash
# The free comparison: plain git. Merge in number order, skip what conflicts.
cd /workspace/repo && git switch -q -c landing base
for branch in $(git for-each-ref --format='%(refname:short)' refs/heads/feature | sort -V); do
  git merge -q --no-ff --no-edit "$branch" >/dev/null 2>&1 || git merge --abort
done
git diff --binary --full-index base landing > /out/landed.patch
