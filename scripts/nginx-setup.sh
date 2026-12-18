#!/usr/bin/env bash
# nginx — static site over HTTPS
#
# Purpose: serve one directory of static files on a single domain, terminated
# with a Let's Encrypt certificate.
#
#   Usage (on the server):
#     sudo bash nginx-setup.sh
#
#   The script prompts for the domain and email. To skip the prompts:
#     sudo DOMAIN=example.com CERT_EMAIL=ops@example.com bash nginx-setup.sh
#
#   Requirements: the domain already resolves to this server, and ports 80/443
#   are open (sudo ufw allow 'Nginx Full').
#
# What it does, in order:
#   1. installs and enables nginx + certbot if missing
#   2. creates the web root, with a placeholder index.html if it is empty
#   3. writes the vhost and disables the stock default site
#   4. validates the config, then reloads nginx
#   5. obtains a Let's Encrypt certificate (--redirect adds HTTP→HTTPS)
#
set -euo pipefail

# ---- configuration ----------------------------------------------------------
# Both values are prompted for when the script runs. Supplying them as
# environment variables skips the prompts, for unattended provisioning:
#
#   sudo DOMAIN=example.com CERT_EMAIL=ops@example.com bash nginx-setup.sh
#
DOMAIN="${DOMAIN:-}"
CERT_EMAIL="${CERT_EMAIL:-}"

# Local service to proxy to (loopback only, never exposed directly).
UPSTREAM="http://127.0.0.1:8080"
# -----------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  echo "error: run with sudo" >&2
  exit 1
fi

if [[ -z "${DOMAIN}" ]]; then
  read -r -p "Domain (e.g. example.com or sub.example.com): " DOMAIN
fi
if [[ -z "${CERT_EMAIL}" ]]; then
  read -r -p "Email for Let's Encrypt: " CERT_EMAIL
fi

if [[ -z "${DOMAIN}" || -z "${CERT_EMAIL}" ]]; then
  echo "error: both a domain and an email are required" >&2
  exit 1
fi

SITE="/etc/nginx/sites-available/${DOMAIN}"
# Everything this domain serves comes from here. Deploy by copying your build
# output into it; the vhost points nowhere else.
WEB_ROOT="/var/www/${DOMAIN}/html"

if ! getent hosts "${DOMAIN}" >/dev/null; then
  echo "error: ${DOMAIN} does not resolve. Add the DNS record and wait for it" >&2
  echo "       to propagate, then run this script again." >&2
  exit 1
fi

echo "==> installing nginx and certbot if missing"
if ! command -v nginx >/dev/null; then
  apt update
  apt install -y nginx
fi
# The apt package enables nginx on boot; assert it, because a manually stopped
# nginx stays stopped across reboot otherwise.
systemctl enable nginx
systemctl start nginx

if ! command -v certbot >/dev/null; then
  apt install -y certbot python3-certbot-nginx
fi

echo "==> preparing ${WEB_ROOT}"
mkdir -p "${WEB_ROOT}"
# An empty root answers the first HTTPS request with 403, which reads as a
# broken setup, so leave a placeholder until real files are deployed.
if [[ -z "$(ls -A "${WEB_ROOT}")" ]]; then
  cat > "${WEB_ROOT}/index.html" <<HTML
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>${DOMAIN}</title>
  </head>
  <body>
    <h1>${DOMAIN}</h1>
    <p>nginx and TLS are configured. Replace this file with your site.</p>
  </body>
</html>
HTML
fi
# nginx runs as www-data and must be able to read what it serves.
chown -R www-data:www-data "/var/www/${DOMAIN}"

echo "==> writing ${SITE}"
cat > "${SITE}" <<CONF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    root ${WEB_ROOT};
    index index.html;

    # Static files only: no proxying, no CGI, no autoindex. A path that is not
    # on disk is a 404 rather than a fall-through to anything else.
    location / {
        try_files \$uri \$uri/ =404;
    }

    # Never hand out dotfiles (.env, .git, ...).
    location ~ /\. {
        deny all;
    }

    # Compress the types that actually benefit; images and woff2 are already
    # compact.
    gzip on;
    gzip_types text/plain text/css application/javascript application/json image/svg+xml;
}
CONF

echo "==> enabling site"
ln -sf "${SITE}" "/etc/nginx/sites-enabled/${DOMAIN}"

# The stock default site also listens on 80 and would win for unmatched Host headers.
if [[ -L /etc/nginx/sites-enabled/default ]]; then
  echo "    disabling /etc/nginx/sites-enabled/default"
  rm -f /etc/nginx/sites-enabled/default
fi

echo "==> testing nginx config"
nginx -t

echo "==> reloading nginx"
systemctl reload nginx

echo "==> requesting certificate for ${DOMAIN}"
certbot --nginx -d "${DOMAIN}" --non-interactive --agree-tos -m "${CERT_EMAIL}" --redirect

cat <<DONE

Done.

  Site:      https://${DOMAIN}/
  Web root:  ${WEB_ROOT}

Check it is serving:

  systemctl status nginx
  curl -I https://${DOMAIN}/

Deploy files by copying them into the web root, e.g.

  sudo rsync -a --delete ./dist/ ${WEB_ROOT}/

If that returns 403, nginx cannot read the files:

  sudo chown -R www-data:www-data /var/www/${DOMAIN}

Certbot renews the certificate on its own timer:

  systemctl list-timers | grep certbot
DONE
