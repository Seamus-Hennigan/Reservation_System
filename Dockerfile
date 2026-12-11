FROM php:8.4-apache

# PostgreSQL drivers for PHP (PDO + native) and the phpredis extension
RUN apt-get update \
 && apt-get install -y --no-install-recommends libpq-dev \
 && docker-php-ext-install pdo_pgsql pgsql \
 && pecl install redis-6.2.0 \
 && docker-php-ext-enable redis \
 && rm -rf /var/lib/apt/lists/* /tmp/pear

RUN a2enmod rewrite

WORKDIR /var/www/html
