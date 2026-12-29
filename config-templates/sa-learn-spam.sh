#!/bin/sh
# Train the shared Bayes DB as spam. Message body on stdin (imap-sieve pipe).
# --dbpath is the directory that contains bayes_toks (not the bayes_path prefix).
# Run as root: debian-spamd cannot read user Maildirs, and the IMAP user cannot
# write the shared DB. After learning, restore debian-spamd ownership so scans
# can still read the DB if sa-learn recreated the files as root.
dbpath=/var/lib/spamassassin/.spamassassin
fix_perms=/usr/local/sbin/sst-sa-bayes-perms

learn() {
	/usr/bin/sa-learn --dbpath "$dbpath" --spam
}

fix() {
	[ -x "$fix_perms" ] || return 0
	"$fix_perms" || true
}

if [ "$(id -u)" -eq 0 ]; then
	learn
	status=$?
	fix
	exit "$status"
fi

/usr/bin/sudo -n /usr/bin/sa-learn --dbpath "$dbpath" --spam
status=$?
/usr/bin/sudo -n "$fix_perms" || true
exit "$status"
