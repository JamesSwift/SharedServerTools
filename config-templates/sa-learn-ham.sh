#!/bin/sh
# Train the shared Bayes DB as ham. Message body on stdin (imap-sieve pipe).
# Last classification wins (sa-learn reclassifies via bayes_seen; no --forget).
# After learning, restore debian-spamd ownership so scans can still read the DB.
dbpath=/var/lib/spamassassin/.spamassassin
fix_perms=/usr/local/sbin/sst-sa-bayes-perms

learn() {
	/usr/bin/sa-learn --dbpath "$dbpath" --ham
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

/usr/bin/sudo -n /usr/bin/sa-learn --dbpath "$dbpath" --ham
status=$?
/usr/bin/sudo -n "$fix_perms" || true
exit "$status"
