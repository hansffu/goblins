"""Append a version commit to the tested master tip. GitHub Actions serializes master runs."""
import fnmatch
import json
from pathlib import Path
import re
import subprocess
import sys
import tomllib


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def latest_tag():
    tags = output("git", "tag", "--sort=-version:refname").splitlines()
    return next((tag for tag in tags if re.fullmatch(r"v\d+\.\d+\.\d+", tag)), None)


def docs_only(ref):
    # Include unreleased code even when the last push changed only docs.
    if ref == "refs/heads/master":
        before = latest_tag()
        if not before:
            return False
    else:
        before = output("git", "merge-base", "origin/master", "HEAD")
    patterns = tomllib.loads(Path("tests/features.toml").read_text())["routing"]["docs"]
    paths = subprocess.check_output(
        ["git", "diff", "--no-renames", "--name-only", "-z", before, "HEAD"]
    ).split(b"\0")[:-1]
    return bool(paths) and all(any(fnmatch.fnmatchcase(path.decode(), pattern)
                                   for pattern in patterns) for path in paths)


def minor(sha):
    trailers = output("git", "log", "-1", "--format=%(trailers:key=Release,valueonly)", sha)
    if "minor" in trailers.splitlines():
        return True
    pulls = json.loads(output("gh", "api", "--paginate", "--slurp",
                              f"repos/{{owner}}/{{repo}}/commits/{sha}/pulls"))
    return any(pr["merged_at"] and pr["base"]["ref"] == "master"
               and pr["merge_commit_sha"] == sha
               and any(label["name"] == "release:minor" for label in pr["labels"])
               for page in pulls for pr in page)


def publish():
    sha = output("git", "rev-parse", "HEAD")
    latest = latest_tag()
    if latest:
        # Reruns check out the original push, the parent of the release commit.
        if (output("git", "rev-parse", latest + "^{commit}") == sha
                or output("git", "log", "-1", "--format=%P %s", latest) == f"{sha} Release {latest}"):
            # A successful rerun is a no-op. A tag without a release needs repair.
            output("gh", "release", "view", latest)
            print(f"{latest} already released")
            return
        subprocess.run(["git", "merge-base", "--is-ancestor", latest, sha], check=True)
    if output("git", "ls-remote", "--exit-code", "origin", "refs/heads/master").split()[0] != sha:
        print("Superseded by a newer master push")
        return
    if latest:
        major, series, patch = map(int, latest[1:].split("."))
        if major:
            raise SystemExit("Review the version policy before releasing beyond 0.x")
        tag = f"v0.{series + 1}.0" if minor(sha) else f"v0.{series}.{patch + 1}"
    else:
        tag = "v0.1.0"
    version = Path("packages/daemon/VERSION")
    version.write_text(tag[1:] + "\n")
    subprocess.run(["git", "commit", "-m", f"Release {tag}", "--", version], check=True)
    # If master moves during publication, neither ref may advance.
    subprocess.run(["git", "push", "--atomic", f"--force-with-lease=refs/heads/master:{sha}",
                    "origin", "HEAD:refs/heads/master", f"HEAD:refs/tags/{tag}"], check=True)
    args = ["gh", "release", "create", tag, "--verify-tag", "--generate-notes"]
    if latest:
        args.extend(["--notes-start-tag", latest])
    subprocess.run(args, check=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["publish"]:
        publish()
    elif len(sys.argv) == 3 and sys.argv[1] == "docs":
        print(f"docs={str(docs_only(sys.argv[2])).lower()}")
    else:
        raise SystemExit("Expected publish or docs REF")
