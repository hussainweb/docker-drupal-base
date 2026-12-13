#!/bin/bash
set -e

VARIANT=$1
CONSTRAINT=$2

echo "===================================="
echo "Installing Drupal ${CONSTRAINT} on ${VARIANT}"
echo "===================================="

# Use service name instead of container name
SERVICE="drupal"

# Set the web root path based on variant
if [[ "$VARIANT" == *"frankenphp"* ]]; then
    WEBROOT="/app"
else
    WEBROOT="/var/www/html"
fi

# Wait for the container to be fully ready with health checks
echo "Waiting for container to be ready..."
for i in {1..12}; do
    if docker compose exec -T $SERVICE sh -c 'exit 0' 2>/dev/null; then
        echo "Container is ready!"
        break
    fi
    if [ $i -eq 12 ]; then
        echo "Container failed to become ready after 60 seconds"
        docker compose ps
        docker compose logs
        exit 1
    fi
    echo "Waiting for container... ($i/12)"
    sleep 5
done

echo "Creating Drupal project..."

# Clean directory first to ensure composer create-project works
# We use . to install in current directory
docker compose exec -T $SERVICE sh -c "rm -rf ${WEBROOT}/* ${WEBROOT}/.* 2>/dev/null || true"

# Create project
# We use specific arguments to avoid shell expansion issues
if [ -n "$CONSTRAINT" ]; then
    docker compose exec -T $SERVICE composer create-project drupal/recommended-project . "$CONSTRAINT" --no-interaction --no-dev
else
    docker compose exec -T $SERVICE composer create-project drupal/recommended-project . --no-interaction --no-dev
fi

# Require Drush
echo "Requiring Drush..."
# Drupal 12 (also what an empty constraint installs) needs Drush 15, which is
# only out as a release candidate, and Drush 15 in turn needs the unreleased
# 4.x branch of chi-teck/drupal-code-generator for Symfony 8. Both constraints
# pick the stable release once there is one; drop the stability flags then.
# Drush 15 has no drush command: it adds its commands to Drupal's own
# vendor/bin/dr, and vendor/bin/drush only prints a notice and exits 1.
#
# consolidation/robo 5.2.1-5.2.3 call Application::addCommand(), which only
# exists in Symfony Console 7.4+, so Drush fails on Drupal 10 (Console 6.4).
# 5.2.2 also ships merge-conflict markers. Drupal 11 is fine with 5.2.3. Fixed
# upstream in consolidation/robo#1197 but not released; drop this cap once
# robo 5.2.4 is out.
DRUSH="drush/drush"
case "$CONSTRAINT" in
    ""|^12*) DRUSH="drush/drush:^15@RC chi-teck/drupal-code-generator:^4@dev" ;;
    ^10*) DRUSH="drush/drush consolidation/robo:<5.2.1" ;;
esac
# shellcheck disable=SC2086 # $DRUSH is a space-separated package list
docker compose exec -T $SERVICE composer require $DRUSH --no-interaction

# Set proper permissions
echo "Setting up permissions..."
docker compose exec -T $SERVICE sh -c "mkdir -p ${WEBROOT}/web/sites/default/files && chmod -R 777 ${WEBROOT}/web/sites/default/files"
docker compose exec -T $SERVICE sh -c "chmod 777 ${WEBROOT}/web/sites/default"

# Drush 15 leaves a vendor/bin/drush that always fails, so a working
# "drush --version" tells the two command lines apart.
if docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/drush --version >/dev/null 2>&1; then
    CLI="drush"
else
    CLI="dr"
fi
echo "Using vendor/bin/${CLI}"

# Install Drupal with a SQLite database file
echo "Installing Drupal with SQLite..."
if [ "$CLI" = "drush" ]; then
    docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/drush site:install minimal \
        --db-url="sqlite://sites/default/files/.ht.sqlite" \
        --site-name="Drupal Test Site" \
        --account-name=admin \
        --account-pass=admin \
        --yes \
        --no-interaction
else
    # "dr install" always uses SQLite, at sites/default/files/.sqlite, and
    # names the account admin.
    docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/dr install minimal \
        --site-name="Drupal Test Site" \
        --password=admin \
        --no-interaction
fi

# Verify installation
echo "Verifying Drupal installation..."
if [ "$CLI" = "drush" ]; then
    STATUS=$(docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/drush status --format=json || echo "{}")
    # Format: "db-name": "/path/to/db.sqlite" or "db-name": "/path/to/db.sqlite",
    # We use sed to extract the value inside quotes after "db-name":
    DB_PATH=$(echo "$STATUS" | grep "\"db-name\"" | sed -E 's/.*"db-name": "([^"]+)".*/\1/')
    BOOTSTRAP_PATTERN="bootstrap"
else
    # "dr status" has no JSON output and no bootstrap field. The default
    # theme comes from configuration, so it only shows on a working site.
    STATUS=$(docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/dr status || echo "")
    DB_PATH=$(docker compose exec -T -w "$WEBROOT" $SERVICE vendor/bin/dr php:eval \
        'echo \Drupal::database()->getConnectionOptions()["database"];' || echo "")
    BOOTSTRAP_PATTERN="Default theme"
fi

echo "Status output:"
echo "$STATUS"

# Check if bootstrap was successful
if echo "$STATUS" | grep -q "$BOOTSTRAP_PATTERN"; then
    echo "✓ Drupal installation completed successfully"

    # Check if path is relative (doesn't start with /)
    if [[ "$DB_PATH" != /* ]]; then
        echo "Relative database path detected: $DB_PATH"
        DB_PATH="${WEBROOT}/web/${DB_PATH}"
    fi

    echo "Resolved database path: $DB_PATH"

    if [ -n "$DB_PATH" ] && [[ "$DB_PATH" != *"null"* ]]; then
        # Get directory containing the database
        # Note: logic runs locally, so DB_DIR will be a local path string, which matches the container path structure
        DB_DIR=$(dirname "$DB_PATH")
        echo "Ensuring database directory is writable: $DB_DIR"
        # Ensure the directory containing the SQLite file is writable
        # We need to escape the variable for the remote shell execution
        docker compose exec -T $SERVICE sh -c "chmod 777 \"$DB_DIR\""

        # Ensure the SQLite file itself is writable (as requested)
        echo "Ensuring database file is writable: $DB_PATH"
        docker compose exec -T $SERVICE sh -c "chmod 666 \"$DB_PATH\""
    fi
else
    echo "✗ Drupal installation may have issues"
    exit 1
fi

# Set permissions back to safer values but keep files directory writable
echo "Securing permissions..."
# sites/default should not be writable by web server (755)
docker compose exec -T $SERVICE sh -c "chmod 755 ${WEBROOT}/web/sites/default"
# Keep files directory fully writable (777) for testing - SQLite needs directory write access
docker compose exec -T $SERVICE sh -c "chmod -R 777 ${WEBROOT}/web/sites/default/files"

echo "===================================="
echo "Drupal installation complete"
echo "Admin user: admin"
echo "Admin pass: admin"
echo "===================================="
