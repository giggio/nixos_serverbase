# Try the container again, and decide whether an outage has lasted long enough to be worth waking someone for.
#
# Driven by encrypted-state-retry.timer rather than by Restart= on the unlock unit, because the unlock has to be
# allowed to sit in `failed` between attempts - that failed state IS the report. Anything that keeps restarting it
# keeps it `activating`, and then nothing downstream can tell a dead key server from a slow boot.
#
# Two jobs, and they are separate on purpose: healing is unconditional and immediate, alerting waits.

# Opening the container is not the same as healing the machine, and this is the half that is easy to miss.
#
# When the unlock fails at boot, every guarded unit's job is CANCELLED with result 'dependency' - not queued,
# cancelled. So when the container opens twenty minutes later, the mounts come up and nothing else does: there is no
# pending job left for systemd to satisfy, and `RequiresMountsFor` is a condition on starting, not a trigger to
# start. A machine in that state looks fine to `systemctl --failed`, reports OK from encrypted-state-status - the
# paths really are served from the container - and serves nothing.
#
# The old in-unit retry hid this by accident: while the unlock sat there `activating`, the dependent jobs stayed
# QUEUED, so a late success let them all proceed. Losing that is the price of the unit failing fast, and this is
# what pays it back.
start_guarded_units() {
  local unit started=""
  while IFS="$(printf '\t')" read -r _ units; do
    for unit in $units; do
      [ "$(systemctl show -p LoadState --value "$unit")" = "loaded" ] || continue
      case "$(systemctl show -p ActiveState --value "$unit")" in
      active | activating | reloading) continue ;;
      esac
      # A unit that spent the outage failing may have burned its start limit, and systemd REFUSES to start those:
      # `Start request repeated too quickly`, with the job never attempted. Its own advice is to reset-failed first.
      # Not hypothetical - gmktec1's forgejo runners pin StartLimitIntervalSec=infinity, so their four attempts are
      # four for the lifetime of the boot, and after the 2026-08-20 outage they sat wedged while everything around
      # them healed. Resetting here costs nothing when the unit is not failed, and a unit that fails again for its
      # own reasons is back in `--failed` within seconds.
      systemctl reset-failed "$unit" 2>/dev/null || true
      # --no-block, because this runs from a unit with a timeout and there may be thirty of these with ordering
      # between them. Enqueue the lot and let systemd sequence them exactly as a boot would.
      systemctl start --no-block "$unit" || echo "could not start $unit" >&2
      started="$started $unit"
    done
  done <<EOF
$STATE_SPEC
EOF
  if [ -n "$started" ]; then
    echo "started:${started}"
    restart_dependent_units
  else
    echo "every guarded unit was already running"
  fi
}

# Things that failed their way through the outage and cannot come back by themselves, like gmktec1's forgejo runners
# once their start budget is spent. See resumeRestartUnits. Only after something was actually started, so an
# ordinary tick is silent.
restart_dependent_units() {
  local unit
  for unit in $RESUME_RESTART_UNITS; do
    [ "$(systemctl show -p LoadState --value "$unit")" = "loaded" ] || continue
    echo "restarting $unit now that what it needs is back"
    # Same start-limit problem as above, and worse here: `restart` on a start-limit-hit unit does not restart it,
    # it fails - so without this the list would look serviced and change nothing.
    systemctl reset-failed "$unit" 2>/dev/null || true
    systemctl restart --no-block "$unit" || echo "could not restart $unit" >&2
  done
}

# Somebody is creating, growing, migrating or closing the container right now. Retrying into that is worse than
# doing nothing: the unlock this would start reuses the loop device the other operation is working through. Exit 0
# rather than failing - an operator running encrypted-state-init has not broken anything.
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "an encrypted-state operation is in progress; not retrying this tick."
  exit 0
fi
exec 9>&-

if [ ! -e "$IMAGE" ]; then
  # Not a fault. This is exactly where a machine sits between the first deploy and encrypted-state-init, and
  # retrying it every few minutes would fill the journal with "you have not run the next step yet".
  echo "$IMAGE does not exist yet; nothing to retry. Run encrypted-state-init."
  exit 0
fi

if grep -qF " $MOUNT_POINT " /proc/self/mounts; then
  # An outage stamp with the container already mounted means it came back some other way - an operator ran
  # `systemctl start encrypted.mount`, or the boot-time unlock finally won - and the guarded units are still down
  # for the same reason they would be after a heal here. Without the stamp this is just a healthy machine on a
  # routine tick, and starting anything would mean starting timer-driven backups every five minutes forever.
  if [ -e "$OUTAGE_STAMP" ]; then
    echo "the container is mounted again"
    # The target as well: the units it wants (encrypted-state-resume, the tmpfiles pass) were cancelled with the
    # unlock too, and the branch below starts them only because it opens the container through the target.
    systemctl start --no-block "$TARGET_UNIT" || echo "could not start $TARGET_UNIT" >&2
    start_guarded_units
  fi
  # Clear the stamps so the next outage gets its own grace period and its own notification, rather than inheriting
  # one from an outage that ended weeks ago.
  rm -f "$OUTAGE_STAMP" "$OUTAGE_NOTIFIED"
  exit 0
fi

# First tick of this outage: remember when it started. In /run, so a reboot starts the clock again - a machine that
# has just rebooted into a dead key server deserves its own notification.
if [ ! -e "$OUTAGE_STAMP" ]; then
  date +%s >"$OUTAGE_STAMP"
  echo "the container is not mounted; starting the outage clock"
fi

echo "retrying the unlock"
# Through the target, so the mounts and everything ordered after them come up in the same sequence a boot uses.
# Failure here is expected and is not this unit's failure: the unlock unit records it, in `failed`, where it shows.
systemctl start "$TARGET_UNIT" || true

if grep -qF " $MOUNT_POINT " /proc/self/mounts; then
  echo "the container is open again"
  start_guarded_units
  rm -f "$OUTAGE_STAMP" "$OUTAGE_NOTIFIED"
  exit 0
fi

# Still down. Notify ONCE, and only after the outage has outlived the ordinary causes - a key server on wifi behind
# a router that is still coming up, or a machine that rebooted a minute before the Pi did. Notifying on the first
# failure would page for every power cut; notifying on every retry would page every few minutes for a whole outage.
[ -n "$OUTAGE_NOTIFY_UNITS" ] || exit 0
[ -e "$OUTAGE_NOTIFIED" ] && exit 0

started=$(cat "$OUTAGE_STAMP" 2>/dev/null || echo 0)
down=$(($(date +%s) - started))
[ "$down" -ge "$OUTAGE_NOTIFY_AFTER" ] || exit 0

echo "the container has been unavailable for ${down}s; notifying"
for unit in $OUTAGE_NOTIFY_UNITS; do
  # --no-block: a notifier that cannot reach the network must not hold this unit open until the next tick.
  systemctl start --no-block "$unit" || echo "could not start $unit" >&2
done
touch "$OUTAGE_NOTIFIED"
