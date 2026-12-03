#import <Foundation/Foundation.h>

// Replaces cls's own implementation of sel with make(original), only if the method's
// type encoding with its stack offsets removed equals signature. NO if cls doesn't
// implement sel itself or the signature differs (which is logged).
BOOL NXSwapMethod(Class cls, SEL sel, const char* signature, IMP (^make)(IMP original));
