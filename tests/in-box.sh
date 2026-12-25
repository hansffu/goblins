# Runs feature tasks in a box, for `just test-in-box`. The checkout, Cargo's output and the test cache are on the
# box's own disk, because file locks do not reach the host. The stage with boxes is left out: a box has no KVM.
set -u
logs=$PWD/target/in-box
rm -rf "$logs"
mkdir -p "$logs"
git config --global --add safe.directory '*'
git clone --quiet "$PWD" ~/src && cd ~/src || exit 1
export CARGO_TARGET_DIR=~/target GOBLINS_TEST_CACHE=~/test-cache
# Docker's storage must be on a disk, and /tmp is in memory. Set inside the dev shell, which would add a folder to it:
# the tests' sockets need short paths.
mkdir ~/tmp
echo "$(git rev-parse HEAD) on Linux $(uname -r)" | tee "$logs/summary"
result=0
# Every stage runs, whatever became of the one before.
for stage in rust packages rust-host python; do
  started=$SECONDS
  nix develop -c env TMPDIR="$HOME/tmp" just test-feature "$@" --stage "$stage" -j 4 > "$logs/$stage.log" 2>&1
  code=$?
  [ $code = 0 ] || result=1
  echo "$stage: exit code $code after $((SECONDS - started)) s" | tee -a "$logs/summary"
done
cp -r ~/test-cache/last-run "$logs/python"
exit $result
