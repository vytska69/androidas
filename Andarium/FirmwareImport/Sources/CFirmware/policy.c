/* SPDX-License-Identifier: GPL-2.0-or-later */

/* An SELinux policy from its CIL text, as Android's secilc makes it. */
#include "cfirmware.h"

#include <cil/cil.h>
#include <pthread.h>
#include <sepol/debug.h>
#include <sepol/errcodes.h>
#include <sepol/policydb.h>
#include <sepol/policydb/policydb.h>
#include <stdlib.h>

/* The compiler walks its trees recursively, and a thread of an application can
 * have as little as 512 KiB. */
#define STACK_SIZE ((size_t)8 << 20)

/* The compiler's scanner and its log settings are global. */
static pthread_mutex_t one_at_a_time = PTHREAD_MUTEX_INITIALIZER;

struct job {
	const fw_text *texts;
	size_t count;
	int version;
	void *image;
	size_t size;
	int result;
};

static void discard(int level, const char *message)
{
	(void)level;
	(void)message;
}

/* The options init gives secilc: -m -M true -G -N -c VERSION (init/selinux.cpp,
 * OpenSplitPolicy), and secilc's own defaults for the others. */
static int compile(struct job *job)
{
	struct cil_db *db = NULL;
	sepol_policydb_t *policy = NULL;
	int result = -1;

	cil_set_log_handler(discard);
	sepol_debug(0);
	cil_db_init(&db);
	cil_set_multiple_decls(db, 1);
	cil_set_mls(db, 1);
	cil_set_attrs_expand_generated(db, 1);
	cil_set_disable_neverallow(db, 1);
	cil_set_target_platform(db, SEPOL_TARGET_SELINUX);
	cil_set_policy_version(db, job->version);
	for (size_t i = 0; i < job->count; i++) {
		const fw_text *text = &job->texts[i];

		if (text->size != 0 && cil_add_file(db, text->name, (const char *)text->data,
						    text->size) != SEPOL_OK)
			goto done;
	}
	if (cil_compile(db) != SEPOL_OK || cil_build_policydb(db, &policy) != SEPOL_OK)
		goto done;
	if (sepol_policydb_to_image(NULL, policy, &job->image, &job->size) == 0)
		result = 0;
done:
	cil_db_destroy(&db);
	sepol_policydb_free(policy);
	return result;
}

static void *run(void *argument)
{
	struct job *job = argument;

	job->result = compile(job);
	return NULL;
}

int fw_policy_compile(const fw_text *texts, size_t count, int version, uint8_t **policy,
		      size_t *size)
{
	struct job job = {.texts = texts, .count = count, .version = version, .result = -1};
	pthread_attr_t attributes;
	pthread_t thread;

	*policy = NULL;
	*size = 0;
	if (version < POLICYDB_VERSION_MIN || version > POLICYDB_VERSION_MAX ||
	    pthread_attr_init(&attributes) != 0)
		return -1;
	pthread_mutex_lock(&one_at_a_time);
	if (pthread_attr_setstacksize(&attributes, STACK_SIZE) == 0 &&
	    pthread_create(&thread, &attributes, run, &job) == 0)
		pthread_join(thread, NULL);
	pthread_mutex_unlock(&one_at_a_time);
	pthread_attr_destroy(&attributes);
	if (job.result != 0) {
		free(job.image);
		return -1;
	}
	*policy = job.image;
	*size = job.size;
	return 0;
}
