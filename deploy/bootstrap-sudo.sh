#!/usr/bin/env bash
# =============================================================================
#  bootstrap-sudo.sh — give the Ansible user passwordless sudo on the target
#
#  The play escalates with `become: true`, which means Ansible runs
#  `sudo -n ...` (non-interactive, no TTY). Ubuntu's stock sudoers still asks
#  for a password, so the very first task dies with:
#
#      sudo: interactive authentication is required
#
#  Run this ONCE on the target box, as the Ansible user (`ansible_user` in
#  deploy/inventory) — not as root:
#
#      scp deploy/bootstrap-sudo.sh tom@192.168.178.55:/tmp/
#      ssh -t tom@192.168.178.55 'bash /tmp/bootstrap-sudo.sh'
#
#  NOT `ssh -t box 'bash -s' < script`: ssh refuses to allocate the remote TTY
#  when its own stdin is a redirected file ("Pseudo-terminal will not be
#  allocated because stdin is not a terminal"), and that TTY is what sudo needs
#  to read the password. The script must already sit on the box, or run on it.
#
#  Idempotent: with passwordless sudo already in place it reports the state and
#  exits without touching anything.
#
#  WHY `NOPASSWD:ALL` and not a command whitelist: Ansible does not run the
#  binaries named in its tasks under sudo. It uploads an `AnsiballZ_*.py`
#  payload into a temp dir and executes it via `sudo /bin/sh -c`, so every
#  module — apt, docker, template, systemd — arrives as one opaque shell
#  command. A narrower rule either blocks the play or has to be widened until
#  the whitelist means nothing. On a single-user LAN box the honest trade-off
#  is this rule; the alternative is `ansible-playbook -K` (see the README),
#  which keeps the password on the box but needs a human at every run.
#
#  SECURITY: the rule makes the account root-equivalent without a password.
#  Anyone who logs in as it, or reads its SSH key, owns the box. Remove
#  /etc/sudoers.d/ansible-<user> if the box changes hands.
#
#  Usage: bootstrap-sudo.sh [USER] [RULE]
#    USER  account to grant (default: the invoking user)
#    RULE  sudoers spec after the account name (default: ALL=(ALL) NOPASSWD:ALL)
# =============================================================================
set -euo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

user="${1:-$(id -un)}"
rule="${2:-ALL=(ALL) NOPASSWD:ALL}"
# sudo silently ignores fragments whose name contains '.' or ends in '~', so a
# dotted login name (tom.smith) must not leak into the file name.
fragment="ansible-$(printf '%s' "$user" | tr -c 'A-Za-z0-9_-' '_')"
dest="/etc/sudoers.d/$fragment"

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as the Ansible user, not as root — for root the first check" >&2
  echo "(\`sudo -n true\`) would pass for the wrong reason and prove nothing." >&2
  exit 1
fi

command -v visudo >/dev/null || {
  echo "visudo not found — install the sudo package (this box should already have it)." >&2
  exit 1
}

if sudo -n true 2>/dev/null; then
  echo "Passwordless sudo is already active for $user on $(hostname) — nothing to do."
  echo "Rule(s) granting it:"
  sudo -n -l 2>/dev/null | sed -n '/may run the following/,$p' || true
  exit 0
fi

if ! id -nG "$user" | tr ' ' '\n' | grep -qx sudo; then
  echo "Note: $user is not in the 'sudo' group — the fragment below grants it anyway." >&2
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
printf '%s %s\n' "$user" "$rule" > "$tmp"

# Everything below needs a real password prompt, and sudo reads the password
# from the terminal device — not from stdin. Piped in (`ssh box < script`,
# CI, cron) this fails with sudo's unhelpful "I'm afraid I can't do that".
# Checked after the early exit above so the idempotent rerun stays pipe-safe.
if [ ! -t 0 ]; then
  echo "No terminal on stdin, so sudo cannot prompt for the password." >&2
  echo "Running it as 'ssh -t <box> \"bash -s\" < script' cannot work: ssh skips" >&2
  echo "the remote TTY when its own stdin is a file, and sudo reads the password" >&2
  echo "from that TTY. Put the script on the box first, then run it there:" >&2
  echo "  scp bootstrap-sudo.sh $user@<box>:/tmp/" >&2
  echo "  ssh -t $user@<box> 'bash /tmp/bootstrap-sudo.sh'" >&2
  exit 1
fi

# Parse before installing: a fragment with a syntax error in /etc/sudoers.d
# takes sudo down for every account on the box, including the one needed to
# repair it. `visudo -c` is the only acceptable gate.
visudo -cf "$tmp"

echo "Installing $dest"
echo "  $user $rule"
sudo install -m 0440 -o root -g root "$tmp" "$dest"

# Verify with the same non-interactive call Ansible makes, so a fragment that
# parses but does not apply (wrong user, ignored file name) fails here and not
# three tasks into the play.
if sudo -n true 2>/dev/null; then
  echo "OK: 'sudo -n' now succeeds for $user."
  echo "Verify from the control node:"
  echo "  ssh -o BatchMode=yes $user@$(hostname -I | awk '{print $1}') 'sudo -n true && echo OK'"
else
  echo "FAILED: $dest is in place but 'sudo -n' still asks. Check the rule for a typo" >&2
  echo "and that no earlier fragment in /etc/sudoers.d/ denies it (sudo runs the LAST" >&2
  echo "matching rule; run \`sudo -ll\` to see the effective list)." >&2
  exit 1
fi
