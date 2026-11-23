# The tools an agent working in a source repository expects on PATH: file and
# text utilities, an archive tool, a pager, Git, an HTTP client, a JSON
# processor and a fast code search. The default allowedPackages.
{ pkgs }:
with pkgs;
[
  coreutils
  findutils
  diffutils
  gnugrep
  gnused
  gawk
  gnutar
  gzip
  less
  which
  curl
  git
  jq
  ripgrep
  fd
]
