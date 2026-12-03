#import "NXHook.h"
#import "NXLog.h"
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

BOOL NXSwapMethod(Class cls, SEL sel, const char* signature, IMP (^make)(IMP original)) {
    unsigned int count = 0;
    Method* methods = class_copyMethodList(cls, &count);
    Method own = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            own = methods[i];
        }
    }
    free(methods);
    if (!own) {
        return NO;
    }
    char found[32] = { 0 };
    size_t n = 0;
    for (const char* p = method_getTypeEncoding(own); p && *p && n < sizeof(found) - 1; p++) {
        if (*p < '0' || *p > '9') {
            found[n++] = *p;
        }
    }
    if (strcmp(found, signature) != 0) {
        NXLog(@"hook: %@ %@ has signature %s, expected %s; not hooked", NSStringFromClass(cls), NSStringFromSelector(sel),
              found, signature);
        return NO;
    }
    method_setImplementation(own, make(method_getImplementation(own)));
    return YES;
}
