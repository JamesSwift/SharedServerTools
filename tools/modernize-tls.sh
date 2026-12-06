#!/bin/bash
# One-shot modernisation of TLS settings on an existing Ubuntu 26.04
# SharedServerTools host (without overwriting local customisations such as
# client_max_body_size, X-Frame-Options, or fail2ban ignoreip):
#
#   * /etc/nginx/nginx.conf:
#       - Switch ssl_prefer_server_ciphers from on to off (matching Ubuntu
#         26.04 stock nginx.conf and Mozilla Intermediate).
#       - Ensure ssl_protocols is TLSv1.2 TLSv1.3.
#   * /etc/nginx/snippets/ssl-params.conf:
#       - Remove hardcoded ssl_ecdh_curve (so nginx defaults to "auto" and
#         inherits OpenSSL 3.5+'s X25519MLKEM768 hybrid post-quantum group).
#       - Remove ssl_dhparam (no longer needed without DHE cipher suites).
#       - Remove duplicate ssl_prefer_server_ciphers / ssl_protocols and
#         leftover OCSP stapling / Google DNS resolver directives.
#       - Update ssl_ciphers to forward-secret AEAD TLS 1.2 suites (nginx's
#         compiled-in HIGH:!aNULL:!MD5 still allows non-PFS RSA and CBC/SHA-1).
#       - Preserve X-Frame-Options (e.g. SAMEORIGIN), X-Content-Type-Options,
#         HSTS lines, session cache/tickets, and /.well-known/acme-challenge/.
#   * Validate nginx (-t) and Exim4 (update-exim4.conf --check if installed).
#     Does NOT reload nginx — review the diff and reload when ready.
#
# Idempotent. Safe to re-run.
#
# Usage:
#   sudo ./tools/modernize-tls.sh

set -euo pipefail

if [[ "${SST_ALLOW_NONROOT:-0}" != "1" && $EUID -ne 0 ]]; then
	echo "This script must be run as root (sudo $0)." >&2
	exit 1
fi

NGINX_CONF="${SST_NGINX_CONF:-/etc/nginx/nginx.conf}"
NGINX_SNIPPET="${SST_NGINX_SSL_PARAMS:-/etc/nginx/snippets/ssl-params.conf}"
NGINX_SITES_AVAILABLE="${SST_NGINX_AVAILABLE:-/etc/nginx/sites-available}"
BACKUP_ROOT="${SST_BACKUP_ROOT:-/root}"

MODERN_CIPHERS="ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"

TMP_DIR=$(mktemp -d)
cleanup() {
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

nginx_conf_changed=0
snippet_changed=0

# 1. Prepare /etc/nginx/nginx.conf update (preserve all custom directives).
if [[ -f "$NGINX_CONF" ]]; then
	cp -a "$NGINX_CONF" "$TMP_DIR/nginx.conf"
	sed -i -E \
		-e 's#^([[:space:]]*)ssl_prefer_server_ciphers[[:space:]]+on;#\1ssl_prefer_server_ciphers off;#' \
		-e 's#^([[:space:]]*)ssl_protocols[[:space:]]+.*(SSLv3|TLSv1([[:space:]]|;)|TLSv1\.1).*$#\1ssl_protocols TLSv1.2 TLSv1.3;#' \
		"$TMP_DIR/nginx.conf"
	if ! cmp -s "$NGINX_CONF" "$TMP_DIR/nginx.conf"; then
		nginx_conf_changed=1
	fi
fi

# Check whether nginx.conf already sets ssl_protocols TLSv1.2 TLSv1.3;
nginx_conf_has_protocols=0
if [[ -f "$TMP_DIR/nginx.conf" ]] && grep -qE '^[[:space:]]*ssl_protocols[[:space:]]+TLSv1\.2[[:space:]]+TLSv1\.3;' "$TMP_DIR/nginx.conf"; then
	nginx_conf_has_protocols=1
fi

# 2. Prepare /etc/nginx/snippets/ssl-params.conf update (preserve custom headers/locations).
if [[ -f "$NGINX_SNIPPET" ]]; then
	cp -a "$NGINX_SNIPPET" "$TMP_DIR/ssl-params.conf"

	# Strip legacy cipherli.st/raymii comments and obsolete directives.
	sed -i -E \
		-e '/^[[:space:]]*#[[:space:]]*from https:\/\/cipherli\.st\//d' \
		-e '/^[[:space:]]*#[[:space:]]*https:\/\/raymii\.org\/s\/tutorials\/Strong_SSL_Security_On_nginx\.html/d' \
		-e '/^[[:space:]]*ssl_ecdh_curve[[:space:]]+.*;[[:space:]]*$/d' \
		-e '/^[[:space:]]*ssl_dhparam[[:space:]]+.*;[[:space:]]*$/d' \
		-e '/^[[:space:]]*ssl_prefer_server_ciphers[[:space:]]+.*;[[:space:]]*$/d' \
		-e '/^[[:space:]]*ssl_stapling(_verify)?[[:space:]]+on;[[:space:]]*$/d' \
		-e '/^[[:space:]]*resolver[[:space:]]+8\.8\.8\.8[[:space:]]+8\.8\.4\.4[[:space:]]+valid=300s;[[:space:]]*$/d' \
		-e '/^[[:space:]]*resolver_timeout[[:space:]]+5s;[[:space:]]*$/d' \
		"$TMP_DIR/ssl-params.conf"

	if [[ "$nginx_conf_has_protocols" -eq 1 ]]; then
		sed -i -E '/^[[:space:]]*ssl_protocols[[:space:]]+.*;[[:space:]]*$/d' "$TMP_DIR/ssl-params.conf"
	else
		sed -i -E 's|^([[:space:]]*)ssl_protocols[[:space:]]+.*;|\1ssl_protocols TLSv1.2 TLSv1.3;|' "$TMP_DIR/ssl-params.conf"
	fi

	if grep -qE '^[[:space:]]*ssl_ciphers[[:space:]]+' "$TMP_DIR/ssl-params.conf"; then
		sed -i -E "s|^([[:space:]]*)ssl_ciphers[[:space:]]+.*;|\\1ssl_ciphers ${MODERN_CIPHERS};|" "$TMP_DIR/ssl-params.conf"
	else
		awk -v ciphers="ssl_ciphers ${MODERN_CIPHERS};" '
			BEGIN { inserted = 0 }
			!inserted && /^[[:space:]]*ssl_session_cache/ {
				print ciphers
				inserted = 1
			}
			{ print }
			END {
				if (!inserted) print ciphers
			}
		' "$TMP_DIR/ssl-params.conf" > "$TMP_DIR/ssl-params.conf.next"
		mv "$TMP_DIR/ssl-params.conf.next" "$TMP_DIR/ssl-params.conf"
	fi

	# Trim leading blank lines left behind by removed top lines.
	awk 'NF { p = 1 } p' "$TMP_DIR/ssl-params.conf" > "$TMP_DIR/ssl-params.conf.trimmed"
	mv "$TMP_DIR/ssl-params.conf.trimmed" "$TMP_DIR/ssl-params.conf"

	# Prepend a brief header comment once so operators know why ssl_ecdh_curve is omitted.
	if ! grep -q '^# Shared TLS and security defaults' "$TMP_DIR/ssl-params.conf"; then
		{
			echo "# Shared TLS and security defaults for nginx server blocks."
			echo "# ssl_protocols, ssl_prefer_server_ciphers, and ssl_ecdh_curve (auto -> OpenSSL"
			echo "# defaults including X25519MLKEM768) are inherited from nginx.conf / OpenSSL."
			echo
			cat "$TMP_DIR/ssl-params.conf"
		} > "$TMP_DIR/ssl-params.conf.hdr"
		mv "$TMP_DIR/ssl-params.conf.hdr" "$TMP_DIR/ssl-params.conf"
	fi

	if ! cmp -s "$NGINX_SNIPPET" "$TMP_DIR/ssl-params.conf"; then
		snippet_changed=1
	fi
fi

# 3. Apply changes with timestamped backups if anything changed.
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="${BACKUP_ROOT}/modernize-tls-backup-${STAMP}"

if [[ "$nginx_conf_changed" -eq 0 && "$snippet_changed" -eq 0 ]]; then
	echo "Nothing to change — nginx TLS configuration is already modernised."
else
	mkdir -p "$BACKUP_DIR"
	echo "Backing up original files to ${BACKUP_DIR}"
	if [[ "$nginx_conf_changed" -eq 1 ]]; then
		cp -a "$NGINX_CONF" "$BACKUP_DIR/nginx.conf"
		cat "$TMP_DIR/nginx.conf" > "$NGINX_CONF"
		echo "Updated ${NGINX_CONF}"
	fi
	if [[ "$snippet_changed" -eq 1 ]]; then
		cp -a "$NGINX_SNIPPET" "$BACKUP_DIR/ssl-params.conf"
		cat "$TMP_DIR/ssl-params.conf" > "$NGINX_SNIPPET"
		echo "Updated ${NGINX_SNIPPET}"
	fi

	if [[ "${SST_SKIP_VALIDATE:-0}" != "1" ]] && command -v nginx >/dev/null 2>&1; then
		echo
		echo "Validating nginx configuration with nginx -t:"
		if ! nginx -t; then
			echo
			echo "nginx -t FAILED. Restoring original files from ${BACKUP_DIR}." >&2
			if [[ "$nginx_conf_changed" -eq 1 ]]; then
				cp -a "$BACKUP_DIR/nginx.conf" "$NGINX_CONF"
			fi
			if [[ "$snippet_changed" -eq 1 ]]; then
				cp -a "$BACKUP_DIR/ssl-params.conf" "$NGINX_SNIPPET"
			fi
			echo "Original configs restored. No changes applied." >&2
			exit 1
		fi
	fi
fi

# 4. Warn if any per-site nginx config explicitly overrides curves or dhparam.
if [[ -d "$NGINX_SITES_AVAILABLE" ]]; then
	site_overrides=$(grep -rnE '^[[:space:]]*(ssl_ecdh_curve|ssl_dhparam)[[:space:]]+' "$NGINX_SITES_AVAILABLE" 2>/dev/null || true)
	if [[ -n "$site_overrides" ]]; then
		echo
		echo "WARNING: Per-site overrides found in ${NGINX_SITES_AVAILABLE}:"
		echo "$site_overrides"
		echo "Review these files; an explicit ssl_ecdh_curve overrides OpenSSL's X25519MLKEM768 default."
	fi
fi

# 5. Validate Exim4 if installed (leave tls_require_ciphers to OS GnuTLS defaults).
if [[ "${SST_SKIP_VALIDATE:-0}" != "1" ]] && command -v update-exim4.conf >/dev/null 2>&1; then
	echo
	echo "Checking Exim4 configuration with update-exim4.conf --check:"
	update-exim4.conf --check
	exim_ciphers=$(exim4 -bP tls_require_ciphers 2>/dev/null || true)
	if [[ "$exim_ciphers" == "tls_require_ciphers = " || "$exim_ciphers" == "tls_require_ciphers =" ]]; then
		echo "OK   Exim4 uses OS GnuTLS defaults (/etc/gnutls/config: TLS 1.2/1.3)."
		echo "     (Ubuntu 26.04 libgnutls30t64 3.8.12 does not yet expose GROUP-X25519-MLKEM768;"
		echo "     leaving tls_require_ciphers unset inherits future GnuTLS PQC upgrades safely.)"
	else
		echo "INFO Exim4 has custom ${exim_ciphers}"
	fi
fi

# 6. Note unused dhparam.pem if nothing references it anymore.
if [[ "${SST_SKIP_VALIDATE:-0}" != "1" && -f /etc/ssl/certs/dhparam.pem ]]; then
	if ! grep -rnq 'dhparam\.pem' /etc/nginx /etc/dovecot /etc/exim4 2>/dev/null; then
		echo
		echo "Note: /etc/ssl/certs/dhparam.pem is no longer referenced by nginx, dovecot, or exim4."
		echo "      You may remove it if nothing else on this host uses it."
	fi
fi

# 7. Summary and operator verification commands.
if [[ "$nginx_conf_changed" -eq 1 || "$snippet_changed" -eq 1 ]]; then
	echo
	echo "Backups are under ${BACKUP_DIR}. Review diffs before reloading:"
	if [[ "$nginx_conf_changed" -eq 1 ]]; then
		echo "  diff -u ${BACKUP_DIR}/nginx.conf ${NGINX_CONF}"
	fi
	if [[ "$snippet_changed" -eq 1 ]]; then
		echo "  diff -u ${BACKUP_DIR}/ssl-params.conf ${NGINX_SNIPPET}"
	fi
	echo
	echo "When you are happy with the diff, reload nginx:"
	echo "  sudo systemctl reload nginx"
	echo
	echo "Verify post-quantum hybrid key exchange (X25519MLKEM768) afterwards:"
	echo "  echo Q | openssl s_client -connect 127.0.0.1:443 -servername \"\$(hostname -f)\" 2>/dev/null | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Temp Key'"
	echo "  echo Q | openssl s_client -connect 127.0.0.1:993 -servername \"\$(hostname -f)\" 2>/dev/null | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Temp Key'"
	echo
	echo "New Let's Encrypt certs issued by initial-setup.sh / add-website.sh now request"
	echo "ECDSA keys (--key-type ecdsa). Existing RSA certs continue to work normally;"
	echo "to migrate one to ECDSA on renewal, set 'key_type = ecdsa' in its"
	echo "/etc/letsencrypt/renewal/<domain>.conf file (or pass --key-type ecdsa)."
fi
