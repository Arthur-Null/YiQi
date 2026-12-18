# Installer's script directory may not be traversable from the GUI session.
session_user() {
  user=$(/usr/bin/stat -f%Su /dev/console)
  uid=$(/usr/bin/id -u "$user") || return 1
  [[ "$uid" -ne 0 ]] && /bin/launchctl print "gui/$uid" >/dev/null 2>&1
}
as_user() {
  /bin/launchctl asuser "$uid" /usr/bin/sudo -H -u "$user" -- "$@"
}
run_tis() {
  helper_dir=$(/usr/bin/mktemp -d /private/var/tmp/yiqi-tis.XXXXXXXX)
  trap '/bin/rm -f "$helper_dir/TISHelper"; /bin/rmdir "$helper_dir"' EXIT
  /usr/bin/install -o root -g wheel -m 755 "$scripts/TISHelper" "$helper_dir/TISHelper"
  /bin/chmod 755 "$helper_dir"
  as_user "$helper_dir/TISHelper" "$@"
}
