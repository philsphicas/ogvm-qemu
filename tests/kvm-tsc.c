/*
 * For LD_PRELOAD with QEMU, see scripts/check-tsc.sh. After every change of a
 * vCPU's time stamp counter (TSC), it adds a line to $TSC_LOG: the vCPU, how
 * far KVM lets its TSC be ahead of the host's, and how far it counts in a
 * millisecond.
 *
 * The host seems to stall for 1.5 seconds before a reset sets the TSC of the
 * last vCPU. If the file $TSC_REFUSE exists, KVM seems to refuse to move the TSC
 * of vCPU 1, once: that removes the file.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <linux/kvm.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#define MSR_IA32_TSC 0x10

static int vcpu_of[1024]; /* by file descriptor, counted from 1 */
static int vcpus;

int ioctl(int fd, unsigned long request, ...)
{
	static int (*real)(int, unsigned long, void *);
	long long offset = 0;
	struct kvm_device_attr attr = {
		.group = KVM_VCPU_TSC_CTRL,
		.attr = KVM_VCPU_TSC_OFFSET,
		.addr = (unsigned long)&offset,
	};
	int vcpu = fd >= 0 && fd < 1024 ? vcpu_of[fd] : 0;
	struct timespec stall = { .tv_sec = 1, .tv_nsec = 500000000 };
	int reset = 0, move = vcpu && request == KVM_SET_DEVICE_ATTR, ret;
	va_list ap;
	void *arg;
	FILE *log;

	va_start(ap, request);
	arg = va_arg(ap, void *);
	va_end(ap);
	if (!real)
		real = dlsym(RTLD_NEXT, "ioctl");
	if (vcpu && request == KVM_SET_MSRS) {
		struct kvm_msrs *msrs = arg;

		for (unsigned i = 0; i < msrs->nmsrs; i++)
			reset |= msrs->entries[i].index == MSR_IA32_TSC;
	}
	if (reset && vcpu == vcpus)
		while (nanosleep(&stall, &stall) && errno == EINTR)
			; /* QEMU's signals cut it short. */
	if (move && vcpu == 2 && !unlink(getenv("TSC_REFUSE"))) {
		errno = EIO;
		return -1;
	}
	ret = real(fd, request, arg);
	if (request == KVM_CREATE_VCPU && ret >= 0 && ret < 1024)
		vcpu_of[ret] = ++vcpus;
	if ((reset || move) && !real(fd, KVM_GET_DEVICE_ATTR, &attr)) {
		log = fopen(getenv("TSC_LOG"), "a");
		fprintf(log, "%d %lld %d\n", vcpu - 1, offset, real(fd, KVM_GET_TSC_KHZ, NULL));
		fclose(log);
	}
	return ret;
}
