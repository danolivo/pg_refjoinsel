# pg_refjoinsel/Makefile

MODULE_big = pg_refjoinsel
OBJS = \
	$(WIN32RES) \
	pg_refjoinsel.o \
	rjs_detour.o
PGFILEDESC = "pg_refjoinsel - join selectivity refined by index probes"

EXTENSION = pg_refjoinsel
DATA = pg_refjoinsel--1.0.sql

REGRESS = attach basic index prefix types collation cache eclass joins relkinds security visibility planner nested scenarios stress \
	cl_multicol cl_compref cl_percol cl_consistency cl_fallback cl_nulls cl_skew cl_collation cl_scan cl_count cl_read
ISOLATION = concurrent

ifdef USE_PGXS
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = contrib/pg_refjoinsel
top_builddir = ../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
