#include "include/StallSampling.h"

#include <dlfcn.h>
#include <mach/mach_vm.h>
#include <mach/mig.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <string.h>

static inline bool read_memory(uintptr_t address, void *buffer, size_t size) {
    mach_vm_size_t copied = 0;
    return mach_vm_read_overwrite(mach_task_self(), address, size, (uintptr_t)buffer, &copied)
        == KERN_SUCCESS && copied == size;
}

static inline uintptr_t strip_code_address(uintptr_t address) {
#if __arm64__
    // System libraries can save signed return addresses even in an arm64 process.
    // XPACLRI strips the signature from x30 and has a baseline arm64 HINT encoding.
    __asm__("mov x30, %0\n\thint #7\n\tmov %0, x30" : "+r"(address) : : "x30");
#endif
    return address;
}

stall_thread_t stall_main_thread(void) {
    if (!pthread_main_np()) {
        return (stall_thread_t){0};
    }

    pthread_t main = pthread_self();
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(main);
    size_t size = pthread_get_stacksize_np(main);
    if (size < 16 || size > top) {
        return (stall_thread_t){0};
    }
    return (stall_thread_t){pthread_mach_thread_np(main), top - size, top};
}

bool stall_thread_cpu_microseconds(stall_thread_t target, uint64_t *microseconds) {
    thread_basic_info_data_t info;
    mach_msg_type_number_t words = THREAD_BASIC_INFO_COUNT;
    if (target.thread == MACH_PORT_NULL
        || thread_info(target.thread, THREAD_BASIC_INFO, (thread_info_t)&info, &words) != KERN_SUCCESS
        || words != THREAD_BASIC_INFO_COUNT) {
        return false;
    }

    *microseconds = ((uint64_t)info.user_time.seconds + info.system_time.seconds) * 1000000
        + info.user_time.microseconds + info.system_time.microseconds;
    return true;
}

unsigned stall_walk_frames(uintptr_t bottom, uintptr_t top, uintptr_t fp,
                           uintptr_t addresses[stall_max_frames], unsigned count) {
    struct {
        uintptr_t previous;
        uintptr_t return_address;
    } frame;

    // Swift marks extended async frames with bit 60 of FP. Walk the physical frame
    // record at the untagged address, without reading the async context below it.
    const uintptr_t swift_async_frame = UINT64_C(1) << 60;
    fp &= ~swift_async_frame;

    // The arm64 frame record holds two aligned pointer-sized words.
    while (fp != 0 && count < stall_max_frames) {
        if (top < sizeof(frame) || fp < bottom || fp > top - sizeof(frame) || fp % _Alignof(uintptr_t) != 0) {
            return 0;
        }
        if (!read_memory(fp, &frame, sizeof(frame))) {
            return 0;
        }
        uintptr_t previous = frame.previous & ~swift_async_frame;
        if (previous != 0 && previous <= fp) {
            return 0;
        }

        uintptr_t address = strip_code_address(frame.return_address);
        if (address == 0) {
            break;
        }
        addresses[count++] = address;
        fp = previous;
    }
    return count;
}

unsigned stall_sample_thread(stall_thread_t target, uintptr_t addresses[stall_max_frames]) {
#if __arm64__
    if (target.thread == MACH_PORT_NULL) {
        return 0;
    }

    // Prepare the recorder thread's MIG reply port before stopping the main thread.
    arm_thread_state64_t state;
    mach_msg_type_number_t words = ARM_THREAD_STATE64_COUNT;
    unsigned count = 0;
    (void)mig_get_reply_port();
    if (thread_suspend(target.thread) != KERN_SUCCESS) {
        return 0;
    }

    // Only Mach register/VM reads and the bounded C walk run before the matching resume.
    if (thread_get_state(target.thread, ARM_THREAD_STATE64, (thread_state_t)&state, &words) == KERN_SUCCESS
        && words == ARM_THREAD_STATE64_COUNT) {
        uintptr_t sp = arm_thread_state64_get_sp(state);
        uintptr_t pc = strip_code_address(arm_thread_state64_get_pc(state));
        if (sp >= target.bottom && sp < target.top && pc != 0) {
            addresses[0] = pc;
            count = stall_walk_frames(sp, target.top, arm_thread_state64_get_fp(state), addresses, 1);
        }
    }
    return thread_resume(target.thread) == KERN_SUCCESS ? count : 0;
#else
    return 0;
#endif
}

static bool image_uuid(uintptr_t base, uuid_string_t uuid) {
    struct mach_header_64 header;
    if (!read_memory(base, &header, sizeof(header)) || header.magic != MH_MAGIC_64) {
        return false;
    }

    // Copy the commands through Mach so an image unloading after dladdr cannot fault the recorder.
    uintptr_t address = base + sizeof(header);
    size_t remaining = header.sizeofcmds;
    for (uint32_t i = 0; i < header.ncmds && i < 256 && remaining >= sizeof(struct load_command); i++) {
        struct load_command command;
        if (!read_memory(address, &command, sizeof(command))
            || command.cmdsize < sizeof(command) || command.cmdsize > remaining) {
            return false;
        }
        if (command.cmd == LC_UUID) {
            struct uuid_command found;
            if (command.cmdsize != sizeof(found) || !read_memory(address, &found, sizeof(found))) {
                return false;
            }
            uuid_unparse_upper(found.uuid, uuid);
            return true;
        }
        address += command.cmdsize;
        remaining -= command.cmdsize;
    }
    return false;
}

static bool image_name(const char *path, char name[NAME_MAX + 1]) {
    char copy[PATH_MAX];
    uintptr_t address = (uintptr_t)path;
    size_t used = 0;

    // Read up to a page boundary at a time so a NUL at the end of a mapping is still readable.
    while (used < sizeof(copy)) {
        size_t length = vm_page_size - address % vm_page_size;
        if (length > sizeof(copy) - used) {
            length = sizeof(copy) - used;
        }
        if (!read_memory(address, copy + used, length)) {
            return false;
        }
        if (memchr(copy + used, '\0', length)) {
            const char *slash = strrchr(copy, '/');
            return strlcpy(name, slash ? slash + 1 : copy, NAME_MAX + 1) <= NAME_MAX && name[0] != '\0';
        }
        used += length;
        address += length;
    }
    return false;
}

bool stall_image_at(uintptr_t address, stall_image_t *image) {
    if (address % 4 != 0) {
        return false;
    }

    Dl_info info;
    if (dladdr((void *)address, &info) != 0) {
        image->base = (uintptr_t)info.dli_fbase;
        return image->base != 0 && image->base <= address
            && image_uuid(image->base, image->uuid) && image_name(info.dli_fname, image->name);
    }

    // Keep an absolute address only if it points to executable memory outside a known image.
    mach_vm_address_t start = address;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t region;
    mach_msg_type_number_t words = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t result = mach_vm_region(mach_task_self(), &start, &size, VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&region, &words, &object);
    if (object != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), object);
    }
    image->base = 0;
    return result == KERN_SUCCESS && start <= address && address - start < size && (region.protection & VM_PROT_EXECUTE);
}
