#!/usr/bin/env bash
# Say what is not on main yet, in the workshop and every repository beside it.
#   landed.sh            read the local clones only (no network): each
#                        repository not on main, every branch but main (local,
#                        and remote as of the last fetch), every worktree but
#                        the clone itself, any difference between main and
#                        origin/main, and modified or untracked files
#   landed.sh --remote   fetch and prune first, and name the open pull
#                        requests (needs the network and gh)
# One line per finding, `UNLANDED: <repository>: <what>`; exit 1 if there is
# any, 0 with `LANDED:` if everything is on main and pushed. It changes
# nothing but, with --remote, the remote-tracking refs a fetch updates.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
remote=0
case "$#:${1:-}" in
  0:) ;;
  1:--remote) remote=1 ;;
  *) die "usage: landed.sh [--remote]" ;;
esac
found=0
say() { echo "UNLANDED: $1: $2"; found=1; }
G() { git -c protocol.allow=always "$@"; }
for r in workshop $(all_repos); do
  d=$WS/$r; [ "$r" = workshop ] && d=$WS
  [ -e "$d/.git" ] || continue
  top=$(realdir "$d")
  if [ $remote = 1 ]; then
    # A single-branch clone's default refspec would hide outstanding work.
    G -C "$d" fetch --quiet --prune origin '+refs/heads/*:refs/remotes/origin/*' ||
      say "$r" "cannot fetch origin"
  fi
  cur=$(git -C "$d" symbolic-ref -q --short HEAD || echo "a detached commit")
  [ "$cur" = main ] || say "$r" "is on $cur, not main"
  while read -r b; do
    [ -n "$b" ] && [ "$b" != main ] && say "$r" "branch $b ($(git -C "$d" log -1 --format='%h %s' "$b" | cut -c1-72))"
  done < <(git -C "$d" for-each-ref --format='%(refname:short)' refs/heads)
  while read -r b; do
    case "$b" in "" | origin | origin/HEAD | origin/main) continue ;; esac
    say "$r" "remote branch ${b#origin/}"
  done < <(git -C "$d" for-each-ref --format='%(refname:short)' refs/remotes/origin)
  while read -r w; do
    [ -n "$w" ] && [ "$w" != "$top" ] && say "$r" "worktree $w"
  done < <(git -C "$d" worktree list --porcelain | sed -n 's/^worktree //p')
  if counts=$(git -C "$d" rev-list --left-right --count refs/heads/main...refs/remotes/origin/main 2>/dev/null); then
    read -r ahead behind <<<"$counts"
    [ "$ahead" = 0 ] || say "$r" "main has $ahead commits origin/main lacks"
    [ "$behind" = 0 ] || say "$r" "main is behind origin/main by $behind commit(s)"
  else
    say "$r" "cannot compare main with origin/main"
  fi
  if ! changes=$(git -C "$d" status --porcelain --untracked-files=all); then
    say "$r" "cannot inspect working tree"
  elif [ -n "$changes" ]; then
    say "$r" "$(wc -l <<<"$changes") modified or untracked files"
  fi
  if [ $remote = 1 ]; then
    if ! url=$(git -C "$d" remote get-url origin) ||
       ! prs=$(cd "$d" && gh pr list --repo "$url" --state open --limit 1000 \
          --json number,headRefName,title --jq '.[] | [.number, .headRefName, .title] | @tsv'); then
      say "$r" "cannot list open pull requests"
      continue
    fi
    while IFS=$'\t' read -r num head title; do
      [ -n "$num" ] && say "$r" "open pull request #$num ($head): $title"
    done <<<"$prs"
  fi
done
[ $found = 0 ] || exit 1
echo "LANDED: every repository is on main, pushed, with no other branch or worktree"
