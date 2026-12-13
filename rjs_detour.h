/*-------------------------------------------------------------------------
 *
 * rjs_detour.h
 *	  Runtime interception of clauselist_selectivity_ext().
 *
 * Copyright (c) 2026, Andrei Lepikhov
 *
 *-------------------------------------------------------------------------
 */
#ifndef RJS_DETOUR_H
#define RJS_DETOUR_H

#include "nodes/pathnodes.h"

typedef Selectivity (*rjs_clauselist_fn) (PlannerInfo *root,
										   List *clauses,
										   int varRelid,
										   JoinType jointype,
										   SpecialJoinInfo *sjinfo,
										   bool use_extended_stats);

/*
 * Entry to the original code of clauselist_selectivity_ext(), valid once
 * rjs_detour_install() has succeeded; NULL before that.  Calling the
 * function by its name would land in the detour.
 */
extern PGDLLIMPORT rjs_clauselist_fn rjs_clauselist_original;

/*
 * Redirect clauselist_selectivity_ext() to 'detour'.  Returns true on
 * success, also when the detour had already been installed by this process
 * or by its parent.  On failure nothing is changed and *reason says why.
 */
extern bool rjs_detour_install(rjs_clauselist_fn detour, const char **reason);

#endif							/* RJS_DETOUR_H */
