/*
 * Minimal Linux CRNG seeder for RV32IMA embedded board without HW RNG.
 * Reads /etc/random-seed (or mixes monotonic clock), credits 256 bits via
 * RNDADDENTROPY so getrandom() / Dropbear SSH never block at early boot,
 * then refreshes /etc/random-seed for next boot.
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#ifndef RNDADDENTROPY
#define RNDADDENTROPY 0x40085203U
#endif

struct ent_buf {
	int entropy_count;
	int buf_size;
	uint8_t buf[64];
};

int main(void)
{
	struct ent_buf eb;
	struct timespec ts;
	int fd, sfd, i;

	eb.entropy_count = 256; /* bits */
	eb.buf_size = sizeof(eb.buf);

	sfd = open("/etc/random-seed", O_RDONLY);
	if (sfd >= 0) {
		ssize_t n = read(sfd, eb.buf, sizeof(eb.buf));
		close(sfd);
		if (n < 0)
			n = 0;
		for (i = (int)n; i < (int)sizeof(eb.buf); i++)
			eb.buf[i] = (uint8_t)(i * 37 + 13);
	} else {
		for (i = 0; i < (int)sizeof(eb.buf); i++)
			eb.buf[i] = (uint8_t)(i * 73 + 29);
	}

	clock_gettime(CLOCK_MONOTONIC, &ts);
	for (i = 0; i < 8; i++) {
		eb.buf[i]     ^= (uint8_t)(ts.tv_nsec >> ((i & 3) * 8));
		eb.buf[i + 8] ^= (uint8_t)(ts.tv_sec  >> ((i & 3) * 8));
	}

	fd = open("/dev/urandom", O_RDWR);
	if (fd >= 0) {
		ioctl(fd, RNDADDENTROPY, &eb);
		/* Refresh seed file for next boot */
		if (read(fd, eb.buf, sizeof(eb.buf)) == (ssize_t)sizeof(eb.buf)) {
			sfd = open("/etc/random-seed", O_WRONLY | O_CREAT | O_TRUNC, 0600);
			if (sfd >= 0) {
				write(sfd, eb.buf, sizeof(eb.buf));
				close(sfd);
			}
		}
		close(fd);
	}
	return 0;
}
