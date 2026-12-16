#!/bin/bash

DEBUG=${DEBUG:-"0"}

[ "${DEBUG}" = "1" ] && set -x

export PATH=/usr/sbin:/sbin:${PATH}

DOVECOT_RUN_DIR=${DOVECOT_RUN_DIR:-"/run/dovecot"}
DOVECOT_CERTS_DIR=${DOVECOT_CERTS_DIR:-"/etc/certs"}

# Generic values
USE_VMAIL_USER=${USE_VMAIL_USER:-"1"}
VMAIL_UID=${VMAIL_UID:-"5000"}
ENABLE_IMAP=${ENABLE_IMAP:-"1"}
ENABLE_POP3=${ENABLE_POP3:-"0"}
ENABLE_LMTP=${ENABLE_LMTP:-"0"}
ENABLE_SIEVE=${ENABLE_SIEVE:-"1"}
ENABLE_MANAGESIEVE=${ENABLE_MANAGESIEVE:-"0"}

# TLS
DOVECOT_TLS=${DOVECOT_TLS:-"1"}
DOVECOT_TLS_CA_CRT=${DOVECOT_TLS_CA_CRT:-"${DOVECOT_CERTS_DIR}/dovecot-ca.crt"}
DOVECOT_TLS_CA_KEY=${DOVECOT_TLS_CA_KEY:-"${DOVECOT_CERTS_DIR}/dovecot-ca.key"}
DOVECOT_TLS_CRT=${DOVECOT_TLS_CRT:-"${DOVECOT_CERTS_DIR}/dovecot-tls.crt"}
DOVECOT_TLS_KEY=${DOVECOT_TLS_KEY:-"${DOVECOT_CERTS_DIR}/dovecot-tls.key"}
DOVECOT_TLS_DH_PARAM=${DOVECOT_TLS_DH_PARAM:-"${DOVECOT_CERTS_DIR}/dovecot-dhparam.pem"}

DOVECOT_TLS_ENFORCE=${DOVECOT_TLS_ENFORCE:-"1"}
DOVECOT_TLS_CIPHER_SUITE=${DOVECOT_TLS_CIPHER_SUITE:-"HIGH:-VERS-TLS-ALL:+VERS-TLS1.2:+VERS-TLS1.3:!SSLv3:!SSLv2:!ADH"}

# LDAP
USE_LDAP=${USE_LDAP:-"0"}
LDAP_HOSTS=${LDAP_HOSTS:-"localhost"}
LDAP_BASE_DN=${LDAP_BASE_DN:-"ou=mail,dc=example,dc=org"}
LDAP_BIND_DN=${LDAP_BIND_DN:-"cn=mailAccountReader,ou=Manager,dc=example,dc=org"}
LDAP_BIND_PASSWORD_FILE=${LDAP_BIND_PASSWORD_FILE:-"/etc/dovecot-secrets/LDAP_BIND_PASSWORD"}
LDAP_USE_TLS=${LDAP_USE_TLS:-"1"}
LDAP_TLS_CA_CRT=${LDAP_TLS_CA_CRT:-""}

setup_timezone() {
    if [ -n "$TZ" ]; then
	TZ_FILE="/usr/share/zoneinfo/$TZ"
	if [ -f "$TZ_FILE" ]; then
	    echo "Setting container timezone to: $TZ"
	    ln -snf "$TZ_FILE" /etc/localtime
	else
	    echo "Cannot set timezone \"$TZ\": timezone does not exist."
	fi
    fi
}

# usage: file_env VAR [DEFAULT]
#    ie: file_env 'DOVECOT_ADMIN_PASSWORD' 'example'
# (will allow for "$DOVECOT_ADMIN_PASSWORD_FILE" to fill in the value of
#  "$DOVECOT_ADMIN_PASSWORD" from a file, especially for Docker's secrets feature)
file_env() {
    var="$1"
    fileVar="${var}_FILE"
    def="${2:-}"
    if [ "${!var:-}" ] && [ "${!fileVar:-}" ]; then
        echo >&2 "error: both $var and $fileVar are set (but are exclusive)"
        exit 1
    fi
    val="$def"
    if [ "${!var:-}" ]; then
        val="${!var}"
    elif [ "${!fileVar:-}" ]; then
        val="$(< "${!fileVar}")"
    fi
    export "$var"="$val"
    unset "$fileVar"
}

setup_vmail_user() {

    # setup vmail user. If not needed, setup /var/spool/vmail
    # for local delivery.

    if [ "${USE_VMAIL_USER}" = "1" ]; then

	# Create the vmail user with the requested UID
	if [ -x /usr/sbin/adduser ]; then
            adduser -D -h /var/spool/vmail -g "Virtual Mail User" -u "${VMAIL_UID}" -s /sbin/nologin vmail
	else
            useradd -d /var/spool/vmail -U -c "Virtual Mail User" -u "${VMAIL_UID}" vmail
	fi
	if [ $? -ne 0 ]; then
            echo "ERROR: creating of vmail user failed! Aborting."
            exit 1
	fi

	if [ ! -d /var/spool/vmail ]; then
            mkdir -p /var/spool/vmail
	fi
	# Fix permissions in every case.
	chown vmail:vmail /var/spool/vmail
	chmod 775 /var/spool/vmail

	cat << 'EOT' >> /etc/dovecot/conf.d/10-mail.conf
mail_uid = vmail
mail_gid = vmail
EOT
    else
	if [ ! -d /var/spool/vmail ]; then
            mkdir -p /var/spool/vmail
	fi
	# Fix permissions in every case.
	chmod 1777 /var/spool/vmail
    fi
}

setup_default_config() {

    mkdir -p "${DOVECOT_RUN_DIR}"

    [ -z "$(ls -A /etc/dovecot)" ] || return

    # Dovecot >= 2.4 no longer ships /usr/share/dovecot/example-config: the
    # configuration syntax changed completely (global settings + named
    # filter blocks instead of conf.d/*.conf files full of commented-out
    # defaults), so the full set of snippets needed is generated here
    # instead of being copied from a template and patched with sed.

    mkdir -p /etc/dovecot/conf.d

    cat << 'EOT' > /etc/dovecot/dovecot.conf
dovecot_config_version = 2.4.0
dovecot_storage_version = 2.4.0

!include conf.d/*.conf
EOT

    cat << 'EOT' > /etc/dovecot/conf.d/10-logging.conf
# Errors/warnings/fatals go to stderr, informational messages to stdout.
log_path = /dev/stderr
info_log_path = /dev/stdout
auth_verbose = yes
EOT

    if [ "${DEBUG}" = "1" ]; then
	cat << 'EOT' >> /etc/dovecot/conf.d/10-logging.conf
debug_log_path = /dev/stdout
log_debug = category=auth
mail_debug = yes
EOT
    fi

    cat << 'EOT' > /etc/dovecot/conf.d/10-auth.conf
# Don't allow plaintext authentication unless the connection is secured.
auth_allow_cleartext = no
EOT

    if [ "${USE_LDAP}" != "1" ]; then
	cat << 'EOT' >> /etc/dovecot/conf.d/10-auth.conf

passdb pam {
  service_name = dovecot
}

userdb passwd {
}
EOT
    fi

    # Where to find the mailfolders and which uid/gid to use.
    # mail_uid/mail_gid are appended by setup_vmail_user().
    cat << 'EOT' > /etc/dovecot/conf.d/10-mail.conf
mail_driver = maildir
mail_path = ~/Maildir
mail_home = /var/spool/vmail/%{user | username}
EOT

    local PROTOCOLS=""
    : > /etc/dovecot/conf.d/10-master.conf

    if [ "${ENABLE_IMAP}" = "1" ]; then
	PROTOCOLS="imap ${PROTOCOLS}"
	cat << 'EOT' >> /etc/dovecot/conf.d/10-master.conf
service imap-login {
    inet_listener imap {
        port = 143
    }
    inet_listener imaps {
        port = 993
        ssl = yes
    }

    service_restart_request_count = 1
}

EOT
    fi

    if [ "${ENABLE_POP3}" = "1" ]; then
	PROTOCOLS="pop3 ${PROTOCOLS}"
	cat << 'EOT' >> /etc/dovecot/conf.d/10-master.conf
service pop3-login {
  inet_listener pop3 {
    port = 110
  }
  inet_listener pop3s {
    port = 995
    ssl = yes
  }
}

EOT
    fi

    if [ "${ENABLE_LMTP}" = "1" ]; then
	PROTOCOLS="lmtp ${PROTOCOLS}"
	echo "service lmtp {" >> /etc/dovecot/conf.d/10-master.conf
	[ "${USE_VMAIL_USER}" = "1" ]  && echo "  user = vmail" >> /etc/dovecot/conf.d/10-master.conf
	cat << 'EOT' >> /etc/dovecot/conf.d/10-master.conf
  inet_listener lmtp {
    # address = 192.168.0.24 127.0.0.1 ::1
    port = 24
  }
}
EOT

	if [ "${ENABLE_SIEVE}" = "1" ]; then
	    cat << 'EOT' > /etc/dovecot/conf.d/20-lmtp.conf
protocol lmtp {
  #mail_fsync = optimized
  mail_plugins = sieve
}
EOT
	    cat << 'EOT' > /etc/dovecot/conf.d/90-sieve.conf
sieve_script personal {
  driver = file
  path = ~/sieve
  active_path = ~/.dovecot.sieve
}
EOT

	    if [ "${ENABLE_MANAGESIEVE}" = "1" ]; then
		PROTOCOLS="sieve ${PROTOCOLS}"
		cat << 'EOT' > /etc/dovecot/conf.d/20-managesieve.conf
service managesieve-login {
  inet_listener sieve {
    port = 4190
  }

  # Number of connections to handle before starting a new process. Typically
  # the only useful values are "unlimited" or 1. 1 is more secure, but
  # "unlimited" is faster. <doc/wiki/LoginProcess.txt>
  service_restart_request_count = 1
}
EOT
	    fi
	fi
    fi

    echo "protocols = ${PROTOCOLS}" >> /etc/dovecot/conf.d/10-master.conf
}

setup_ldap() {
    [ "${USE_LDAP}" = "1" ] || return

    echo "Configure LDAP..."

    file_env LDAP_BIND_PASSWORD

    local LDAP_URIS=""
    for host in ${LDAP_HOSTS}; do
	case "$host" in
	    *://*) LDAP_URIS="${LDAP_URIS}${host} " ;;
	    *) LDAP_URIS="${LDAP_URIS}ldap://${host} " ;;
	esac
    done

    cat << EOT > /etc/dovecot/conf.d/10-ldap.conf
ldap_uris = ${LDAP_URIS% }
ldap_version = 3
ldap_base = ${LDAP_BASE_DN}
ldap_scope = subtree
ldap_auth_dn = ${LDAP_BIND_DN}
ldap_auth_dn_password = ${LDAP_BIND_PASSWORD}
EOT

    if [ "${LDAP_USE_TLS}" = "1" ]; then
	echo "ldap_starttls = yes" >> /etc/dovecot/conf.d/10-ldap.conf
	if [ -n "${LDAP_TLS_CA_CRT}" ]; then
	    echo "ssl_client_ca_file = ${LDAP_TLS_CA_CRT}" >> /etc/dovecot/conf.d/10-ldap.conf
	fi
    fi

    cat << EOT >> /etc/dovecot/conf.d/10-ldap.conf

passdb ldap {
  bind = yes
  bind_userdn = uid=%{user},${LDAP_BASE_DN}
  # Unused when bind_userdn is set, but dovecot still requires a non-empty
  # filter to pass its config validation.
  filter = (&(objectClass=posixAccount)(uid=%{user}))
}

userdb ldap {
  filter = (&(objectClass=posixAccount)(|(uid=%{user})(maildrop=%{user})))
  fields {
    uid = %{ldap:uidNumber}
    gid = %{ldap:gidNumber}
  }
}
EOT
# XXX ssl_client_require_valid_cert = yes
}

function setup_tls() {
    [ "${DOVECOT_TLS}" = "1" ] || return

    echo "Add TLS config..."

    mkdir -p "${DOVECOT_CERTS_DIR}"
    if [ ! -e "$DOVECOT_TLS_CRT" ] || [ ! -e "$DOVECOT_TLS_KEY" ]; then
	if ! /common-scripts/ssl-helper "$DOVECOT_TLS_CRT" "$DOVECOT_TLS_KEY" "$DOVECOT_TLS_CA_CRT" "$DOVECOT_TLS_CA_KEY"; then
	    exit 1
	fi
    fi

    # create DHParamFile if not found
    if [ ! -f "${DOVECOT_TLS_DH_PARAM}" ]; then
        openssl genpkey -genparam -algorithm DH \
                -out "${DOVECOT_TLS_DH_PARAM}" \
                -pkeyopt dh_paramgen_prime_len:2048
        chmod 600 "${DOVECOT_TLS_DH_PARAM}"
    fi

    local SSL_MODE="yes"
    [ "${DOVECOT_TLS_ENFORCE}" = "1" ] && SSL_MODE="required"

    cat << EOT > /etc/dovecot/conf.d/10-ssl.conf
ssl = ${SSL_MODE}
ssl_cipher_list = ${DOVECOT_TLS_CIPHER_SUITE}
ssl_server_prefer_ciphers = client
ssl_server_cert_file = ${DOVECOT_TLS_CRT}
ssl_server_key_file = ${DOVECOT_TLS_KEY}
ssl_server_dh_file = ${DOVECOT_TLS_DH_PARAM}
EOT
}

###
### Main function
###

# if command starts with an option, prepend dovecot
if [ "${1:0:1}" = '-' ]; then
        set -- /usr/sbin/dovecot "$@"
fi

# Generic setup
setup_timezone
setup_default_config
setup_vmail_user
setup_ldap
setup_tls
echo "Updating certificate store..."
update-ca-certificates

exec "$@"
