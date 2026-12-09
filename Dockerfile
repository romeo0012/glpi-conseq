# syntax=docker/dockerfile:1

FROM php:8.3-apache-bookworm AS base
COPY --from=mlocati/php-extension-installer:2 /usr/bin/install-php-extensions /usr/local/bin/
RUN install-php-extensions gd intl mysqli zip bcmath opcache exif ldap bz2 \
    && a2enmod rewrite headers \
    && a2dissite 000-default \
    && a2disconf other-vhosts-access-log

FROM base AS build
COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer
COPY --from=node:24-bookworm-slim /usr/local/bin/node /usr/local/bin/node
COPY --from=node:24-bookworm-slim /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && apt-get update \
    && apt-get install -y --no-install-recommends git unzip gettext \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /var/www/glpi
COPY . .
# Skript "patch" v composer.json aplikuje zaplatu i na dev balicek mikey179/vfsstream a
# npm run build vola prikaz tools:*, ktery potrebuje dev autoload (Glpi\Tools\).
# Proto se vse sestavi s dev zavislostmi a teprve potom se odstrani (bez skriptu).
# Stahovani z codeberg.org obcas konci timeoutem, proto se composer install opakuje.
RUN for i in 1 2 3 4 5; do composer install --optimize-autoloader --no-interaction --no-progress && break; if [ "$i" = 5 ]; then exit 1; fi; echo "composer install selhal, pokus $i, opakuji"; sleep 15; done \
    && npm ci \
    && npm run build \
    && php bin/console locales:compile --allow-superuser \
    && composer install --no-dev --no-scripts --optimize-autoloader --no-interaction --no-progress \
    && rm -rf node_modules .git .github tests tools

FROM base AS runtime
RUN printf '%s\n' \
      'ServerName localhost' \
      'ServerTokens Prod' \
      'ServerSignature Off' \
      'ErrorLog "|/bin/cat 1>&2"' \
      '<VirtualHost *:8080>' \
      '  DocumentRoot /var/www/glpi/public' \
      '  CustomLog "|/bin/cat" combined' \
      '  SetEnvIf Authorization "(.+)" HTTP_AUTHORIZATION=$1' \
      '  SetEnvIf X-Auth-Request-Preferred-Username "(.+)" GLPI_SSO_USER=$1' \
      '  <Directory /var/www/glpi/public>' \
      '    Require all granted' \
      '    RewriteEngine On' \
      '    RewriteCond %{REQUEST_FILENAME} !-f' \
      '    RewriteRule ^(.*)$ index.php [QSA,L]' \
      '  </Directory>' \
      '</VirtualHost>' \
      > /etc/apache2/sites-available/glpi.conf \
    && printf '%s\n' \
      'memory_limit=256M' \
      'upload_max_filesize=20M' \
      'post_max_size=25M' \
      'max_execution_time=60' \
      'max_input_vars=5000' \
      'expose_php=0' \
      'session.cookie_httponly=1' \
      > "$PHP_INI_DIR/conf.d/glpi.ini" \
    && sed -i 's/^Listen 80$/Listen 8080/' /etc/apache2/ports.conf \
    && a2ensite glpi \
    && chown -R www-data:www-data /var/run/apache2 /var/lock/apache2 /var/log/apache2
COPY --from=build --chown=www-data:www-data /var/www/glpi /var/www/glpi
WORKDIR /var/www/glpi
USER www-data
EXPOSE 8080
