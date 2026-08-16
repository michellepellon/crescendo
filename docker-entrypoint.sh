#!/bin/sh
# Applies pending migrations, optionally seeds development data, then hands off
# to the container's CMD. Kept out of /app so the bind-mount cannot shadow it.

set -e

# A local DuckDB file is single-writer, so this has to finish and exit before
# Puma opens the database. `up` is a no-op once the ledger is current, and a
# failure here is fatal on purpose: booting the API against a half-migrated
# schema hides the problem until the first query.
bundle exec ruby migrator.rb up

# Development convenience only, and only when the tables are empty -- so a
# restart never disturbs data you have been working against, and this can
# never run anywhere near production. Set SEED_ON_BOOT=false to opt out.
#
# Both seeds run here rather than later because this is the one moment in the
# container's life when Puma does not yet hold the DuckDB write lock.
if [ "${SEED_ON_BOOT:-true}" = "true" ] && [ "${RACK_ENV}" = "development" ]; then
	# The organization tree first: it is what clinics will hang off, and it
	# refuses rather than merges if one already exists.
	bundle exec ruby bin/generate org

	if [ "$(bundle exec ruby -e 'require "./lib/store"; print Store.count_clinics')" = "0" ]; then
		echo "seeding development clinics (SEED_ON_BOOT=false to skip)"
		bundle exec ruby bin/generate clinics
	fi

	# One account per role, so the web app can be signed into the moment the
	# stack is up. provision-user refuses to do this outside development.
	bundle exec ruby bin/provision-user --seed-dev
fi

exec "$@"
