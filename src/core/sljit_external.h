/* sljit's executable memory from the integrator's allocator (SCEMU_EXTERNAL_EXEC_ALLOCATOR): scemu_config_t's
 * exec_alloc and exec_free, reached through core/jit.c.  Where the integrator gives none (iOS, which allows no
 * code made at run time), sljit gets no memory and the interpreters run.
 *
 * SPDX-License-Identifier: BSD-3-Clause
 */
#ifndef CORE_SLJIT_EXTERNAL_H
#define CORE_SLJIT_EXTERNAL_H

#include <stddef.h>

void *scemu_exec_alloc(size_t size, void *allocator_data);
void scemu_exec_free(void *block, void *allocator_data);

#define SLJIT_MALLOC_EXEC(size, exec_allocator_data) scemu_exec_alloc((size), (exec_allocator_data))
#define SLJIT_FREE_EXEC(ptr, exec_allocator_data) scemu_exec_free((ptr), (exec_allocator_data))
#define SLJIT_EXEC_OFFSET(ptr) 0

#endif
