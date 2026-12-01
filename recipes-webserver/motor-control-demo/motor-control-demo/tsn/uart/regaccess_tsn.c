// SPDX-License-Identifier: GPL-2.0-only
/*
 * regaccess_tsn.c - Unified register access
 *
 * Two 4 KiB MMIO windows:
 *
 *   TSN:
 *     /dev/mchpcoretsn40000000
 *
 *   TRAFFIC:
 *     /dev/uioX, discovered by UIO name "fabric_traffic_gen".
 *     The physical base address and size come from Device Tree.
 *     mmap file offset 0 selects UIO map0, not a physical address.
 *
 * Compile:
 *   gcc -shared -fPIC -O2 -Wall -Wextra -o libregaccess.so regaccess_tsn.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <glob.h>
#include <limits.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>

#define TSN_DEVICE_PATH       "/dev/mchpcoretsn40000000"
#define TRAFFIC_UIO_NAME      "fabric_traffic_gen"
#define MAP_SIZE              0x1000UL

/* --- TSN window --- */
static int tsn_fd = -1;
static void *tsn_map;

/* --- TRAFFIC / fabric-register window --- */
static int traffic_fd = -1;
static void *traffic_map;
static size_t traffic_map_size;
static size_t traffic_map_offset;
static char traffic_device_path[PATH_MAX];

/*
 * Common helpers
 */

static int validate_offset(const char *window, uint64_t offset)
{
	if (offset & 0x3ULL) {
		fprintf(stderr,
			"regaccess_tsn: %s offset 0x%llX is not 4-byte aligned\n",
			window, (unsigned long long)offset);
		return -1;
	}

	if (offset > MAP_SIZE - sizeof(uint32_t)) {
		fprintf(stderr,
			"regaccess_tsn: %s offset 0x%llX out of range "
			"(valid range: 0x000 to 0x%03lX)\n",
			window, (unsigned long long)offset,
			(unsigned long)(MAP_SIZE - sizeof(uint32_t)));
		return -1;
	}

	return 0;
}

/*
 * TSN window: existing API
 */

const char *regaccess_device(void)
{
	return TSN_DEVICE_PATH;
}

int regaccess_init(void)
{
	if (tsn_fd >= 0)
		return 0;

	tsn_fd = open(TSN_DEVICE_PATH, O_RDWR | O_SYNC);
	if (tsn_fd < 0) {
		perror("regaccess_tsn: open " TSN_DEVICE_PATH);
		return -1;
	}

	tsn_map = mmap(NULL, MAP_SIZE,
		       PROT_READ | PROT_WRITE,
		       MAP_SHARED, tsn_fd, 0);

	if (tsn_map == MAP_FAILED) {
		perror("regaccess_tsn: mmap TSN");
		close(tsn_fd);
		tsn_fd = -1;
		tsn_map = NULL;
		return -1;
	}

	return 0;
}

int regaccess_read(uint64_t offset, uint32_t *out)
{
	volatile uint32_t *reg;

	if (!out) {
		fprintf(stderr, "regaccess_tsn: TSN output pointer is NULL\n");
		return -1;
	}

	if (tsn_fd < 0 && regaccess_init() < 0)
		return -1;

	if (validate_offset("TSN", offset) < 0)
		return -1;

	reg = (volatile uint32_t *)((uint8_t *)tsn_map + offset);
	*out = *reg;

	return 0;
}

int regaccess_write(uint64_t offset, uint32_t value, uint32_t *out)
{
	volatile uint32_t *reg;

	if (tsn_fd < 0 && regaccess_init() < 0)
		return -1;

	if (validate_offset("TSN", offset) < 0)
		return -1;

	reg = (volatile uint32_t *)((uint8_t *)tsn_map + offset);
	*reg = value;

	if (out)
		*out = *reg;

	return 0;
}

/*
 * TRAFFIC / fabric-register window
 */

const char *regaccess_traffic_device(void)
{
	return traffic_device_path;
}

static int read_uio_map_value(const char *sysfs_path, const char *attribute,
			      unsigned long long *value)
{
	char path[PATH_MAX];
	char text[64], extra, *end;
	FILE *fp;
	int ret;

	ret = snprintf(path, sizeof(path), "%s/maps/map0/%s",
		       sysfs_path, attribute);
	if (ret < 0 || (size_t)ret >= sizeof(path))
		return -1;

	fp = fopen(path, "r");
	if (!fp) {
		perror(path);
		return -1;
	}
	ret = fscanf(fp, "%63s %c", text, &extra);
	fclose(fp);
	if (ret != 1 || text[0] == '-' || text[0] == '+') {
		fprintf(stderr, "regaccess_tsn: invalid UIO attribute %s\n", path);
		return -1;
	}
	errno = 0;
	*value = strtoull(text, &end, 0);
	if (errno || end == text || *end) {
		fprintf(stderr, "regaccess_tsn: invalid UIO attribute %s\n", path);
		return -1;
	}
	return 0;
}

int regaccess_traffic_init(void)
{
	glob_t names = { 0 };
	char sysfs_path[PATH_MAX] = { 0 };
	unsigned long long map_size, map_offset;
	size_t i;
	int ret;

	if (traffic_fd >= 0)
		return 0;

	traffic_device_path[0] = '\0';
	ret = glob("/sys/class/uio/uio[0-9]*/name", 0, NULL, &names);
	if (ret != 0) {
		globfree(&names);
		fprintf(stderr, "regaccess_tsn: cannot discover UIO devices (%d)\n", ret);
		return -1;
	}

	for (i = 0; i < names.gl_pathc; i++) {
		char name[64];
		const char *path = names.gl_pathv[i];
		FILE *fp = fopen(path, "r");
		size_t length;

		if (!fp)
			continue;
		ret = fgets(name, sizeof(name), fp) != NULL;
		fclose(fp);
		if (!ret)
			continue;
		name[strcspn(name, "\r\n")] = '\0';
		if (strcmp(name, TRAFFIC_UIO_NAME) != 0)
			continue;
		if (sysfs_path[0]) {
			fprintf(stderr, "regaccess_tsn: duplicate UIO name %s\n",
				TRAFFIC_UIO_NAME);
			globfree(&names);
			return -1;
		}
		length = strlen(path) - strlen("/name");
		if (length >= sizeof(sysfs_path)) {
			globfree(&names);
			return -1;
		}
		memcpy(sysfs_path, path, length);
		sysfs_path[length] = '\0';
	}
	globfree(&names);
	if (!sysfs_path[0]) {
		fprintf(stderr, "regaccess_tsn: UIO device %s not found\n",
			TRAFFIC_UIO_NAME);
		return -1;
	}

	if (read_uio_map_value(sysfs_path, "size", &map_size) < 0 ||
	    read_uio_map_value(sysfs_path, "offset", &map_offset) < 0)
		return -1;
	if (map_size < MAP_SIZE || map_offset > map_size - MAP_SIZE ||
	    map_offset > SIZE_MAX - MAP_SIZE || (map_offset & 3ULL)) {
		fprintf(stderr, "regaccess_tsn: invalid UIO map0 size/offset\n");
		return -1;
	}
	traffic_map_offset = (size_t)map_offset;
	traffic_map_size = traffic_map_offset + MAP_SIZE;
	ret = snprintf(traffic_device_path, sizeof(traffic_device_path),
		       "/dev/%s", strrchr(sysfs_path, '/') + 1);
	if (ret < 0 || (size_t)ret >= sizeof(traffic_device_path)) {
		traffic_device_path[0] = '\0';
		return -1;
	}

	traffic_fd = open(traffic_device_path, O_RDWR | O_SYNC | O_CLOEXEC);
	if (traffic_fd < 0) {
		perror(traffic_device_path);
		traffic_device_path[0] = '\0';
		return -1;
	}

	/* File offset zero selects map0; sysfs offset locates its registers. */
	traffic_map = mmap(NULL, traffic_map_size,
			   PROT_READ | PROT_WRITE,
			   MAP_SHARED, traffic_fd, 0);

	if (traffic_map == MAP_FAILED) {
		perror("regaccess_tsn: mmap TRAFFIC");
		close(traffic_fd);
		traffic_fd = -1;
		traffic_map = NULL;
		traffic_device_path[0] = '\0';
		return -1;
	}

	return 0;
}

int regaccess_traffic_read(uint64_t offset, uint32_t *out)
{
	volatile uint32_t *reg;

	if (!out) {
		fprintf(stderr, "regaccess_tsn: traffic output pointer is NULL\n");
		return -1;
	}

	if (traffic_fd < 0 && regaccess_traffic_init() < 0)
		return -1;

	if (validate_offset("traffic", offset) < 0)
		return -1;

	reg = (volatile uint32_t *)((uint8_t *)traffic_map +
				   traffic_map_offset + offset);
	*out = *reg;

	return 0;
}

int regaccess_traffic_write(uint64_t offset, uint32_t value, uint32_t *out)
{
	volatile uint32_t *reg;

	if (traffic_fd < 0 && regaccess_traffic_init() < 0)
		return -1;

	if (validate_offset("traffic", offset) < 0)
		return -1;

	reg = (volatile uint32_t *)((uint8_t *)traffic_map +
				   traffic_map_offset + offset);
	*reg = value;

	if (out)
		*out = *reg;

	return 0;
}

/*
 * Cleanup for both windows
 */

void regaccess_close(void)
{
	if (tsn_map && tsn_map != MAP_FAILED) {
		munmap(tsn_map, MAP_SIZE);
		tsn_map = NULL;
	}

	if (tsn_fd >= 0) {
		close(tsn_fd);
		tsn_fd = -1;
	}

	if (traffic_map && traffic_map != MAP_FAILED) {
		munmap(traffic_map, traffic_map_size);
		traffic_map = NULL;
	}

	if (traffic_fd >= 0) {
		close(traffic_fd);
		traffic_fd = -1;
	}
	traffic_device_path[0] = '\0';
	traffic_map_size = 0;
	traffic_map_offset = 0;
}
