/*
 * Minimal static RV32IMA /init for W25Q64 Flash initramfs (~20 KiB)
 * Mounts /dev/g1sd1 (ext4) on TF card and switch_roots to /sbin/init.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

static void open_console(void)
{
	int fd = open("/dev/console", O_RDWR);
	if (fd < 0)
		fd = open("/dev/ttyS0", O_RDWR);
	if (fd >= 0) {
		dup2(fd, 0);
		dup2(fd, 1);
		dup2(fd, 2);
		if (fd > 2)
			close(fd);
	}
}

int main(void)
{
	const char *devs[] = { "/dev/g1sd1", "/dev/g1sd2", "/dev/g1sd" };
	const char *found = NULL;
	int attempt, i;

	mkdir("/dev", 0755);
	mkdir("/proc", 0755);
	mkdir("/sys", 0755);
	mkdir("/newroot", 0755);

	mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
	mount("proc", "/proc", "proc", 0, NULL);
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	open_console();

	printf("\n==========================================================\n");
	printf(" Lichuang-G1 Minimal Initramfs -> TF Card ext4 Rootfs\n");
	printf("==========================================================\n");
	fflush(stdout);

	for (attempt = 0; attempt < 15 && !found; attempt++) {
		for (i = 0; i < 3; i++) {
			struct stat st;
			if (stat(devs[i], &st) == 0 && S_ISBLK(st.st_mode)) {
				if (mount(devs[i], "/newroot", "ext4", 0, NULL) == 0) {
					if (access("/newroot/sbin/init", X_OK) == 0) {
						found = devs[i];
						break;
					}
					umount("/newroot");
				}
			}
		}
		if (!found)
			usleep(200000);
	}

	if (!found) {
		printf("[init] ERROR: No ext4 rootfs with /sbin/init found on /dev/g1sd*!\n");
		printf("[init] Please insert the prepared TF card and reset the board.\n");
		fflush(stdout);
		for (;;)
			sleep(10);
	}

	printf("[init] Mounted persistent ext4 rootfs on %s -> /sbin/init\n", found);
	fflush(stdout);

	if (mount("/dev", "/newroot/dev", NULL, MS_MOVE, NULL) != 0)
		umount("/dev");
	if (mount("/proc", "/newroot/proc", NULL, MS_MOVE, NULL) != 0)
		umount("/proc");
	if (mount("/sys", "/newroot/sys", NULL, MS_MOVE, NULL) != 0)
		umount("/sys");

	unlink("/init");
	if (chdir("/newroot") != 0 ||
	    mount(".", "/", NULL, MS_MOVE, NULL) != 0 ||
	    chroot(".") != 0 ||
	    chdir("/") != 0) {
		printf("[init] switch_root failed (errno=%d)\n", errno);
		fflush(stdout);
		for (;;)
			sleep(10);
	}

	open_console();
	{
		char *argv[] = { "/sbin/init", NULL };
		char *envp[] = {
			"HOME=/root",
			"PATH=/bin:/sbin:/usr/bin:/usr/sbin",
			"TERM=vt100",
			NULL
		};
		execve("/sbin/init", argv, envp);
	}
	printf("[init] execve(/sbin/init) failed (errno=%d)\n", errno);
	for (;;)
		sleep(10);
}
