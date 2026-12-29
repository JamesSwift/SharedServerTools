#!/bin/bash
# Non-destructive checks for SharedServerTools mail templates and (if installed) Exim.
set -euo pipefail

ROOT=$(dirname "$(dirname "$(realpath "$0")")")
fail=0

# Joined directory= expansion from an Exim transport (backslash continuations).
exim_directory_value() {
	awk '
		/^[[:space:]]*directory[[:space:]]*=/ {
			v = $0
			sub(/^[[:space:]]*directory[[:space:]]*=[[:space:]]*/, "", v)
			while (v ~ /\\[[:space:]]*$/) {
				sub(/[[:space:]]*\\[[:space:]]*$/, "", v)
				if ((getline n) <= 0) break
				sub(/^[[:space:]]+/, "", n)
				v = v n
			}
			print v
			exit
		}
	' "$1"
}

# True if the string has balanced { } (never negative, ends at 0, at least one {).
exim_expansion_braces_ok() {
	local s="$1"
	local i c bal=0 seen=0
	for ((i = 0; i < ${#s}; i++)); do
		c=${s:i:1}
		if [[ $c == '{' ]]; then
			seen=1
			bal=$((bal + 1))
		elif [[ $c == '}' ]]; then
			bal=$((bal - 1))
			if [[ $bal -lt 0 ]]; then
				return 1
			fi
		fi
	done
	[[ $seen -eq 1 && $bal -eq 0 ]]
}

exim_transport_directory_braces_ok() {
	local exp
	exp=$(exim_directory_value "$1")
	[[ -n "$exp" ]] && exim_expansion_braces_ok "$exp"
}

echo "== bash syntax =="
for f in "$ROOT"/initial-setup.sh "$ROOT"/setup-mail.sh "$ROOT"/add-email-domain.sh \
	"$ROOT"/add-website.sh "$ROOT"/remove-website.sh "$ROOT"/tools/*.sh \
	"$ROOT"/config-templates/sa-learn-spam.sh "$ROOT"/config-templates/sa-learn-ham.sh \
	"$ROOT"/config-templates/sst-sa-learn-junk "$ROOT"/config-templates/sst-expire-junk \
	"$ROOT"/config-templates/sst-sa-bayes-perms; do
	if ! bash -n "$f"; then
		echo "FAIL: bash -n $f"
		fail=1
	else
		echo "OK   $f"
	fi
done

echo
echo "== templates: no leftover 2.3 Dovecot names in 2.4 drop-in =="
dovecot_dropin="$ROOT/config-templates/99-sharedservertools-dovecot.conf"
for bad in mail_location ssl_cert ssl_key ssl_dh; do
	if grep -E "^[[:space:]]*${bad}[[:space:]]*=" "$dovecot_dropin"; then
		echo "FAIL: Dovecot 2.3 setting '$bad' in $dovecot_dropin"
		fail=1
	fi
done
for need in ssl_server_cert_file ssl_server_key_file mail_driver mail_path; do
	if ! grep -q "$need" "$dovecot_dropin"; then
		echo "FAIL: missing $need in Dovecot drop-in"
		fail=1
	fi
done
echo "OK   Dovecot 2.4 drop-in setting names"

echo
echo "== templates: Exim dsearch lookups =="
if grep -E 'virtual/\$domain[^-_]' "$ROOT"/config-templates/350_exim4-config_vdom_aliases \
	|| grep -E 'virtual/\$domain"' "$ROOT"/config-templates/350_exim4-config_vdom_aliases; then
	echo "FAIL: router still uses \$domain in a path"
	fail=1
fi
if ! grep -q 'dsearch' "$ROOT"/config-templates/350_exim4-config_vdom_aliases; then
	echo "FAIL: virtual router missing dsearch"
	fail=1
fi
if ! grep -q 'dsearch' "$ROOT"/config-templates/00_local_macros; then
	echo "FAIL: DKIM macros missing dsearch"
	fail=1
fi
if grep -q 'tls_on_connect_ports = 465 : 587' "$ROOT"/config-templates/00_local_macros; then
	echo "FAIL: port 587 must not be TLS-on-connect"
	fail=1
fi
echo "OK   Exim templates use dsearch / \$domain_data"

echo
echo "== templates: From: restriction on submission, not inbound MX =="
sender_acl="$ROOT/config-templates/check_data_acl"
acl_calls=$(grep -c 'acl_check_sender' "$sender_acl" || true)
if grep -q 'authenticated = \*' "$sender_acl" \
	&& grep -q 'acl_check_sender \${authenticated_id}' "$sender_acl" \
	&& [[ "$acl_calls" -eq 1 ]]; then
	echo "OK   check_data_acl AUTH uses acl_check_sender \${authenticated_id}"
else
	echo "FAIL: AUTH must call acl_check_sender once with \${authenticated_id}"
	fail=1
fi
if grep -q 'relay_from_hosts' "$sender_acl" \
	&& grep -q '!authenticated = \*' "$sender_acl" \
	&& grep -q 'Authentication required to submit mail from this host' "$sender_acl"; then
	echo "OK   unauthenticated localhost SMTP is a hard AUTH-required deny"
else
	echo "FAIL: +relay_from_hosts without AUTH must hard-deny (no empty nested ACL)"
	fail=1
fi
if grep -q 'received_protocol' "$sender_acl" \
	|| grep -q 'sender_ident' "$sender_acl" \
	|| awk '/hosts = \+relay_from_hosts/,/^$/' "$sender_acl" | grep -q 'acl_check_sender'; then
	echo "FAIL: DATA ACL must not use received_protocol or empty nested ACL"
	fail=1
else
	echo "OK   DATA ACL has no local/notsmtp rule and no empty nested ACL"
fi
if grep -q 'acl_not_smtp = acl_check_local_sender' "$ROOT"/config-templates/00_local_macros \
	&& grep -q 'acl_check_local_sender:' "$ROOT"/config-templates/01_acl_check_sender \
	&& grep -q 'acl_check_sender \${sender_ident}' "$ROOT"/config-templates/01_acl_check_sender; then
	echo "OK   local sendmail is hooked via acl_not_smtp / sender_ident"
else
	echo "FAIL: local sendmail must run acl_check_sender with sender_ident"
	fail=1
fi
if grep -q 'dsearch,filter=file,ret=full {/etc/exim4/virtual}' "$ROOT"/config-templates/01_acl_check_sender \
	&& ! grep -E 'virtual/\$\{?domain' "$ROOT"/config-templates/01_acl_check_sender; then
	echo "OK   acl_check_sender still uses tainted-safe dsearch"
else
	echo "FAIL: do not weaken acl_check_sender dsearch"
	fail=1
fi

echo
echo "== templates: SA junk router / transport / tag threshold =="
sa_router="$ROOT/config-templates/550_exim4-config_sa_junk"
sa_transport="$ROOT/config-templates/30_exim4-config_maildir_junk"
if [[ -f "$sa_router" ]] && grep -q 'driver = accept' "$sa_router" \
	&& grep -q 'domains = +local_domains' "$sa_router" \
	&& grep -q 'check_local_user' "$sa_router" \
	&& grep -q 'local_parts = ! root' "$sa_router" \
	&& grep -q 'eqi' "$sa_router" \
	&& grep -q 'X-SA-Status' "$sa_router" \
	&& grep -q 'transport = maildir_junk' "$sa_router"; then
	echo "OK   sa_junk router files X-SA-Status Yes via maildir_junk"
else
	echo "FAIL: 550_exim4-config_sa_junk must accept local users (not root) when X-SA-Status is Yes"
	fail=1
fi
if [[ -f "$sa_transport" ]] && grep -q 'driver = appendfile' "$sa_transport" \
	&& grep -q 'maildir_format' "$sa_transport" \
	&& grep -q 'create_directory' "$sa_transport" \
	&& grep -q 'exists{$home/Maildir/.Junk}' "$sa_transport" \
	&& grep -q 'exists{$home/Maildir/.Spam}' "$sa_transport" \
	&& grep -q 'exists{$home/Maildir/.my spam}' "$sa_transport" \
	&& grep -q 'exists{$home/Maildir/.my junk}' "$sa_transport" \
	&& grep -q 'MAILDIR_HOME_DIRECTORY_MODE' "$sa_transport" \
	&& grep -q 'MAILDIR_HOME_MODE' "$sa_transport" \
	&& grep -q 'mode_fail_narrower = false' "$sa_transport" \
	&& ! grep -qE '^[[:space:]]*directory = \$home/Maildir/\.Junk[[:space:]]*$' "$sa_transport"; then
	echo "OK   maildir_junk uses exists{} Junk/Spam/my spam/my junk, fallback .Junk"
else
	echo "FAIL: maildir_junk must nested-exists existing junk folders, fallback Maildir/.Junk"
	fail=1
fi
# Nested exists{} greps still match a brace-imbalanced leftover; require a
# balanced directory= expansion (not a fixed closer count).
if exim_transport_directory_braces_ok "$sa_transport"; then
	echo "OK   maildir_junk directory expansion braces are balanced"
else
	echo "FAIL: maildir_junk directory= expansion braces are not balanced"
	fail=1
fi
bad_junk=$(mktemp)
cat > "$bad_junk" <<'EOF'
maildir_junk:
  driver = appendfile
  directory = ${if exists{$home/Maildir/.Junk}{$home/Maildir/.Junk}{\
    ${if exists{$home/Maildir/.Spam}{$home/Maildir/.Spam}{\
      ${if exists{$home/Maildir/.my spam}{$home/Maildir/.my spam}{\
        ${if exists{$home/Maildir/.my junk}{$home/Maildir/.my junk}{\
          $home/Maildir/.Junk}}}}}}
  create_directory
  maildir_format
EOF
if grep -q 'exists{$home/Maildir/.Junk}' "$bad_junk" \
	&& grep -q 'exists{$home/Maildir/.Spam}' "$bad_junk" \
	&& grep -q 'exists{$home/Maildir/.my spam}' "$bad_junk" \
	&& grep -q 'exists{$home/Maildir/.my junk}' "$bad_junk" \
	&& ! exim_transport_directory_braces_ok "$bad_junk"; then
	echo "OK   6-brace leftover still matches exists{} greps but fails brace check"
else
	echo "FAIL: 6-brace leftover must fail the directory expansion brace check"
	fail=1
fi
rm -f "$bad_junk"
# Balance, not a fixed closer count: a shorter nested exists must still pass.
if exim_expansion_braces_ok '${if exists{/a}{/a}{${if exists{/b}{/b}{/c}}}}'; then
	echo "OK   brace check accepts a shorter balanced nested exists"
else
	echo "FAIL: directory expansion brace check must not require a fixed closer count"
	fail=1
fi
live_junk=/etc/exim4/conf.d/transport/30_exim4-config_maildir_junk
if [[ -f "$live_junk" ]]; then
	if exim_transport_directory_braces_ok "$live_junk"; then
		echo "OK   installed maildir_junk directory expansion braces are balanced"
	else
		echo "FAIL: installed $live_junk directory= braces are not balanced"
		fail=1
	fi
fi
if grep -q 'spam_score_int}{30}' "$ROOT"/config-templates/check_data_acl \
	&& grep -q 'X-SA-Status: Yes' "$ROOT"/config-templates/check_data_acl \
	&& grep -q 'spam_score_int}{70}' "$ROOT"/config-templates/check_data_acl \
	&& ! grep -q 'spam_score_int}{50}' "$ROOT"/config-templates/check_data_acl \
	&& grep -q 'spam = debian-spamd:true' "$ROOT"/config-templates/check_data_acl; then
	echo "OK   check_data_acl tags at 3.0 and rejects at 7.0"
else
	echo "FAIL: X-SA-Status Yes at 30 (3.0); reject still at 70 (7.0)"
	fail=1
fi
if grep -q '550_exim4-config_sa_junk' "$ROOT"/setup-mail.sh \
	&& grep -q '30_exim4-config_maildir_junk' "$ROOT"/setup-mail.sh \
	&& grep -q 'conf.d/transport' "$ROOT"/setup-mail.sh; then
	echo "OK   setup-mail.sh installs sa_junk router and transport"
else
	echo "FAIL: setup-mail.sh must apply_template the junk router and transport"
	fail=1
fi
if grep -q 'chmod 644 /etc/exim4/check_data_acl' "$ROOT"/setup-mail.sh \
	&& grep -q '/etc/exim4/conf.d/main/00_local_macros' "$ROOT"/setup-mail.sh; then
	echo "OK   setup-mail.sh chmods Exim templates 644 so includes stay readable"
else
	echo "FAIL: setup-mail.sh must chmod 644 check_data_acl after apply_template"
	fail=1
fi
if grep -q '[.]forward' "$ROOT"/README.md; then
	echo "FAIL: README must not require ~/.forward"
	fail=1
elif grep -q 'existing Junk/Spam folder' "$ROOT"/README.md \
	&& grep -q 'Junk is created' "$ROOT"/README.md \
	&& grep -q 'Trash/Bin' "$ROOT"/README.md \
	&& grep -q '30 days' "$ROOT"/README.md; then
	echo "OK   README files tagged spam into existing Junk/Spam (create Junk if none)"
else
	echo "FAIL: README should file tagged spam into the existing Junk/Spam folder"
	fail=1
fi
expire_job="$ROOT/config-templates/sst-expire-junk"
if [[ -f "$expire_job" ]] \
	&& grep -q '/home/\*/Maildir' "$expire_job" \
	&& grep -q 'mailbox "$box"' "$expire_job" \
	&& grep -q 'savedbefore 30d' "$expire_job" \
	&& grep -q 'junk|spam|trash|bin|deleted' "$expire_job" \
	&& grep -q '"deleted items"' "$expire_job" \
	&& grep -q '"my junk"' "$expire_job" \
	&& ! grep -q 'expunge -A' "$expire_job" \
	&& ! grep -qE 'mailbox (INBOX|Archive|Sent|Drafts)' "$expire_job" \
	&& grep -q 'apply_template /etc/cron.daily/sst-expire-junk' "$ROOT"/setup-mail.sh \
	&& grep -q 'rm -f /etc/cron.daily/sharedservertools-expire-junk' "$ROOT"/setup-mail.sh \
	&& ! grep -q 'crontab' "$ROOT"/setup-mail.sh \
	&& [[ ! -f "$ROOT/config-templates/sharedservertools-expire-junk" ]]; then
	echo "OK   setup-mail.sh installs one cron.daily sst-expire-junk (Maildir users, no -A)"
else
	echo "FAIL: sst-expire-junk must iterate /home/*/Maildir, not doveadm -A, and not stack old cron files"
	fail=1
fi

echo
echo "== templates: IMAP Bayes training / Validity BLOCKED =="
if grep -q 'imap_sieve' "$dovecot_dropin" \
	&& grep -q 'mailbox Junk' "$dovecot_dropin" \
	&& grep -q 'sieve_script report-spam' "$dovecot_dropin" \
	&& grep -q 'imapsieve_from Junk' "$dovecot_dropin" \
	&& grep -q 'namespace inbox' "$dovecot_dropin"; then
	echo "OK   Dovecot drop-in has imap_sieve and mailbox Junk sieve_script"
else
	echo "FAIL: Dovecot drop-in must enable imap_sieve and mailbox Junk sieve_script"
	fail=1
fi
sst_cf="$ROOT/config-templates/99_sst.cf"
if [[ -f "$sst_cf" ]] \
	&& grep -q 'score RCVD_IN_VALIDITY_RPBL_BLOCKED 0' "$sst_cf" \
	&& grep -q 'score RCVD_IN_VALIDITY_CERTIFIED_BLOCKED 0' "$sst_cf" \
	&& grep -q 'score RCVD_IN_VALIDITY_SAFE_BLOCKED 0' "$sst_cf" \
	&& grep -q 'bayes_path /var/lib/spamassassin/.spamassassin/bayes' "$sst_cf" \
	&& grep -q 'bayes_file_mode 0660' "$sst_cf" \
	&& ! grep -q 'bayes_auto_learn' "$sst_cf" \
	&& ! grep -q 'required_score' "$sst_cf"; then
	echo "OK   99_sst.cf zeros VALIDITY_*_BLOCKED and sets bayes_path"
else
	echo "FAIL: 99_sst.cf must zero VALIDITY_*_BLOCKED and set bayes_path"
	fail=1
fi
if grep -q 'spam = debian-spamd:true' "$ROOT"/config-templates/check_data_acl \
	&& ! grep -q 'spam = nobody' "$ROOT"/config-templates/check_data_acl \
	&& grep -q -- '--username debian-spamd' "$ROOT"/config-templates/spamd \
	&& grep -q -- '--helper-home-dir' "$ROOT"/config-templates/spamd; then
	echo "OK   spamd and Exim scan as debian-spamd (shared Bayes DB owner)"
else
	echo "FAIL: spamd OPTIONS and Exim spam= must use debian-spamd, not nobody"
	fail=1
fi
perms_helper="$ROOT/config-templates/sst-sa-bayes-perms"
if [[ -f "$perms_helper" ]] \
	&& grep -q 'chown debian-spamd:debian-spamd' "$perms_helper" \
	&& grep -q 'chmod 0660' "$perms_helper" \
	&& grep -q 'chmod 750' "$perms_helper" \
	&& grep -q 'bayes\*' "$perms_helper" \
	&& ! grep -qE 'rm .*bayes' "$perms_helper" \
	&& grep -q 'apply_template /usr/local/sbin/sst-sa-bayes-perms' "$ROOT"/setup-mail.sh \
	&& grep -q '/usr/local/sbin/sst-sa-bayes-perms' "$ROOT"/setup-mail.sh \
	&& grep -q 'sst-sa-bayes-perms' "$ROOT"/config-templates/sa-learn-spam.sh \
	&& grep -q 'sst-sa-bayes-perms' "$ROOT"/config-templates/sa-learn-ham.sh \
	&& grep -q 'sst-sa-bayes-perms' "$ROOT"/config-templates/sst-sa-learn-junk \
	&& grep -q '/usr/local/sbin/sst-sa-bayes-perms' "$ROOT"/config-templates/sst-sa-learn-sudoers; then
	echo "OK   Bayes perms helper restores debian-spamd ownership after sa-learn"
else
	echo "FAIL: setup, learn scripts, cron, and sudoers must restore Bayes DB ownership"
	fail=1
fi
if [[ -f "$ROOT/config-templates/report-spam.sieve" ]] \
	&& [[ -f "$ROOT/config-templates/sa-learn-spam.sh" ]] \
	&& [[ -f "$ROOT/config-templates/report-ham.sieve" ]] \
	&& [[ -f "$ROOT/config-templates/sa-learn-ham.sh" ]] \
	&& grep -q 'pipe :copy "sa-learn-spam.sh"' "$ROOT"/config-templates/report-spam.sieve \
	&& grep -q 'Trash' "$ROOT"/config-templates/report-ham.sieve \
	&& grep -q 'pipe :copy "sa-learn-ham.sh"' "$ROOT"/config-templates/report-ham.sieve \
	&& grep -q '^dbpath=/var/lib/spamassassin/.spamassassin$' "$ROOT"/config-templates/sa-learn-spam.sh \
	&& grep -q '^dbpath=/var/lib/spamassassin/.spamassassin$' "$ROOT"/config-templates/sa-learn-ham.sh \
	&& ! grep -q '/var/lib/spamassassin/.spamassassin/bayes' "$ROOT"/config-templates/sa-learn-spam.sh \
	&& ! grep -q '/var/lib/spamassassin/.spamassassin/bayes' "$ROOT"/config-templates/sa-learn-ham.sh \
	&& grep -q -- '--spam' "$ROOT"/config-templates/sa-learn-spam.sh \
	&& ! grep -q '/root/.spamassassin' "$ROOT"/config-templates/sa-learn-spam.sh; then
	echo "OK   report-spam.sieve / sa-learn-spam.sh exist as templates"
else
	echo "FAIL: report-spam.sieve and sa-learn-spam.sh templates missing or incomplete"
	fail=1
fi
learn_job="$ROOT/config-templates/sst-sa-learn-junk"
if [[ -f "$learn_job" ]] \
	&& grep -q '/home/\*/Maildir' "$learn_job" \
	&& grep -q -- '--spam' "$learn_job" \
	&& grep -q '^DBPATH=/var/lib/spamassassin/.spamassassin$' "$learn_job" \
	&& ! grep -q '/var/lib/spamassassin/.spamassassin/bayes' "$learn_job" \
	&& grep -q -- '--dbpath /var/lib/spamassassin/.spamassassin --spam' "$ROOT"/config-templates/sst-sa-learn-sudoers \
	&& grep -q -- '--dbpath /var/lib/spamassassin/.spamassassin --ham' "$ROOT"/config-templates/sst-sa-learn-sudoers \
	&& grep -q 'NOPASSWD' "$ROOT"/config-templates/sst-sa-learn-sudoers \
	&& ! grep -q 'requiretty' "$ROOT"/config-templates/sst-sa-learn-sudoers \
	&& ! grep -q '/var/lib/spamassassin/.spamassassin/bayes' "$ROOT"/config-templates/sst-sa-learn-sudoers \
	&& grep -q 'junk|spam' "$learn_job" \
	&& ! grep -q 'expunge -A' "$learn_job" \
	&& ! grep -qE '^[^#]*doveadm -A' "$learn_job" \
	&& ! grep -q -- '--ham' "$learn_job" \
	&& grep -q 'apply_template /etc/cron.daily/sst-sa-learn-junk' "$ROOT"/setup-mail.sh \
	&& grep -q 'apply_template /etc/spamassassin/99_sst.cf' "$ROOT"/setup-mail.sh \
	&& grep -q 'sievec /etc/dovecot/sieve/report-spam.sieve' "$ROOT"/setup-mail.sh \
	&& grep -q 'apply_template /etc/sudoers.d/sst-sa-learn' "$ROOT"/setup-mail.sh \
	&& [[ -f "$ROOT/config-templates/sst-sa-learn-sudoers" ]] \
	&& grep -q 'sudo -n' "$ROOT"/config-templates/sa-learn-spam.sh \
	&& grep -q 'sudo -n' "$ROOT"/config-templates/sa-learn-ham.sh \
	&& ! grep -qE 'apply_template .*/local\.cf' "$ROOT"/setup-mail.sh; then
	echo "OK   setup-mail.sh installs sst-sa-learn-junk and 99_sst.cf (not local.cf)"
else
	echo "FAIL: setup-mail.sh must install Bayes learn cron and 99_sst.cf without clobbering local.cf"
	fail=1
fi
if grep -q 'trains Bayes' "$ROOT"/README.md \
	&& grep -q '200 spam' "$ROOT"/README.md \
	&& grep -q 'debian-spamd' "$ROOT"/README.md \
	&& grep -q 'sst-sa-bayes-perms' "$ROOT"/README.md; then
	echo "OK   README documents IMAP Bayes training"
else
	echo "FAIL: README Spam Filtering should mention IMAP Bayes training"
	fail=1
fi

echo
echo "== templates: Maildir modes =="
if ! grep -q 'MAILDIR_HOME_DIRECTORY_MODE = 0700' "$ROOT"/config-templates/00_local_macros; then
	echo "FAIL: Maildir directory mode should be 0700"
	fail=1
else
	echo "OK   MAILDIR_HOME_DIRECTORY_MODE = 0700"
fi

echo
echo "== placeholders =="
if grep -R '__[A-Z0-9_]*__' "$ROOT"/config-templates/00_local_macros \
	"$ROOT"/config-templates/99-sharedservertools-dovecot.conf \
	"$ROOT"/config-templates/default | grep -v '__HOSTNAME_\|__PHP_\|__PRIMARY_'; then
	echo "(info) leftover placeholders shown above if any unexpected"
fi

echo
echo "== templates: fail2ban nginx jails watch per-site logs =="
jail_local="$ROOT/config-templates/jail.local"
if grep -A20 '^\[nginx-botsearch\]' "$jail_local" | grep -q '/home/\*/www/\*\.access\.log'; then
	echo "OK   nginx-botsearch logpath includes /home/*/www/*.access.log"
else
	echo "FAIL: nginx-botsearch logpath must include /home/*/www/*.access.log"
	fail=1
fi
if grep -A10 '^\[nginx-forbidden\]' "$jail_local" | grep -q '^enabled = true'; then
	echo "OK   nginx-forbidden is enabled"
else
	echo "FAIL: nginx-forbidden must be enabled"
	fail=1
fi

echo
echo "== site user: www-data group is reversed before userdel =="
if grep -q 'usermod -aG "$username" www-data' "$ROOT"/tools/sst-lib.sh \
	&& grep -q 'sst_nginx_join_owner_group' "$ROOT"/add-website.sh; then
	echo "OK   add-website still adds www-data to the owner group"
else
	echo "FAIL: live sites must still run usermod -aG USER www-data"
	fail=1
fi
if grep -q 'gpasswd -d www-data' "$ROOT"/tools/sst-lib.sh \
	&& grep -q 'userdel -r' "$ROOT"/tools/sst-lib.sh \
	&& grep -q 'sst_delete_site_user' "$ROOT"/remove-website.sh; then
	echo "OK   remove-website deletes users via gpasswd then userdel -r"
else
	echo "FAIL: site/user removal must drop www-data from the group then userdel -r"
	fail=1
fi

# Remaining-site detection (no root needed).
# shellcheck source=/dev/null
. "$ROOT/tools/sst-lib.sh"
site_tmp=$(mktemp -d)
SST_NGINX_AVAILABLE=$site_tmp
printf '%s\n' "#__OWNER__=alice" > "$site_tmp/alice.com"
printf '%s\n' "#__OWNER__=alice2" > "$site_tmp/other.com"
if sst_owner_has_remaining_sites alice && sst_owner_has_remaining_sites alice2 \
	&& ! sst_owner_has_remaining_sites bob; then
	echo "OK   sst_owner_has_remaining_sites matches whole owner names"
else
	echo "FAIL: sst_owner_has_remaining_sites matching"
	fail=1
fi
rm -rf "$site_tmp"

echo
echo "== audit-mail.sh finds sst-lib.sh =="
if bash "$ROOT/tools/audit-mail.sh" >/dev/null; then
	echo "OK   ./tools/audit-mail.sh runs from the repo"
else
	echo "FAIL: ./tools/audit-mail.sh exited non-zero"
	fail=1
fi
audit_copy=$(mktemp -d)
cp "$ROOT/tools/audit-mail.sh" "$audit_copy/audit-mail.sh"
audit_err=$(mktemp)
if bash "$audit_copy/audit-mail.sh" >/dev/null 2>"$audit_err"; then
	echo "FAIL: audit-mail.sh without sst-lib.sh should exit"
	fail=1
elif grep -q 'sst-lib.sh' "$audit_err" && ! grep -q 'sst_init_vars: command not found' "$audit_err"; then
	echo "OK   missing sst-lib.sh is a clear error (not sst_init_vars)"
else
	echo "FAIL: expected a sst-lib.sh error, got:"
	sed 's/^/  /' "$audit_err"
	fail=1
fi
rm -rf "$audit_copy" "$audit_err"

echo
echo "== add-website refreshes the current php-fpm pool on existing sites =="
pool_calls=$(grep -c 'sst_install_php_fpm_pool' "$ROOT"/add-website.sh || true)
if [[ "$pool_calls" -ge 2 ]]; then
	echo "OK   existing-site path rewrites the php-fpm pool"
else
	echo "FAIL: existing-site branch must call sst_install_php_fpm_pool"
	fail=1
fi
if grep -q 'sst_php_fpm_pool_dir' "$ROOT"/tools/sst-lib.sh \
	&& grep -q 'sst_install_php_fpm_pool' "$ROOT"/add-website.sh; then
	echo "OK   pool path comes from sst_php_fpm_pool_dir (installed php-fpm)"
else
	echo "FAIL: php-fpm pool must use sst_php_fpm_pool_dir, not a hardcoded 8.1/7.4 path"
	fail=1
fi
if grep -E 'php[0-9]+\.[0-9]+/fpm/pool' "$ROOT"/add-website.sh "$ROOT"/remove-website.sh; then
	echo "FAIL: website scripts still hardcode a php-fpm pool path"
	fail=1
else
	echo "OK   no hardcoded phpX.Y pool paths in add/remove-website"
fi

echo
echo "== setup-mail: 26.04 Dovecot 2.3 leftovers / 20.04 refuse / internet mode =="
if grep -q '20.04' "$ROOT"/setup-mail.sh && grep -q 'exit 1' "$ROOT"/setup-mail.sh; then
	echo "OK   setup-mail still refuses Ubuntu 20.04"
else
	echo "FAIL: setup-mail.sh must refuse to run on 20.04"
	fail=1
fi
if grep -q 'sst_quarantine_dovecot_23_files' "$ROOT"/setup-mail.sh; then
	echo "OK   setup-mail quarantines Dovecot 2.3 10-*.conf on 2.4"
else
	echo "FAIL: setup-mail.sh must move old Dovecot 2.3 10-*.conf aside"
	fail=1
fi
if grep -q "dc_eximconfig_configtype='internet'" "$ROOT"/config-templates/update-exim4.conf.conf \
	&& grep -q "dc_smarthost=''" "$ROOT"/config-templates/update-exim4.conf.conf; then
	echo "OK   Exim template is internet mode (no smarthost)"
else
	echo "FAIL: Exim must stay internet mode, not smarthost"
	fail=1
fi

dov_tmp=$(mktemp -d)
printf '%s\n' 'mail_location = maildir:~/Maildir' > "$dov_tmp/10-mail.conf"
printf '%s\n' '# distro 2.4 mail' > "$dov_tmp/10-mail.conf.dpkg-dist"
printf '%s\n' 'ssl_cert = </etc/dovecot/private/dovecot.pem' > "$dov_tmp/10-ssl.conf"
printf '%s\n' 'mail_path = ~/Maildir' > "$dov_tmp/10-auth.conf"
SST_DOVECOT_CONF_D=$dov_tmp
sst_quarantine_dovecot_23_files
if [[ -f "$dov_tmp/10-mail.conf" ]] && grep -q 'distro 2.4 mail' "$dov_tmp/10-mail.conf" \
	&& ls "$dov_tmp"/10-mail.conf.sst-pre24-* >/dev/null 2>&1 \
	&& ls "$dov_tmp"/10-ssl.conf.sst-pre24-* >/dev/null 2>&1 \
	&& [[ ! -f "$dov_tmp/10-ssl.conf" ]] \
	&& [[ -f "$dov_tmp/10-auth.conf" ]]; then
	echo "OK   sst_quarantine_dovecot_23_files moves 2.3 files and restores dpkg-dist"
else
	echo "FAIL: Dovecot 2.3 quarantine behaviour"
	ls -la "$dov_tmp"
	fail=1
fi
rm -rf "$dov_tmp"
unset SST_DOVECOT_CONF_D || true

if grep -q 'initial-setup.sh, add-website.sh, and setup-mail.sh' "$ROOT"/README.md; then
	echo "OK   README Upgrading names the scripts to re-run"
else
	echo "FAIL: README Upgrading should say to re-run initial-setup.sh / add-website.sh / setup-mail.sh"
	fail=1
fi

echo
echo "== templates: modern TLS / OpenSSL PQC defaults =="
ssl_params="$ROOT/config-templates/ssl-params.conf"
nginx_conf="$ROOT/config-templates/nginx.conf"
if grep -qE '^[[:space:]]*ssl_ecdh_curve[[:space:]]+' "$ssl_params" \
	|| grep -qE '^[[:space:]]*ssl_dhparam[[:space:]]+' "$ssl_params" \
	|| grep -qE '^[[:space:]]*ssl_prefer_server_ciphers[[:space:]]+' "$ssl_params" \
	|| grep -qE '^[[:space:]]*resolver[[:space:]]+8\.8\.8\.8' "$ssl_params"; then
	echo "FAIL: ssl-params.conf must not hardcode ssl_ecdh_curve, ssl_dhparam, ssl_prefer_server_ciphers, or Google DNS resolver"
	fail=1
elif grep -q 'ECDHE-ECDSA-AES128-GCM-SHA256' "$ssl_params" \
	&& grep -q 'ssl_session_cache shared:SSL:10m;' "$ssl_params" \
	&& grep -q 'ssl_session_tickets off;' "$ssl_params" \
	&& grep -q 'acme-challenge' "$ssl_params"; then
	echo "OK   ssl-params.conf delegates curves to OpenSSL and keeps ECDHE AEAD TLS 1.2 ciphers"
else
	echo "FAIL: ssl-params.conf missing modern ECDHE AEAD ssl_ciphers or session/acme directives"
	fail=1
fi

if grep -qE '^[[:space:]]*ssl_prefer_server_ciphers[[:space:]]+off;' "$nginx_conf" \
	&& grep -qE '^[[:space:]]*ssl_protocols[[:space:]]+TLSv1\.2[[:space:]]+TLSv1\.3;' "$nginx_conf"; then
	echo "OK   nginx.conf sets TLSv1.2/TLSv1.3 and ssl_prefer_server_ciphers off"
else
	echo "FAIL: nginx.conf must set ssl_protocols TLSv1.2 TLSv1.3 and ssl_prefer_server_ciphers off"
	fail=1
fi

if grep -q 'dhparam' "$ROOT/initial-setup.sh"; then
	echo "FAIL: initial-setup.sh should no longer generate dhparam.pem"
	fail=1
elif grep -q -- '--key-type ecdsa' "$ROOT/initial-setup.sh" \
	&& [[ "$(grep -c -- '--key-type ecdsa' "$ROOT/add-website.sh")" -ge 2 ]]; then
	echo "OK   initial-setup.sh drops dhparam and certbot calls pass --key-type ecdsa"
else
	echo "FAIL: certbot invocations in initial-setup.sh and add-website.sh must pass --key-type ecdsa"
	fail=1
fi

if grep -qE '^[[:space:]]*tls_require_ciphers[[:space:]]*=' "$ROOT/config-templates/00_local_macros"; then
	echo "FAIL: 00_local_macros should leave tls_require_ciphers unset for OS GnuTLS defaults"
	fail=1
else
	echo "OK   00_local_macros leaves Exim tls_require_ciphers to OS GnuTLS defaults"
fi

# Functional & idempotency check of tools/modernize-tls.sh against a vps1-like fixture.
tls_tmp=$(mktemp -d)
mkdir -p "$tls_tmp/sites-available" "$tls_tmp/backups"
cat > "$tls_tmp/nginx.conf" <<'EOF'
http {
	client_max_body_size 50m;
	ssl_protocols TLSv1.2 TLSv1.3;
	ssl_prefer_server_ciphers on;
}
EOF
cat > "$tls_tmp/ssl-params.conf" <<'EOF'
# from https://cipherli.st/ and
# https://raymii.org/s/tutorials/Strong_SSL_Security_On_nginx.html

ssl_protocols TLSv1.2 TLSv1.3;
ssl_prefer_server_ciphers on;
ssl_ciphers "EECDH+AESGCM:EDH+AESGCM:AES256+EECDH:AES256+EDH";
ssl_ecdh_curve secp384r1;
ssl_session_cache shared:SSL:10m;
ssl_session_tickets off;
resolver 8.8.8.8 8.8.4.4 valid=300s;
resolver_timeout 5s;

add_header X-Frame-Options SAMEORIGIN;
add_header X-Content-Type-Options nosniff;
ssl_dhparam /etc/ssl/certs/dhparam.pem;

location ~ /.well-known/acme-challenge/ {
    allow all;
}
EOF
if SST_ALLOW_NONROOT=1 SST_SKIP_VALIDATE=1 \
	SST_NGINX_CONF="$tls_tmp/nginx.conf" \
	SST_NGINX_SSL_PARAMS="$tls_tmp/ssl-params.conf" \
	SST_NGINX_AVAILABLE="$tls_tmp/sites-available" \
	SST_BACKUP_ROOT="$tls_tmp/backups" \
	bash "$ROOT/tools/modernize-tls.sh" >/dev/null \
	&& grep -q 'client_max_body_size 50m;' "$tls_tmp/nginx.conf" \
	&& grep -q 'ssl_prefer_server_ciphers off;' "$tls_tmp/nginx.conf" \
	&& grep -q 'add_header X-Frame-Options SAMEORIGIN;' "$tls_tmp/ssl-params.conf" \
	&& grep -q 'ECDHE-ECDSA-AES128-GCM-SHA256' "$tls_tmp/ssl-params.conf" \
	&& ! grep -qE '^[[:space:]]*(ssl_ecdh_curve|ssl_dhparam|ssl_prefer_server_ciphers|ssl_protocols|resolver)' "$tls_tmp/ssl-params.conf"; then
	out2=$(SST_ALLOW_NONROOT=1 SST_SKIP_VALIDATE=1 \
		SST_NGINX_CONF="$tls_tmp/nginx.conf" \
		SST_NGINX_SSL_PARAMS="$tls_tmp/ssl-params.conf" \
		SST_NGINX_AVAILABLE="$tls_tmp/sites-available" \
		SST_BACKUP_ROOT="$tls_tmp/backups" \
		bash "$ROOT/tools/modernize-tls.sh")
	if echo "$out2" | grep -q 'Nothing to change'; then
		echo "OK   tools/modernize-tls.sh preserves customisations and is idempotent"
	else
		echo "FAIL: tools/modernize-tls.sh second run was not a no-op"
		fail=1
	fi
else
	echo "FAIL: tools/modernize-tls.sh did not modernise fixture cleanly"
	fail=1
fi
rm -rf "$tls_tmp"

if [[ $EUID -eq 0 ]] && getent passwd www-data >/dev/null && command -v userdel >/dev/null; then
	live_u=ssttmpusr
	userdel -r "$live_u" >/dev/null 2>&1 || true
	groupdel "$live_u" >/dev/null 2>&1 || true
	adduser --disabled-password --gecos "" "$live_u" >/dev/null
	sst_nginx_join_owner_group "$live_u"
	if id -nG www-data | grep -qw "$live_u"; then
		echo "OK   sst_nginx_join_owner_group adds www-data"
	else
		echo "FAIL: www-data was not added to ${live_u}"
		fail=1
	fi
	SST_NGINX_AVAILABLE=$(mktemp -d)
	sst_delete_site_user "$live_u"
	if getent passwd "$live_u" >/dev/null || getent group "$live_u" >/dev/null; then
		echo "FAIL: user/group ${live_u} left behind after sst_delete_site_user"
		fail=1
	elif id -nG www-data | grep -qw "$live_u"; then
		echo "FAIL: www-data still in leftover ${live_u} group"
		fail=1
	else
		echo "OK   sst_delete_site_user removes user and group"
	fi
	rm -rf "$SST_NGINX_AVAILABLE"

	# Last site gone but the unix user is kept: drop www-data, keep the account.
	adduser --disabled-password --gecos "" "$live_u" >/dev/null
	sst_nginx_join_owner_group "$live_u"
	SST_NGINX_AVAILABLE=$(mktemp -d)
	sst_cleanup_owner_if_no_sites "$live_u"
	if ! getent passwd "$live_u" >/dev/null; then
		echo "FAIL: cleanup without remaining sites must not delete the unix user"
		fail=1
	elif id -nG www-data | grep -qw "$live_u"; then
		echo "FAIL: www-data still in ${live_u} after last site removed"
		fail=1
	else
		echo "OK   last site gone: www-data leaves the group, user kept"
	fi
	rm -rf "$SST_NGINX_AVAILABLE"
	sst_delete_site_user "$live_u"

	# Owner still has another site: leave www-data in the group.
	adduser --disabled-password --gecos "" "$live_u" >/dev/null
	sst_nginx_join_owner_group "$live_u"
	SST_NGINX_AVAILABLE=$(mktemp -d)
	printf '%s\n' "#__OWNER__=${live_u}" > "$SST_NGINX_AVAILABLE/still-live.example"
	sst_cleanup_owner_if_no_sites "$live_u"
	if id -nG www-data | grep -qw "$live_u" && getent passwd "$live_u" >/dev/null; then
		echo "OK   remaining sites keep www-data in the owner group"
	else
		echo "FAIL: www-data was removed while a site still exists"
		fail=1
	fi
	rm -rf "$SST_NGINX_AVAILABLE"
	sst_delete_site_user "$live_u"

	# Leftover group from userdel -r without gpasswd first.
	adduser --disabled-password --gecos "" "$live_u" >/dev/null
	sst_nginx_join_owner_group "$live_u"
	userdel -r "$live_u" >/dev/null 2>&1 || true
	SST_NGINX_AVAILABLE=$(mktemp -d)
	sst_cleanup_owner_if_no_sites "$live_u"
	if getent group "$live_u" >/dev/null; then
		echo "FAIL: leftover group ${live_u} not cleaned"
		fail=1
	else
		echo "OK   leftover group with no sites is removed"
	fi
	rm -rf "$SST_NGINX_AVAILABLE"
	userdel -r "$live_u" >/dev/null 2>&1 || true
	groupdel "$live_u" >/dev/null 2>&1 || true
else
	echo "(not root; skipped live userdel group checks)"
fi
unset SST_NGINX_AVAILABLE || true

if command -v exim4 >/dev/null 2>&1; then
	echo
	echo "== installed Exim =="
	exim4 -bV | head -n 8
	if [[ -f /var/lib/exim4/config.autogenerated ]]; then
		if grep -n 'Tainted' /var/log/exim4/mainlog 2>/dev/null | tail -n 5; then
			true
		fi
		echo "OK   exim4 binary present"
	fi
else
	echo
	echo "(exim4 not installed here; skipped live binary checks)"
fi

if [[ "$fail" -ne 0 ]]; then
	echo
	echo "Some checks failed."
	exit 1
fi
echo
echo "All checks passed."
