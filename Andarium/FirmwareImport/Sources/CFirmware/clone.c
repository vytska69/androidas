/* SPDX-License-Identifier: GPL-2.0-or-later */

#include "cfirmware.h"

#ifdef __APPLE__

#include <sys/clonefile.h>

int fw_clone_file(const char *source, const char *target)
{
	return clonefile(source, target, 0) == 0 ? 0 : -1;
}

#elif defined(__linux__)

#include <fcntl.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <unistd.h>

int fw_clone_file(const char *source, const char *target)
{
	int from = open(source, O_RDONLY | O_CLOEXEC);
	int to = from < 0 ? -1 : open(target, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
	int result = to < 0 ? -1 : ioctl(to, FICLONE, from);

	if (to >= 0) {
		close(to);
		if (result != 0)
			unlink(target);
	}
	if (from >= 0)
		close(from);
	return result != 0 ? -1 : 0;
}

#else

int fw_clone_file(const char *source, const char *target)
{
	(void)source;
	(void)target;
	return -1;
}

#endif
