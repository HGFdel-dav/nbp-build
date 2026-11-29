#pragma once
// Local audited symbol guard reused verbatim from the existing music monitor.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <mach/vm_prot.h>
#import <string.h>
#if __has_feature(ptrauth_calls)
#import <ptrauth.h>
#endif
// dlsym has no type information: distinguish code from a pointer-sized data
// export BEFORE calling/dereferencing it. This is not proof of private API ABI.
static void *MSPSSymbol(void *handle, const char *name, BOOL function) {
    void *symbol = handle ? dlsym(handle, name) : NULL;
    const void *address = symbol;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image;
    if (!address || !dladdr(address, &image)) return NULL;
    const struct mach_header_64 *header = (const struct mach_header_64 *)image.dli_fbase;
    if (!header || header->magic != MH_MAGIC_64) return NULL;
    const uint8_t *first = (const uint8_t *)(header + 1), *end = first + header->sizeofcmds;
    intptr_t slide = 0; BOOL found = NO;
    for (const uint8_t *p = first; p + sizeof(struct load_command) <= end;) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(end - p)) return NULL;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
            // dyld rewrites fileoff to a cache-wide offset for shared-cache
            // images. Like MachOLoaded::getSlide(), anchor to __TEXT.vmaddr,
            // not an on-disk file offset. Keep the section/protection checks.
            if (strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0) {
                if (found) return NULL;
                slide = (intptr_t)header - (intptr_t)seg->vmaddr; found = YES;
            }
        }
        p += lc->cmdsize;
    }
    if (!found) return NULL;
    for (const uint8_t *p = first; p + sizeof(struct load_command) <= end;) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
            if (seg->nsects > (lc->cmdsize - sizeof(*seg)) / sizeof(struct section_64)) return NULL;
            const struct section_64 *sections = (const struct section_64 *)(seg + 1);
            for (uint32_t i = 0; i < seg->nsects; ++i) {
                uintptr_t start = (uintptr_t)(sections[i].addr + slide), value = (uintptr_t)address;
                size_t needed = function ? 1 : sizeof(CFStringRef);
                if (value < start || sections[i].size < needed || value - start > sections[i].size - needed) continue;
                BOOL code = (sections[i].flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) != 0;
                if (function ? (code && (seg->initprot & VM_PROT_EXECUTE)) :
                    (!code && (seg->initprot & VM_PROT_READ) && !(seg->initprot & VM_PROT_EXECUTE))) return symbol;
                return NULL;
            }
        }
        p += lc->cmdsize;
    }
    return NULL;
}
