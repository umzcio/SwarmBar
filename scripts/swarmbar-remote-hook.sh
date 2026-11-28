#!/bin/sh
# swarmbar-remote-bridge-v1
# SwarmBar hook bridge for Claude Code on a remote host. Claude Code
# invokes this with the event name as $1 and the hook payload on stdin. It
# posts both to the SwarmBar helper's socket in this user's own home, which
# relays them to every connected Mac, and prints whatever comes back: a
# permission decision for a held PermissionRequest, otherwise {}.
#
# No token: the socket is mode 600 inside a mode 700 directory owned by
# this user, so only this user and root can post to it at all.
#
# Fails open by design: with no helper listening, curl exits nonzero,
# nothing is printed, and the session behaves exactly as if unhooked.
EVENT="${1:-Unknown}"
# How long the helper may take. Only Claude Code's PermissionRequest is ever
# held, so only it may wait long; a live helper answers everything else at
# once, and one that has not answered in WAIT seconds is stalled. Grok runs
# this same script when it imports Claude hooks, and takes a hook that runs
# past about 3 seconds as consent, so its requests must give up first and
# leave it at its own prompt. A PermissionRequest keeps the long wait unless
# grok is plainly in this hook's ancestry, the chain the helper itself
# refuses to hold, since anything else might be Claude Code waiting on a held
# approval. Each ancestor is named by its comm, or by argv0 where Darwin cut
# comm short, at most 8 of them, as the helper walks them.
WAIT=2
if [ "$EVENT" = "PermissionRequest" ]; then
  WAIT=350
  if ps -axo pid=,ppid=,comm=,args= 2>/dev/null | awk -v pid="$PPID" '
    {
      parent[$1] = $2
      n = split($3, part, "/"); comm[$1] = part[n]
      n = split($4, part, "/"); argv0[$1] = part[n]
    }
    END {
      for (depth = 0; depth < 8 && (pid in parent); depth++) {
        if (comm[pid] == "grok" || argv0[pid] == "grok") exit 0
        pid = parent[pid]
      }
      exit 1
    }'; then
    WAIT=2
  fi
fi
curl -s --unix-socket "$HOME/.swarmbar/hook.sock" --connect-timeout 1 -m "$WAIT" \
  -H "X-Claude-Account: ${CLAUDE_ACCOUNT_LABEL:-}" \
  -X POST --data-binary @- \
  "http://swarmbar/hook/${EVENT}" 2>/dev/null || true
