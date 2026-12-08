#!/bin/bash
###
### Run standard PostgreSQL regression tests on the existing cluster
### using pg_regress directly with the parallel_schedule.
###

source "${HOME}/.bashrc"

# PGDATABASE should be previously set in the environment
if [ -z "${PGDATABASE}" ]; then
	echo "The PGDATABASE environment variable must be set before running this command"
	exit 1
fi

# Get paths from pg_config
BINDIR="$(${PG_CONFIG} --bindir)"
LIBDIR="$(${PG_CONFIG} --libdir)"
PG_REGRESS="${LIBDIR}/postgresql/pgxs/src/test/regress/pg_regress"

# Standard PostgreSQL regression test directory (from source)
# PG_SRCDIR is set in .bashrc (sourced above)
INPUTDIR="${PG_SRCDIR}/src/test/regress"

# Output directory for regression results
OUTPUTDIR="/home/pgedge/installcheck-output"
mkdir -p ${OUTPUTDIR}

# rowtypes_alter and attribute_version (new in 15.20, 16.16,
# 17.12, 18.7 and 19rc2) store composite values that can no longer
# be read, on purpose.  Decoding those INSERTs has to read them, so
# every output plugin, pgoutput included, fails there and this
# node's walsenders never get past it.  Leave the two tests out.
SCHEDULE="${OUTPUTDIR}/parallel_schedule"
if ! awk '/^test:/ {
		s = "test:"
		for (i = 2; i <= NF; i++)
			if ($i != "rowtypes_alter" && $i != "attribute_version")
				s = s " " $i
		if (s != "test:") print s
		next
	} { print }' "${INPUTDIR}/parallel_schedule" >"${SCHEDULE}" ||
	! grep -q '^test:' "${SCHEDULE}"; then
	echo "could not filter ${INPUTDIR}/parallel_schedule" >&2
	exit 1
fi

# Split the schedule after test_setup, which is a group of its own in every
# supported version, so that tenk1 can be vacuumed again before the rest runs.
SCHEDULE_SETUP="${OUTPUTDIR}/schedule_setup"
SCHEDULE_REST="${OUTPUTDIR}/schedule_rest"
if ! awk -v setup="${SCHEDULE_SETUP}" -v rest="${SCHEDULE_REST}" '
	!done { print > setup; if ($0 == "test: test_setup") done = 1; next }
	{ print > rest }
	END { exit !done }' "${SCHEDULE}"; then
	echo "could not split ${SCHEDULE} after test_setup" >&2
	exit 1
fi

psql_regress()
{
	${BINDIR}/psql -X -A -t -h /tmp -p ${PGPORT} -U ${PGUSER} \
		-d ${PGDATABASE} "$@"
}

# Run pg_regress with the given schedule file.
run_regress()
{
	${PG_REGRESS} \
		--dlpath=${PG_SRCDIR}/src/test/regress/	\
		--inputdir=${INPUTDIR} \
		--outputdir=${OUTPUTDIR} \
		--bindir=${BINDIR} \
		--schedule=$1 \
		--dbname=${PGDATABASE} \
		--use-existing \
		--host=/tmp \
		--port=${PGPORT} \
		--user=${PGUSER}

	RESULT=$?

	if [ $RESULT -ne 0 ]; then
		cat ${OUTPUTDIR}/regression.diffs 2>/dev/null
		echo "Errors in installcheck"
		exit 1
	fi
}

# The plans of create_index and of later tests assume that the VACUUM ANALYZE
# of tenk1 in test_setup marked its pages all-visible.  It does not while
# another session holds an older snapshot.  Vacuum again until the pages are
# all-visible, and list the sessions and slots in the way if they are not.
vacuum_tenk1()
{
	local attempt

	for attempt in $(seq 1 30); do
		if ! psql_regress -q -c "VACUUM ANALYZE tenk1"; then
			echo "# WARNING: VACUUM ANALYZE tenk1 failed (attempt ${attempt})"
			sleep 1
			continue
		fi

		if [ "$(psql_regress -c "SELECT relallvisible = relpages
			FROM pg_class WHERE oid = 'tenk1'::regclass")" = "t" ]; then
			echo "# tenk1 is all-visible (attempt ${attempt})"
			return 0
		fi

		echo "# tenk1 is not all-visible (attempt ${attempt}); sessions holding a snapshot:"
		psql_regress -c "SELECT pid, backend_type, state, backend_xmin,
				left(query, 60)
			FROM pg_stat_activity
			WHERE (datname = current_database() OR datname IS NULL)
				AND backend_xmin IS NOT NULL
				AND pid <> pg_backend_pid()"
		psql_regress -c "SELECT slot_name, slot_type, xmin
			FROM pg_replication_slots WHERE xmin IS NOT NULL"
		sleep 1
	done

	echo "# WARNING: tenk1 is still not all-visible; create_index may fail"
}

echo "# +++ PostgreSQL regression install-check +++"

# Run pg_regress with the parallel_schedule (standard PostgreSQL tests)
run_regress "${SCHEDULE_SETUP}"
vacuum_tenk1
run_regress "${SCHEDULE_REST}"
