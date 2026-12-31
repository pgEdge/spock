# Makefile for spock_create_subscriber utility
PG_CONFIG ?= pg_config
PROGRAM = spock_create_subscriber

PG_CPPFLAGS = -I../../include -I$(shell $(PG_CONFIG) --includedir)
# libpgcommon.a and libpgport.a live in pkglibdir, which is not the libdir on
# Debian-style layouts
PG_LDFLAGS = -lpq -L$(shell $(PG_CONFIG) --libdir) -L$(shell $(PG_CONFIG) --pkglibdir)

# the symlink rule below must not become the default goal
.DEFAULT_GOAL := all

# create symlink to spock_fe.c here
spock_fe.c: ../../src/spock_fe.c
	ln -sf $< $@
EXTRA_CLEAN = spock_fe.c
OBJS = spock_create_subscriber.o common.o manifest.o preflight.o spock_fe.o

# PGXS
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
